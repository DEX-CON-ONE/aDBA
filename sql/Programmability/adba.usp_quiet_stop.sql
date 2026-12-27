-- adba.usp_quiet_stop — end every one-off quiet period now. See adba.usp_quiet_start.
-- A weekly quiet window (no end date) is left alone: disable its adba.maintenance_window row.
CREATE PROCEDURE [adba].[usp_quiet_stop]
    @actor SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ended INT;
    SET @actor = ISNULL(@actor, ORIGINAL_LOGIN());
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = @actor;
    UPDATE adba.maintenance_window
    SET enabled = 0, modified_utc = SYSUTCDATETIME(), modified_by = @actor
    WHERE window_type = N'quiet' AND enabled = 1 AND active_to_date IS NOT NULL;
    SET @ended = @@ROWCOUNT;
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = NULL;
    SELECT quiet_periods_ended = @ended;
END;
GO
