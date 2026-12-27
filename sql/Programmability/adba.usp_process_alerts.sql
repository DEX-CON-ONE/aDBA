-- =============================================================================
-- adba.usp_process_alerts — the DETECT -> NOTIFY bridge (canon §3, ADR-007).
-- =============================================================================
-- Closes the gap found deploying to a real SQL 2022 instance: a BREACHED check that
-- is SAFE_AUTO (auto-remediated / deferred / enqueued) or has NO linked action produced
-- ZERO notifications, because the ADBA_NOTIFY queue was fed ONLY by the dispatcher and
-- ONLY for APPROVAL-tier actions. Canon §3 requires EVERY Warning/Critical/Emergency
-- detection to notify — independent of whether anything was (or could be) remediated.
--
-- This proc runs RIGHT AFTER the vendored check engine
-- (dbo.usp_sqlwatch_internal_process_checks) and adba.usp_process_remediations, in the
-- same 'aDBA - ProcessChecks' Agent job step. For each check in the LATEST evaluation
-- it enqueues an ADBA_NOTIFY 'alert' descriptor (the same queue + shape
-- adba.usp_process_notifications consumes) so the alert routes to channels. It NEVER
-- posts anything and holds NO secrets (ADR-010): it only shapes a queue descriptor; the
-- consumer renders + the signed sender posts.
--
-- WHAT IT ALERTS ON (canon §3):
--   * A WARNING / CRITICAL latest finding  -> alert at the check's escalation tier.
--   * A severity that maps to Emergency    -> Emergency tier (via ufn_severity_to_tier).
--   * A RECOVERY (was WARNING/CRITICAL last run, now OK with status_change=1) -> an
--     Info recovery notice ("recovered — back to OK"). A FIRST-EVER evaluation that
--     lands OK also carries status_change=1 (there is no prior status to compare
--     against) — that is NOT a recovery (nothing recovered), so a recovery notice
--     additionally requires a PRIOR breaching (WARNING/CRITICAL) logger row.
--
-- WHAT IT NEVER ALERTS ON: a check whose dbo.sqlwatch_config_check row is DISABLED
--   (check_enabled=0, e.g. pruned by demo scoping or an operator). The engine skips
--   disabled checks, so their logger history is stale — they must neither alert nor
--   "recover". The @latest set requires cfg.check_enabled=1.
--
-- CANON §3 MODULATION (the alert's tier is modulated by what the remediation engine did
-- THIS cycle for the SAME trigger_ref, read from adba.remediation_audit):
--   * a SAFE_AUTO remediation SUCCEEDED   -> DOWNGRADE to Info ("auto-remediated —
--                                            what/why/before-after"); the human gets an
--                                            FYI, not a page.
--   * deferred / blocked (proposed / APPROVAL / guard-downgrade / no action) -> use the
--                                            check's escalation tier (full alert).
--   * a SAFE_AUTO remediation FAILED      -> ESCALATE one tier (the robot tried and could
--                                            not fix it — louder, not quieter).
--
-- TRIGGER_REF: the same convention the remediation bridge uses — 'chk:<canon_ref>' with an
-- optional per-object suffix ('chk:J1:DBX.dbo.T1'). We alert on the CHECK granularity
-- ('chk:<canon_ref>') and match remediation_audit rows whose trigger_ref starts with that
-- prefix (a per-object remediation still modulates its check-level alert).
--
-- DEDUP / RECOVERY (idempotent; safe to run every tick):
--   * We do NOT re-enqueue an UNCHANGED still-active finding: if the latest row has
--     status_change = 0 (SQLWATCH says nothing changed since last run) AND we already
--     enqueued / sent an alert for this dedup key inside the route throttle window, we
--     skip. NEW breaches and status_change rows always enqueue. The consumer's
--     (instance+check+object+tier) throttle is the final backstop; this pre-suppression
--     just avoids needless queue churn.
--   * RECOVERY always enqueues a one-shot Info notice (status_change = 1, now OK).
--
-- QUIET PERIODS (adba.usp_quiet_start, or a weekly 'quiet' row in adba.maintenance_window):
--   * No breach is enqueued while one is open, except for a check whose own severity is
--     Emergency (corruption). Checks still run and the report still shows them.
--   * A breach that outlasts the quiet period is enqueued on the first run after it, because
--     nothing was sent for it. One that cleared in the meantime is never reported.
--
-- INPUTS:
--   @debug      1 = PRINT the planned enqueues and DO NOT write to the queue (dry-run).
--   @at_local   evaluation instant (testability); decides whether a quiet period is open.
--
-- SECURITY (ADR-010): everything is read-only catalog/logger data shaped into a small JSON
-- descriptor. Nothing is concatenated into executable SQL. No secrets.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_process_alerts]
    @debug    BIT           = 0,
    @at_local DATETIME2 (0) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @at_local IS NULL SET @at_local = CONVERT(DATETIME2(0), SYSDATETIME());

    DECLARE @sql_instance VARCHAR (32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    -- How far back a remediation_audit row counts as "this cycle" for modulation, and how
    -- far back an already-enqueued/sent alert suppresses an UNCHANGED repeat. Operator-tunable.
    DECLARE @cycle_min INT =
        TRY_CONVERT(INT, (SELECT config_value FROM adba.config WHERE config_key = N'alert_modulation_window_minutes'));
    SET @cycle_min = ISNULL(@cycle_min, 15);

    DECLARE @quiet BIT = CASE WHEN EXISTS (SELECT 1 FROM adba.ufn_window_resolve(@at_local, NULL, N'instance')
                                           WHERE quiet_window_id IS NOT NULL) THEN 1 ELSE 0 END;

    DECLARE @dedup_min INT =
        TRY_CONVERT(INT, (SELECT config_value FROM adba.config WHERE config_key = N'alert_dedup_window_minutes'));
    SET @dedup_min = ISNULL(@dedup_min, 60);

    ---------------------------------------------------------------------------
    -- The LATEST evaluation per check from the logger history (dbo.sqlwatch_logger_check
    -- carries snapshot_time + check_status + status_change + is_flapping + baseline_threshold
    -- + check_value). We take the most-recent snapshot row per check for this instance and
    -- join the aDBA sidecar for canon_ref / severity / escalation_tier / action_code.
    ---------------------------------------------------------------------------
    DECLARE @latest TABLE
    (
        check_id           BIGINT        NOT NULL PRIMARY KEY,
        canon_ref          VARCHAR (8)   NOT NULL,
        severity           NVARCHAR (12) NOT NULL,
        escalation_tier    NVARCHAR (12) NOT NULL,
        action_code        NVARCHAR (64) NULL,
        detects            NVARCHAR (512) NULL,
        check_status       VARCHAR (15)  NOT NULL,
        check_value        REAL          NULL,
        baseline_threshold REAL          NULL,
        status_change      BIT           NULL,
        is_flapping        BIT           NULL,
        base_object_name   NVARCHAR (128) NULL
    );

    ;WITH ranked AS
    (
        SELECT lc.check_id, lc.check_status, lc.check_value, lc.baseline_threshold,
               lc.status_change, lc.is_flapping,
               rn = ROW_NUMBER() OVER (PARTITION BY lc.check_id ORDER BY lc.snapshot_time DESC)
        FROM dbo.sqlwatch_logger_check lc
        WHERE lc.sql_instance = @sql_instance
    )
    INSERT INTO @latest (check_id, canon_ref, severity, escalation_tier, action_code, detects,
                         check_status, check_value, baseline_threshold, status_change, is_flapping,
                         base_object_name)
    SELECT r.check_id, m.canon_ref, m.severity, m.escalation_tier, m.action_code, m.detects,
           r.check_status, r.check_value, r.baseline_threshold, r.status_change, r.is_flapping,
           mc.base_object_name
    FROM ranked r
    LEFT JOIN dbo.sqlwatch_meta_check mc
        ON mc.sql_instance = @sql_instance AND mc.check_id = r.check_id
    -- The config row for this check carries check_template_id for an expanded per-DB check
    -- (the only table that does — dbo.sqlwatch_meta_check does NOT) AND check_enabled (a
    -- DISABLED check must neither alert nor "recover": the engine skips it, so its logger
    -- history is stale — the live run showed disabled/scoped-out checks still notifying).
    -- It is local (this proc runs in the product DB). The check_enabled=1 predicate below
    -- makes this join effectively inner: every shipped/expanded check has a config row.
    LEFT JOIN dbo.sqlwatch_config_check cfg
        ON cfg.check_id = r.check_id
    -- Resolve canon semantics by a DIRECT check_id match (instance-scoped negative-id checks)
    -- OR, for an expanded positive-id per-DB check (check_template_id set), via the bridged
    -- canon row whose check_template_id matches. CROSS APPLY (not OUTER) preserves the original
    -- INNER-JOIN drop-if-unresolved semantics; a ranked row with no resolvable meta is dropped.
    -- The ORDER BY prefers the direct match when both branches could resolve.
    CROSS APPLY (
        SELECT TOP (1) m.canon_ref, m.severity, m.escalation_tier, m.action_code, m.detects
        FROM adba.check_meta m
        WHERE m.enabled = 1
          AND ( m.check_id = r.check_id
                OR ( cfg.check_template_id IS NOT NULL
                     AND m.check_template_id = cfg.check_template_id ) )
        ORDER BY CASE WHEN m.check_id = r.check_id THEN 0 ELSE 1 END
    ) AS m
    WHERE r.rn = 1
      AND cfg.check_enabled = 1    -- disabled checks never alert / never "recover"
      AND NOT EXISTS (SELECT 1 FROM adba.vw_accepted_risk ar WHERE ar.check_id = r.check_id);

    DECLARE @check_id BIGINT, @canon_ref VARCHAR (8), @severity NVARCHAR (12),
            @tier NVARCHAR (12), @action_code NVARCHAR (64), @detects NVARCHAR (512),
            @status VARCHAR (15), @check_value REAL, @baseline REAL,
            @status_change BIT, @is_flapping BIT, @object_name NVARCHAR (128);

    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT l.check_id, l.canon_ref, l.severity, l.escalation_tier, l.action_code, l.detects,
               l.check_status, l.check_value, l.baseline_threshold, l.status_change, l.is_flapping,
               l.base_object_name
        FROM @latest l
        -- Only rows worth a notification: a current breach, OR a recovery (now OK but the
        -- status changed this run — i.e. it was breaching and just cleared). A FIRST-EVER
        -- evaluation that lands OK also has status_change=1 (SQLWATCH flags the transition
        -- from "never evaluated"), but nothing recovered — the live run emitted a pile of
        -- bogus "RECOVERED ... back to OK" notices for checks that had never breached. A
        -- recovery therefore requires a PRIOR breaching row in the logger history.
        WHERE l.check_status IN ('WARNING', 'CRITICAL')
           OR (l.check_status = 'OK' AND l.status_change = 1
               AND EXISTS (SELECT 1
                           FROM dbo.sqlwatch_logger_check h
                           WHERE h.sql_instance = @sql_instance
                             AND h.check_id = l.check_id
                             AND h.check_status IN ('WARNING', 'CRITICAL')));

    OPEN c;
    FETCH NEXT FROM c INTO @check_id, @canon_ref, @severity, @tier, @action_code, @detects,
                           @status, @check_value, @baseline, @status_change, @is_flapping, @object_name;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRY
            -- Per-database checks carry the database in the ref (as usp_process_remediations
            -- does). Without it, the first low-space database would silence all the others.
            DECLARE @trigger_ref NVARCHAR (256) =
                CONCAT(N'chk:', @canon_ref, CASE WHEN @object_name IS NOT NULL THEN N':' + @object_name END);
            DECLARE @is_recovery BIT = CASE WHEN @status = 'OK' THEN 1 ELSE 0 END;

            -- ---------------------------------------------------------------
            -- Resolve the EFFECTIVE severity for this alert.
            --   * recovery            -> Info (a "back to OK" notice).
            --   * breach + no engine action this cycle -> the check's severity.
            --   * breach modulated by the remediation engine THIS cycle (canon §3):
            --        success   -> Info (auto-remediated FYI)
            --        failed    -> escalate one tier
            --        else      -> the check's severity (deferred / blocked / approval)
            -- ufn_severity_to_tier maps the final severity -> tier (single source of truth;
            -- the consumer re-derives the tier identically, so Emergency severity pages).
            -- ---------------------------------------------------------------
            DECLARE @eff_severity NVARCHAR (12) = @severity;
            DECLARE @alert_kind   NVARCHAR (16) = N'alert';     -- vs 'recovery'
            DECLARE @mod_outcome  NVARCHAR (16) = NULL;

            IF @is_recovery = 1
            BEGIN
                SET @eff_severity = N'Info';
                SET @alert_kind   = N'recovery';
            END
            ELSE
            BEGIN
                -- Most recent remediation_audit outcome for this check (any per-object
                -- trigger_ref under the check prefix) inside this cycle.
                SELECT TOP (1) @mod_outcome = ra.outcome
                FROM adba.remediation_audit ra
                WHERE ra.sql_instance = @sql_instance
                  AND (ra.trigger_ref = @trigger_ref
                       OR LEFT(ra.trigger_ref, LEN(@trigger_ref) + 1) = @trigger_ref + N':')
                  AND ISNULL(ra.completed_utc, ra.started_utc) > DATEADD(MINUTE, -@cycle_min, SYSUTCDATETIME())
                ORDER BY ISNULL(ra.completed_utc, ra.started_utc) DESC, ra.audit_id DESC;

                IF @mod_outcome = N'success'
                BEGIN
                    -- A SAFE_AUTO remediation fixed it this cycle: downgrade to an Info FYI.
                    SET @eff_severity = N'Info';
                    SET @alert_kind   = N'remediated';
                END
                ELSE IF @mod_outcome = N'failed'
                BEGIN
                    -- The robot tried and FAILED: escalate one tier (louder).
                    SET @eff_severity =
                        CASE @severity
                            WHEN N'Info'      THEN N'Warning'
                            WHEN N'Warning'   THEN N'Critical'
                            WHEN N'Critical'  THEN N'Emergency'
                            WHEN N'Emergency' THEN N'Emergency'   -- already top
                            ELSE @severity
                        END;
                END;
                -- deferred / blocked / NULL (no action) -> keep the check's severity.
            END;

            -- Final tier from the effective severity (single source of truth, canon §3).
            DECLARE @eff_tier NVARCHAR (12) =
                (SELECT escalation_tier FROM adba.ufn_severity_to_tier(@eff_severity));
            SET @eff_tier = ISNULL(@eff_tier, @tier);

            -- ---------------------------------------------------------------
            -- DEDUP: do not re-enqueue an UNCHANGED still-active breach. The dedup key
            -- mirrors the consumer's (instance | canon_ref | trigger_ref | tier). We probe
            -- BOTH the outbound spool (already-rendered alerts) and the not-yet-consumed
            -- ADBA_NOTIFY queue items so two ticks before the consumer runs don't double-enqueue.
            -- A recovery, a NEW breach, or a status_change row is never suppressed here.
            -- ---------------------------------------------------------------
            DECLARE @dedup_key NVARCHAR (256) =
                CONCAT_WS(N'|', @sql_instance, ISNULL(@canon_ref, N'-'), @trigger_ref, @eff_tier);

            DECLARE @suppress BIT = 0;
            -- Tested on the check's own severity: a repair that fails during planned work raises
            -- a Critical finding to Emergency, and that must not break the quiet.
            IF @quiet = 1 AND @is_recovery = 0 AND @severity <> N'Emergency'
                SET @suppress = 1;
            IF @is_recovery = 0 AND ISNULL(@status_change, 0) = 0
            BEGIN
                IF EXISTS
                (
                    SELECT 1 FROM adba.outbound_message o
                    WHERE o.sql_instance = @sql_instance
                      AND o.dedup_key = @dedup_key
                      AND o.exec_status IN (N'pending', N'sending', N'sent')
                      AND o.created_utc > DATEADD(MINUTE, -@dedup_min, SYSUTCDATETIME())
                )
                    SET @suppress = 1;

                IF @suppress = 0 AND EXISTS
                (
                    SELECT 1 FROM dbo.sqlwatch_meta_action_queue q
                    WHERE q.sql_instance = @sql_instance
                      AND q.action_exec_type = N'ADBA_NOTIFY'
                      AND (q.exec_status IS NULL OR q.exec_status = N'PROCESSING')
                      AND JSON_VALUE(q.action_exec, N'$.dedup_hint') = @dedup_key
                )
                    SET @suppress = 1;
            END;

            -- Say where it moved: 'failed over' alone leaves the reader to look it up.
            IF @canon_ref = 'I1' AND @is_recovery = 0
                SELECT TOP (1) @detects = CONCAT(@detects, N': ',
                           CASE WHEN e.subject LIKE N'group:%' THEN CONCAT(N'this server became the primary of availability group ', SUBSTRING(e.subject, 7, 128))
                                WHEN e.event_type = N'restart' THEN CONCAT(N'restarted on ', e.to_value)
                                ELSE CONCAT(N'moved from ', e.from_value, N' to ', e.to_value) END,
                           N', ', CONVERT(NVARCHAR (16), e.event_time, 120), N' server time')
                FROM adba.availability_event e
                WHERE e.sql_instance = @sql_instance AND e.event_type IN (N'failover', N'restart')
                ORDER BY e.event_id DESC;

            -- A short human summary for the descriptor (the consumer also derives its own).
            DECLARE @summary NVARCHAR (1000) =
                CASE WHEN @is_recovery = 1
                     THEN CONCAT(N'RECOVERED: ', @canon_ref,
                                 CASE WHEN @object_name IS NOT NULL THEN N' (' + @object_name + N')' ELSE N'' END,
                                 N' is back to OK on ', @sql_instance)
                     WHEN @alert_kind = N'remediated'
                     THEN CONCAT(N'AUTO-REMEDIATED: ', @canon_ref, N' (', ISNULL(@detects, @canon_ref),
                                 N')', CASE WHEN @object_name IS NOT NULL THEN N' for ' + @object_name END,
                                 N' breached and was auto-fixed on ', @sql_instance)
                     ELSE CONCAT(@status, N': ', @canon_ref, N' (', ISNULL(@detects, @canon_ref),
                                 N')', CASE WHEN @object_name IS NOT NULL THEN N' for ' + @object_name END,
                                 N' on ', @sql_instance,
                                 CASE WHEN @check_value IS NOT NULL
                                      THEN CONCAT(N' [value=', CONVERT(NVARCHAR(40), @check_value),
                                                  CASE WHEN @baseline IS NOT NULL
                                                       THEN N', threshold=' + CONVERT(NVARCHAR(40), @baseline) ELSE N'' END,
                                                  N']')
                                      ELSE N'' END)
                END;

            -- ---------------------------------------------------------------
            -- Build the ADBA_NOTIFY 'alert' descriptor — EXACTLY the shape
            -- usp_process_notifications consumes (kind/severity/canon_ref/trigger_ref + a
            -- summary in params, and a dedup_hint so a second pre-consume tick self-dedups).
            -- kind is always 'alert' on the wire (the consumer's template family); the
            -- recovery/remediated nuance rides in $.severity (Info) + the summary text.
            -- ---------------------------------------------------------------
            DECLARE @exec_alert NVARCHAR (MAX) =
            (
                SELECT kind        = N'alert',
                       canon_ref   = @canon_ref,
                       trigger_ref = @trigger_ref,
                       severity    = @eff_severity,
                       dedup_hint  = @dedup_key,
                       params      = JSON_QUERY(
                           (SELECT summary    = @summary,
                                   alert_kind = @alert_kind,
                                   object     = @object_name,
                                   check_value = @check_value,
                                   threshold   = @baseline
                            FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES))
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            IF @suppress = 1
            BEGIN
                IF @debug = 1
                    PRINT CONCAT(N'[process_alerts] SUPPRESS (', CASE WHEN @quiet = 1 THEN N'quiet period' ELSE N'unchanged' END, N') ', @dedup_key);
            END
            ELSE IF @debug = 1
            BEGIN
                PRINT CONCAT(N'[process_alerts] ENQUEUE tier=', @eff_tier, N' sev=', @eff_severity,
                             N' kind=', @alert_kind, N' ref=', @trigger_ref,
                             N' exec=', @exec_alert);
            END
            ELSE
            BEGIN
                INSERT INTO dbo.sqlwatch_meta_action_queue
                    (sql_instance, action_exec_type, action_exec, exec_status)
                VALUES
                    (@sql_instance, N'ADBA_NOTIFY', @exec_alert, NULL);
            END;
        END TRY
        BEGIN CATCH
            -- One check's alert build must not abort the sweep. Log + continue.
            DECLARE @err NVARCHAR (MAX) =
                CONCAT(N'process_alerts failed for check ', @check_id, N' (', @canon_ref, N'): ',
                       ERROR_MESSAGE());
            BEGIN TRY
                EXEC dbo.usp_sqlwatch_internal_log
                    @proc_id = @@PROCID,
                    @process_stage = 'ADBA-PROCESS-ALERTS',
                    @process_message = @err,
                    @process_message_type = 'ERROR';
            END TRY
            BEGIN CATCH
                -- logging is best-effort; never abort the sweep.
            END CATCH;
        END CATCH;

        FETCH NEXT FROM c INTO @check_id, @canon_ref, @severity, @tier, @action_code, @detects,
                               @status, @check_value, @baseline, @status_change, @is_flapping, @object_name;
    END;

    CLOSE c;
    DEALLOCATE c;
END;
GO
