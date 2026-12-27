-- =============================================================================
-- adba.usp_change_withdraw — take back aDBA's own requests that the settings no longer call for.
-- =============================================================================
-- Called after a person changes the mode or one fix. A request aDBA raised under "ask first" would
-- otherwise go on waiting for a person after its fix was set to automatic, and hold that fix up.
--
--   the fix is now automatic   the request is closed. If the problem is still there, the next run
--                              raises it again and the guards and windows decide, as always.
--   the fix is now off         the request is closed, because approving it could not run anything.
--
-- Left alone: what a person asked for, and requests that a guard sent to a person (they carry
-- guard results), because those need a decision in every mode. Nothing here runs a fix.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_change_withdraw]
    @actor SYSNAME = N'system'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @take TABLE (change_id BIGINT PRIMARY KEY, approval_id BIGINT, incident_id BIGINT, note NVARCHAR (200));
    BEGIN TRANSACTION;

    INSERT INTO @take (change_id, approval_id, incident_id, note)
    SELECT cr.change_id, cr.approval_id, cr.incident_id,
           CASE WHEN a.enabled = 0 THEN N'Withdrawn: this fix was switched off.'
                WHEN a.guard_set IS NOT NULL THEN N'Withdrawn: aDBA may now do this without asking when every safety rule allows it. If one does not, it asks again.'
                ELSE N'Withdrawn: aDBA may now do this without asking, and will if it is still needed.' END
    FROM adba.change_request cr WITH (UPDLOCK)
    JOIN adba.approval ap WITH (UPDLOCK) ON ap.approval_id = cr.approval_id AND ap.status = N'pending'
    JOIN adba.action_catalog a ON a.action_code = cr.action_code
    WHERE cr.state = N'awaiting_approval' AND cr.requested_by = N'system'
      AND ( a.enabled = 0
            OR ( a.tier = N'SAFE_AUTO'
                 AND NOT EXISTS (SELECT 1 FROM adba.remediation_audit ra
                                 WHERE ra.change_id = cr.change_id AND ra.guard_results IS NOT NULL) ) );

    UPDATE ap SET status = N'expired', decided_utc = SYSUTCDATETIME()
    FROM adba.approval ap JOIN @take t ON t.approval_id = ap.approval_id;

    UPDATE i SET status = N'closed', closed_utc = SYSUTCDATETIME()
    FROM adba.incident i JOIN @take t ON t.incident_id = i.incident_id
    WHERE i.status = N'open';

    INSERT INTO adba.remediation_audit
        (sql_instance, action_code, tier, trigger_ref, approval_id, outcome, error_text, actor, completed_utc,
         resolved_impact, resolved_change_class, change_id)
    SELECT cr.sql_instance, cr.action_code, cr.tier, cr.trigger_ref, cr.approval_id, N'blocked', t.note, @actor, SYSUTCDATETIME(),
           cr.resolved_impact, cr.change_class, cr.change_id
    FROM adba.change_request cr JOIN @take t ON t.change_id = cr.change_id;

    -- closed_by stays 'system', so this never counts as a person saying no to the fix.
    UPDATE cr
    SET state = N'cancelled', closed_outcome = N'cancelled', closed_by = N'system', closed_note = t.note,
        closed_utc = SYSUTCDATETIME(), modified_utc = SYSUTCDATETIME()
    FROM adba.change_request cr JOIN @take t ON t.change_id = cr.change_id;

    COMMIT TRANSACTION;
END;
GO
