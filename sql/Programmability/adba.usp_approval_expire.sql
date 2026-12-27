-- =============================================================================
-- adba.usp_approval_expire — close approval requests nobody answered in time.
-- =============================================================================
-- A request is valid until adba.approval.expires_utc. Before this procedure existed it was only
-- marked expired when someone opened its link, so a request nobody saw stayed 'pending', its
-- incident stayed open, and adba.usp_process_remediations never raised that change again.
--
-- Sets such requests to 'expired' and closes the incident of every expired request, whoever
-- expired it, when nothing else on that incident is waiting.
-- If the problem is still there, the next run raises a new request with current facts.
--
-- Run at the start of every adba.usp_process_remediations. Decided requests are never touched.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_approval_expire]
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @now DATETIME2 (3) = SYSUTCDATETIME();

    UPDATE adba.approval
        SET status = N'expired', decided_utc = @now
    WHERE status = N'pending' AND expires_utc <= @now;

    UPDATE i
        SET status = N'closed', closed_utc = @now
    FROM adba.incident i
    WHERE i.status = N'open'
      AND EXISTS (SELECT 1 FROM adba.approval e WHERE e.incident_id = i.incident_id AND e.status = N'expired')
      AND NOT EXISTS (SELECT 1 FROM adba.approval a
                      WHERE a.incident_id = i.incident_id AND a.status IN (N'pending', N'approved'));
END;
GO
