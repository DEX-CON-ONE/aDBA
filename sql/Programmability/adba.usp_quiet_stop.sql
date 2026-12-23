-- adba.usp_quiet_stop — end every one-off quiet period now. See adba.usp_quiet_start.
-- A weekly quiet window (no end date) is left alone: disable its adba.maintenance_window row.
CREATE PROCEDURE [adba].[usp_quiet_stop]
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE adba.maintenance_window
    SET enabled = 0, modified_utc = SYSUTCDATETIME(), modified_by = SUSER_SNAME()
    WHERE window_type = N'quiet' AND enabled = 1 AND active_to_date IS NOT NULL;
    SELECT quiet_periods_ended = @@ROWCOUNT;
END;
GO
