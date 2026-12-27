-- =============================================================================
-- adba.usp_change_cancel — stop a scheduled change that has not started.
-- =============================================================================
-- Takes the queue item before the worker can (the same NULL exec_status test the worker claims
-- with), so a change is either cancelled or run, never both.
--   @result  cancelled | too_late (it has started, finished or was never scheduled)
-- A change still waiting for a decision is refused with adba.usp_approval_decide.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_change_cancel]
    @change_id BIGINT,
    @reason    NVARCHAR (1000) = NULL,
    @actor     SYSNAME         = NULL,
    @result    NVARCHAR (16)   = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @result = N'too_late';
    SET @actor = ISNULL(NULLIF(@actor, N'system'), ORIGINAL_LOGIN());
    SET @reason = NULLIF(LTRIM(RTRIM(@reason)), N'');

    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @change_id AND state = N'scheduled')
        RETURN;

    BEGIN TRANSACTION;
    UPDATE dbo.sqlwatch_meta_action_queue
    SET exec_status = 'FAILED', exec_time_start = SYSDATETIME(), exec_time_end = SYSDATETIME()
    WHERE action_exec_type = 'ADBA_REMEDIATE' AND exec_status IS NULL
      AND ISJSON(action_exec) = 1 AND TRY_CONVERT(BIGINT, JSON_VALUE(action_exec, '$.change_id')) = @change_id;
    IF @@ROWCOUNT = 0
    BEGIN
        COMMIT TRANSACTION;
        RETURN;
    END;

    INSERT INTO adba.remediation_audit
        (sql_instance, action_code, tier, trigger_ref, approval_id, outcome, error_text, actor, completed_utc,
         resolved_impact, resolved_change_class, change_id)
    SELECT sql_instance, action_code, tier, trigger_ref, approval_id, N'blocked',
           CONCAT(N'cancelled before it started', N': ' + @reason), @actor, SYSUTCDATETIME(), resolved_impact, change_class, change_id
    FROM adba.change_request WHERE change_id = @change_id;

    UPDATE adba.change_request
    SET state = N'cancelled', closed_outcome = N'cancelled', closed_by = @actor, closed_note = @reason,
        closed_utc = SYSUTCDATETIME(), modified_utc = SYSUTCDATETIME()
    WHERE change_id = @change_id;
    COMMIT TRANSACTION;
    SET @result = N'cancelled';
END;
GO
