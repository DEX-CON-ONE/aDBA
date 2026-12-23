-- =============================================================================
-- adba.usp_remediation_dispatch — tier resolve + safety envelope (ADR-005 "Dispatch").
-- =============================================================================
-- The decision point. Given a TRIGGERED action and its live context, decide what
-- happens and record it. NEVER executes the action inline — it either enqueues the
-- worker (SAFE_AUTO that cleared the gates) or opens an approval (everything else).
--
-- INPUTS:
--   @action_code   the catalog action that fired.
--   @sql_instance  the target instance key (SQLWATCH fleet key).
--   @trigger_ref   the check / perf-finding id that triggered it (audit trail).
--   @context       JSON of live facts for the guards (e.g. {"log_bytes":1024,...}).
--   @at_local      evaluation instant (server-local) — passed in for testability;
--                  defaults to SYSDATETIME().
--
-- FLOW (ADR-005 §Dispatch, ARCHITECTURE §3.1 step 4):
--   1. Resolve the catalog row. Unknown/disabled => audit 'blocked', stop.
--   2. tier = catalog.tier.
--   3. If SAFE_AUTO:
--        a. requires_window? If yes and NO window is open => DEFER:
--           audit outcome 'deferred' (NOT skipped) and stop. (Escalation on deadline
--           breach is the escalation tick's job — out of scope here.)
--        b. Evaluate guard_set (adba.usp_guard_evaluate). If ANY guard fails =>
--           DOWNGRADE to APPROVAL (fall through to the APPROVAL branch), recording
--           the guard_results.
--        c. All guards pass => capture rollback note, ENQUEUE on
--           dbo.sqlwatch_meta_action_queue with action_exec_type='ADBA_REMEDIATE',
--           audit outcome 'success' (dispatch succeeded; execution + its own audit row
--           is the worker's job). actor='system'.
--   4. APPROVAL (native OR downgraded): open an adba.incident + adba.approval (token
--      hash reference only — NO secret), enqueue an actionable notification request on
--      the queue (action_exec_type='ADBA_NOTIFY'), audit outcome 'blocked' (awaiting
--      human). NEVER executes.
--
-- OUTPUTS:
--   @outcome      success | deferred | blocked  (mirrors the audit outcome).
--   @audit_id     the remediation_audit row written.
--   @approval_id  the approval row id when an approval was opened, else NULL.
--
-- SECURITY: the approval token is NOT minted here (the sender mints + HMAC-signs it and
-- writes back token_hash). We store only a placeholder hash reference. The enqueued
-- action_exec is a small JSON descriptor (action_code + instance + ids), NOT free SQL —
-- the worker resolves the parameterised script_template from the catalog. No secrets.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_remediation_dispatch]
    @action_code  NVARCHAR (64),
    @sql_instance VARCHAR  (32),
    @trigger_ref  NVARCHAR (256) = NULL,
    @context      NVARCHAR (MAX) = NULL,
    @at_local     DATETIME2 (0)  = NULL,
    @outcome      NVARCHAR (16)  OUTPUT,
    @audit_id     BIGINT         OUTPUT,
    @approval_id  BIGINT         OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @approval_id = NULL;
    IF @at_local IS NULL SET @at_local = CONVERT(DATETIME2(0), SYSDATETIME());

    -- 1. Resolve the catalog row.
    DECLARE @tier NVARCHAR (16), @requires_window BIT, @guard_set NVARCHAR (400),
            @is_reversible BIT, @rollback_capture NVARCHAR (1000), @enabled BIT,
            @catalog_service_impact NVARCHAR (24), @catalog_change_class NVARCHAR (16);

    SELECT @tier = tier, @requires_window = requires_window, @guard_set = guard_set,
           @is_reversible = is_reversible, @rollback_capture = rollback_capture, @enabled = enabled,
           @catalog_service_impact = service_impact, @catalog_change_class = change_class
    FROM adba.action_catalog
    WHERE action_code = @action_code;

    -- CM-2 (ADR-013 §2.1/§2.3, audit-only in v1): resolved_impact = catalog default (v1 has
    -- no guard-probe resolution yet — CONDITIONAL is stamped as-seeded, a v1.1 refinement).
    -- This value is computed and stamped into remediation_audit for EVERY dispatch, managed
    -- or not, but it drives NOTHING here: the scheduling branches below are UNCHANGED by its
    -- presence — requires_window remains the only window gate (compatibility rule, CM-2 AC6).
    DECLARE @resolved_impact NVARCHAR (24) = @catalog_service_impact;
    DECLARE @resolved_change_class NVARCHAR (16) = @catalog_change_class;

    IF @tier IS NULL OR @enabled = 0
    BEGIN
        -- Unknown or disabled action: record a blocked attempt and stop.
        INSERT INTO adba.remediation_audit
            (sql_instance, action_code, tier, trigger_ref, outcome, error_text, actor, completed_utc)
        VALUES
            (@sql_instance, @action_code, ISNULL(@tier, N'APPROVAL'), @trigger_ref, N'blocked',
             N'action_code unknown or disabled in adba.action_catalog', N'system', SYSUTCDATETIME());
        SET @audit_id = SCOPE_IDENTITY();
        SET @outcome = N'blocked';
        RETURN;
    END;

    DECLARE @effective_tier NVARCHAR (16) = @tier;
    DECLARE @window_id INT = NULL;
    DECLARE @guard_results NVARCHAR (MAX) = NULL;
    DECLARE @all_passed BIT = 1;

    -- ---------------------------------------------------------------------------
    -- Build the per-action $.params object from the dispatch @context.
    -- The worker (adba.usp_remediation_worker) reads $.params.* as TYPED values and
    -- binds them via sp_executesql against its fixed typed contract. To keep the queue
    -- payload injection-safe we extract each per-action target from @context with
    -- JSON_VALUE/TRY_CONVERT (so a value is parsed as DATA, never code) and re-emit it
    -- as a JSON value via FOR JSON. We DON'T pass @context through verbatim because it
    -- also carries guard facts (log_bytes, victim_count, ...) that the worker contract
    -- does not bind; $.params is the narrow, contractually-bound subset.
    --
    -- The set of keys mirrors the worker's typed contract EXACTLY:
    --   database_name, schema_name, object_name, index_name, file_name, job_name (sysname),
    --   new_size_mb, blocker_spid (int), blocker_login_time (which session had that number),
    --   plan_handle (hex string -> varbinary(64) in worker),
    --   backup_type (FULL | LOG; anything else becomes NULL).
    -- Identifier-shaped values stay strings and are QUOTENAME()'d inside the catalog
    -- template before any dynamic use; numerics are coerced so a non-numeric context
    -- value lands as NULL (the template THROWs on a required NULL) rather than as text.
    -- ---------------------------------------------------------------------------
    DECLARE @p_database_name SYSNAME = JSON_VALUE(@context, N'$.database_name');
    DECLARE @p_schema_name   SYSNAME = JSON_VALUE(@context, N'$.schema_name');
    DECLARE @p_object_name   SYSNAME = JSON_VALUE(@context, N'$.object_name');
    DECLARE @p_index_name    SYSNAME = JSON_VALUE(@context, N'$.index_name');
    DECLARE @p_file_name     SYSNAME = JSON_VALUE(@context, N'$.file_name');
    DECLARE @p_job_name      SYSNAME = JSON_VALUE(@context, N'$.job_name');
    DECLARE @p_new_size_mb   INT     = TRY_CONVERT(INT, JSON_VALUE(@context, N'$.new_size_mb'));
    DECLARE @p_blocker_spid  INT     = TRY_CONVERT(INT, JSON_VALUE(@context, N'$.blocker_spid'));
    DECLARE @p_blocker_login_time DATETIME = TRY_CONVERT(DATETIME, JSON_VALUE(@context, N'$.blocker_login_time'), 126);
    -- plan_handle: keep the original hex string ('0x06...'); the worker TRY_CONVERTs it to
    -- varbinary(64) with style 1. Validate it is a plausible hex literal so we never thread
    -- arbitrary text under that key.
    DECLARE @p_plan_handle   NVARCHAR (130) = JSON_VALUE(@context, N'$.plan_handle');
    IF @p_plan_handle IS NOT NULL AND TRY_CONVERT(VARBINARY(64), @p_plan_handle, 1) IS NULL
        SET @p_plan_handle = NULL;

    DECLARE @p_backup_type   NVARCHAR (4) =
        CASE WHEN JSON_VALUE(@context, N'$.backup_type') IN (N'FULL', N'LOG')
             THEN JSON_VALUE(@context, N'$.backup_type') END;

    DECLARE @params_json NVARCHAR (MAX) =
    (
        SELECT database_name = @p_database_name,
               schema_name   = @p_schema_name,
               object_name   = @p_object_name,
               index_name    = @p_index_name,
               file_name     = @p_file_name,
               job_name      = @p_job_name,
               new_size_mb   = @p_new_size_mb,
               blocker_spid  = @p_blocker_spid,
               blocker_login_time = CONVERT(VARCHAR(30), @p_blocker_login_time, 126),
               plan_handle   = @p_plan_handle,
               backup_type   = @p_backup_type
        FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
    );

    -- ---------------------------------------------------------------------------
    -- CM-1 (ADR-013 §1.2): resolve the owning application for the target database.
    -- Zero adba.application/app_environment rows => @application_id stays NULL =
    -- "unmanaged", and every branch below behaves bit-for-bit as before (the ADR-013
    -- compatibility invariant). A multi-app database resolves deterministically to its
    -- first mapping in v1 (window intersection is the v1.1 scheduler's job).
    -- ---------------------------------------------------------------------------
    DECLARE @application_id INT = NULL;
    IF @p_database_name IS NOT NULL
        SELECT TOP (1) @application_id = ae.application_id
        FROM adba.app_environment ae
        JOIN adba.application app
            ON app.application_id = ae.application_id
           AND app.enabled = 1
        WHERE ae.enabled = 1
          AND ae.sql_instance = @sql_instance
          AND ae.database_name = @p_database_name
        ORDER BY ae.app_env_id ASC;

    -- 3. SAFE_AUTO branch.
    IF @tier = N'SAFE_AUTO'
    BEGIN
        -- 3a. Window gating: defer (not skip) when window-required and none open.
        IF @requires_window = 1
        BEGIN
            -- CM-0 (ADR-013 §3.2): ONE evaluator resolves the open-state AND the row
            -- that matched. App-mapped targets evaluate at 'app' scope (the app's own
            -- windows, falling back to instance-wide rows when it has none); unmanaged
            -- targets evaluate at 'instance' scope — today's semantics by construction.
            -- A matching enabled blackout window forces closed at either scope.
            DECLARE @is_open BIT;
            SELECT @is_open   = wr.is_open,
                   @window_id = wr.matched_window_id
            FROM adba.ufn_window_resolve(@at_local, @application_id,
                     CASE WHEN @application_id IS NULL THEN N'instance' ELSE N'app' END) wr;

            IF @is_open = 0
            BEGIN
                INSERT INTO adba.remediation_audit
                    (sql_instance, action_code, tier, trigger_ref, outcome, error_text, actor,
                     resolved_impact, resolved_change_class, completed_utc)
                VALUES
                    (@sql_instance, @action_code, @tier, @trigger_ref, N'deferred',
                     N'requires maintenance window; none open at dispatch — deferred, not skipped',
                     N'system', @resolved_impact, @resolved_change_class, SYSUTCDATETIME());
                SET @audit_id = SCOPE_IDENTITY();
                SET @outcome = N'deferred';
                RETURN;
            END;
            -- NOTE: the old "first enabled window" TOP(1) recording block is DELETED
            -- (CM-0 AC3): @window_id above is THE row that matched — fixing the live
            -- window_id mis-audit in remediation_audit.
        END;

        -- 3b. Guards. Any fail => downgrade to APPROVAL.
        EXEC adba.usp_guard_evaluate
            @action_code  = @action_code,
            @context      = @context,
            @all_passed   = @all_passed OUTPUT,
            @results_json = @guard_results OUTPUT;

        IF @all_passed = 0
        BEGIN
            SET @effective_tier = N'APPROVAL';   -- fall through to APPROVAL branch below
        END
        ELSE
        BEGIN
            -- 3c. All gates cleared: enqueue the worker. Execution is the worker's job.
            DECLARE @rollback_note NVARCHAR (1000) =
                CASE WHEN @is_reversible = 1 THEN @rollback_capture
                     ELSE N'non-reversible action — no undo captured' END;

            -- audit row FIRST so we have an id to thread into the queue payload.
            INSERT INTO adba.remediation_audit
                (sql_instance, action_code, tier, trigger_ref, before_snapshot, window_id,
                 guard_results, outcome, actor, resolved_impact, resolved_change_class)
            VALUES
                (@sql_instance, @action_code, @tier, @trigger_ref, @rollback_note, @window_id,
                 @guard_results, N'success', N'system', @resolved_impact, @resolved_change_class);
            SET @audit_id = SCOPE_IDENTITY();

            -- Enqueue a small JSON descriptor (NOT free SQL). Worker resolves the template.
            -- $.params is nested via JSON_QUERY so the typed object built above is embedded as a
            -- JSON OBJECT (not an escaped string) — the worker reads $.params.* directly. Every
            -- value in it is data the worker binds via sp_executesql; nothing is concatenated.
            DECLARE @exec_safe NVARCHAR (MAX) =
            (
                SELECT action_code = @action_code,
                       audit_id    = @audit_id,
                       trigger_ref = @trigger_ref,
                       window_id   = @window_id,
                       params      = JSON_QUERY(@params_json)
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            INSERT INTO dbo.sqlwatch_meta_action_queue
                (sql_instance, action_exec_type, action_exec, exec_status)
            VALUES
                (@sql_instance, N'ADBA_REMEDIATE', @exec_safe, NULL);

            SET @outcome = N'success';
            RETURN;
        END;
    END;

    -- 4. APPROVAL branch (native APPROVAL, or downgraded from a guard fail).
    --    Open incident + approval (token hash reference only) + enqueue a notify request.
    DECLARE @display NVARCHAR (200) =
        (SELECT display_name FROM adba.action_catalog WHERE action_code = @action_code);

    DECLARE @severity NVARCHAR (16) =
        CASE WHEN @effective_tier = N'APPROVAL' AND @tier = N'SAFE_AUTO'
             THEN N'Warning'   -- a downgraded auto action: a guard tripped, FYI human
             ELSE N'Warning' END;

    INSERT INTO adba.incident (sql_instance, severity, summary, status)
    VALUES
        (@sql_instance, @severity,
         CONCAT(N'Approval required: ', @display, N' on ', @sql_instance,
                CASE WHEN @all_passed = 0 THEN N' (guard failed — downgraded from SAFE_AUTO)' ELSE N'' END),
         N'open');
    DECLARE @incident_id BIGINT = SCOPE_IDENTITY();

    INSERT INTO adba.approval (incident_id, action_code, token_hash, single_use, expires_utc, status)
    VALUES
        (@incident_id, @action_code,
         NULL,            -- token NOT minted here; the sender mints + HMAC-signs and writes token_hash
         1,
         DATEADD(HOUR, 24, SYSUTCDATETIME()),
         N'pending');
    SET @approval_id = SCOPE_IDENTITY();

    -- Audit the blocked (awaiting-human) attempt, threading incident/approval/guards.
    INSERT INTO adba.remediation_audit
        (sql_instance, action_code, tier, trigger_ref, window_id, guard_results,
         approval_id, outcome, error_text, actor, resolved_impact, resolved_change_class)
    VALUES
        (@sql_instance, @action_code, @effective_tier, @trigger_ref, @window_id, @guard_results,
         @approval_id, N'blocked',
         CASE WHEN @all_passed = 0 THEN N'guard failed — downgraded to APPROVAL; awaiting human'
              ELSE N'APPROVAL-tier action; awaiting human decision' END,
         N'system', @resolved_impact, @resolved_change_class);
    SET @audit_id = SCOPE_IDENTITY();

    -- Enqueue an actionable notification request (magic-link minted by the sender).
    -- Carry $.params on the NOTIFY descriptor too: when a human approves, the approved-
    -- execution path re-enqueues an ADBA_REMEDIATE using these same bound params, so the
    -- action targets exactly what was detected (no re-derivation, no concatenation).
    DECLARE @exec_notify NVARCHAR (MAX) =
    (
        SELECT kind        = N'approval_request',
               action_code = @action_code,
               incident_id = @incident_id,
               approval_id = @approval_id,
               trigger_ref = @trigger_ref,
               params      = JSON_QUERY(@params_json)
        FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
    );

    INSERT INTO dbo.sqlwatch_meta_action_queue
        (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES
        (@sql_instance, N'ADBA_NOTIFY', @exec_notify, NULL);

    SET @outcome = N'blocked';
END;
GO
