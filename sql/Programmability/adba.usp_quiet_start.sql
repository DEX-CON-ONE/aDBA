-- =============================================================================
-- adba.usp_quiet_start / adba.usp_quiet_stop — hold back alerts during planned work.
-- =============================================================================
--   EXEC adba.usp_quiet_start @minutes = 90, @reason = N'Patching';
--   EXEC adba.usp_quiet_stop;
--
-- Checks keep running and the report keeps showing what they find. Only sending stops, and
-- corruption (an Emergency check) is still sent. The period ends by itself; whatever is still
-- wrong is then reported.
--
-- The limit is 12 hours, so a forgotten quiet period cannot hide a problem for long. For work
-- that repeats every week, add a row to adba.maintenance_window with window_type 'quiet'.
-- To stop aDBA from making changes as well, use a 'blackout' window.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_quiet_start]
    @minutes INT            = 60,
    @reason  NVARCHAR (60)  = N'planned work',
    @actor   SYSNAME        = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF @minutes IS NULL OR @minutes < 1 OR @minutes > 720
        THROW 50020, 'quiet_start: @minutes must be between 1 and 720', 1;

    DECLARE @from DATETIME2 (0) = SYSDATETIME();
    DECLARE @to DATETIME2 (0) = DATEADD(MINUTE, @minutes, @from);

    SET @actor = ISNULL(@actor, ORIGINAL_LOGIN());
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = @actor;
    -- The date bounds apply to the day the window starts, so a period that passes midnight works.
    INSERT INTO adba.maintenance_window (name, days_of_week, start_time, end_time, window_type,
                                         active_from_date, active_to_date, enabled, modified_utc, modified_by)
    VALUES (CONCAT(ISNULL(@reason, N'planned work'), N', until ', CONVERT(NVARCHAR (16), @to, 120), N' (', LEFT(CONVERT(NVARCHAR (36), NEWID()), 8), N')'),
            127, CONVERT(TIME (0), @from), CONVERT(TIME (0), @to), N'quiet',
            CONVERT(DATE, @from), CONVERT(DATE, @from), 1, SYSUTCDATETIME(), @actor);
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = NULL;

    SELECT quiet_until = @to;
END;
GO
