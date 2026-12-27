-- =============================================================================
-- adba.usp_change_open — open one change: queue it, or ask a person first.
-- =============================================================================
-- The one place that turns "this action should run on this target" into rows. Internal: called
-- by adba.usp_remediation_dispatch (a check asked) and adba.usp_change_raise (a person asked),
-- which have already decided the tier. It makes no decision and runs nothing.
--
--   @needs_approval = 0   change 'scheduled'          + audit 'success' + ADBA_REMEDIATE item
--   @needs_approval = 1   change 'awaiting_approval'  + incident + approval + audit 'blocked'
--                         + ADBA_NOTIFY item, from which the sender mints the emailed link
--
-- @params_json is the typed target object the worker binds (never SQL text). The approval holds
-- no token: the sender or the app mints one later and stores only its hash.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_change_open]
    @action_code    NVARCHAR (64),
    @sql_instance   VARCHAR (32),
    @tier           NVARCHAR (16),
    @needs_approval BIT,
    @trigger_ref    NVARCHAR (256)  = NULL,
    @params_json    NVARCHAR (MAX)  = NULL,
    @application_id INT             = NULL,
    @window_id      INT             = NULL,
    @guard_results  NVARCHAR (MAX)  = NULL,
    @context        NVARCHAR (MAX)  = NULL,   -- what was seen, for the person deciding
    @severity       NVARCHAR (16)   = NULL,   -- of the check behind it; Warning when a person asked
    @summary        NVARCHAR (1000) = NULL,   -- incident text, when a person must decide
    @audit_note     NVARCHAR (MAX)  = NULL,
    @requested_by   SYSNAME         = N'system',
    @reason         NVARCHAR (1000) = NULL,
    @change_id      BIGINT          = NULL OUTPUT,
    @audit_id       BIGINT          = NULL OUTPUT,
    @approval_id    BIGINT          = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @approval_id = NULL;

    DECLARE @impact NVARCHAR (24), @class NVARCHAR (16), @is_reversible BIT, @rollback NVARCHAR (1000),
            @requires_window BIT, @incident_id BIGINT = NULL;
    SELECT @impact = service_impact, @class = change_class, @is_reversible = is_reversible,
           @rollback = rollback_capture, @requires_window = requires_window
    FROM adba.action_catalog WHERE action_code = @action_code;

    DECLARE @target NVARCHAR (512) = NULLIF(CONCAT_WS(N'.',
        JSON_VALUE(@params_json, N'$.database_name'), JSON_VALUE(@params_json, N'$.schema_name'),
        JSON_VALUE(@params_json, N'$.object_name'), JSON_VALUE(@params_json, N'$.index_name'),
        JSON_VALUE(@params_json, N'$.file_name'), JSON_VALUE(@params_json, N'$.job_name')), N'');

    BEGIN TRANSACTION;

    IF @needs_approval = 1
    BEGIN
        INSERT INTO adba.incident (sql_instance, severity, summary, status)
        VALUES (@sql_instance, ISNULL(@severity, N'Warning'), ISNULL(@summary, @action_code), N'open');
        SET @incident_id = SCOPE_IDENTITY();

        INSERT INTO adba.approval (incident_id, action_code, token_hash, single_use, expires_utc, status)
        VALUES (@incident_id, @action_code, NULL, 1, DATEADD(HOUR, 24, SYSUTCDATETIME()), N'pending');
        SET @approval_id = SCOPE_IDENTITY();
    END;

    INSERT INTO adba.change_request
        (sql_instance, application_id, action_code, tier, change_class, resolved_impact, state, trigger_ref, target_ref,
         params, risk_summary, rollback_plan, incident_id, approval_id, scheduled_window_id, scheduled_for_utc,
         context, requested_by, request_reason)
    VALUES
        (@sql_instance, @application_id, @action_code, @tier, ISNULL(@class, N'normal'), ISNULL(@impact, N'SERVICE_AFFECTING'),
         CASE WHEN @needs_approval = 1 THEN N'awaiting_approval' ELSE N'scheduled' END, @trigger_ref, @target, @params_json,
         CONCAT(CASE ISNULL(@impact, N'SERVICE_AFFECTING')
                     WHEN N'NON_IMPACTING' THEN N'No effect on users is expected.'
                     WHEN N'PERFORMANCE_IMPACTING' THEN N'Uses extra CPU, memory or disk while it runs.'
                     WHEN N'CONDITIONAL' THEN N'The effect on users depends on the size of the object.'
                     ELSE N'Can block or interrupt users while it runs.' END,
                CASE WHEN @requires_window = 1 AND JSON_VALUE(@params_json, N'$.run_now') = N'true' THEN N' It does not wait for a maintenance window, so it may run while people are working.'
                     WHEN @requires_window = 1 THEN N' It runs only in a maintenance window.' END),
         CASE WHEN @is_reversible = 1 THEN @rollback END, @incident_id, @approval_id, @window_id,
         CASE WHEN @needs_approval = 0 THEN SYSUTCDATETIME() END, @context, @requested_by, @reason);
    SET @change_id = SCOPE_IDENTITY();

    INSERT INTO adba.remediation_audit
        (sql_instance, action_code, tier, trigger_ref, before_snapshot, window_id, guard_results, approval_id,
         outcome, error_text, actor, resolved_impact, resolved_change_class, change_id)
    VALUES
        (@sql_instance, @action_code, @tier, @trigger_ref,
         CASE WHEN @needs_approval = 0
              THEN CASE WHEN @is_reversible = 1 THEN @rollback ELSE N'non-reversible action — no undo captured' END END,
         @window_id, @guard_results, @approval_id, CASE WHEN @needs_approval = 1 THEN N'blocked' ELSE N'success' END,
         @audit_note, @requested_by, @impact, @class, @change_id);
    SET @audit_id = SCOPE_IDENTITY();

    -- A small JSON descriptor, not SQL. $.params is embedded as an object (JSON_QUERY), and the
    -- worker binds each value in it through sp_executesql. An approved change is re-queued with
    -- the params on the ADBA_NOTIFY item, so it targets exactly what was shown.
    DECLARE @exec NVARCHAR (MAX) = CASE WHEN @needs_approval = 1 THEN
        (SELECT kind = N'approval_request', action_code = @action_code, incident_id = @incident_id,
                approval_id = @approval_id, change_id = @change_id, trigger_ref = @trigger_ref, params = JSON_QUERY(@params_json)
         FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
    ELSE
        (SELECT action_code = @action_code, audit_id = @audit_id, change_id = @change_id, trigger_ref = @trigger_ref,
                window_id = @window_id, params = JSON_QUERY(@params_json)
         FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
    END;
    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@sql_instance, CASE WHEN @needs_approval = 1 THEN N'ADBA_NOTIFY' ELSE N'ADBA_REMEDIATE' END, @exec, NULL);

    COMMIT TRANSACTION;
END;
GO
