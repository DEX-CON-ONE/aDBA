-- =============================================================================
-- adba.usp_window_save — add a maintenance, blackout or quiet window, or change one.
-- =============================================================================
-- @window_id NULL adds a window. Otherwise the window is changed, except for its name: the
-- shipped window is seeded by name, so a renamed one would come back on the next upgrade.
-- Windows are switched off, not deleted, so past changes keep the window they ran in.
-- Times are the server's local time. An end before the start means the next morning.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_window_save]
    @window_id        INT            = NULL OUTPUT,
    @name             NVARCHAR (128) = NULL,
    @window_type      NVARCHAR (16),
    @days_of_week     TINYINT,
    @start_time       TIME (0),
    @end_time         TIME (0),
    @active_from_date DATE           = NULL,
    @active_to_date   DATE           = NULL,
    @enabled          BIT            = 1,
    @actor            SYSNAME        = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET @name = NULLIF(LTRIM(RTRIM(@name)), N'');
    IF @window_type IS NULL OR @window_type NOT IN (N'maintenance', N'blackout', N'quiet')
        THROW 50100, 'Choose maintenance, blackout or quiet.', 1;
    IF @days_of_week IS NULL OR @days_of_week NOT BETWEEN 1 AND 127
        THROW 50100, 'Choose at least one day.', 1;
    IF @start_time IS NULL OR @end_time IS NULL OR @start_time = @end_time
        THROW 50100, 'The start and end times must be different.', 1;
    IF @active_to_date < @active_from_date
        THROW 50100, 'The last date is before the first date.', 1;
    IF @window_id IS NULL AND @name IS NULL
        THROW 50100, 'Give the window a name.', 1;
    IF @window_id IS NULL AND EXISTS (SELECT 1 FROM adba.maintenance_window WHERE name = @name)
        THROW 50100, 'There is already a window with that name.', 1;
    IF @window_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM adba.maintenance_window WHERE window_id = @window_id)
        THROW 50100, 'There is no such window.', 1;

    SET @actor = ISNULL(@actor, ORIGINAL_LOGIN());
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = @actor;
    IF @window_id IS NULL
    BEGIN
        INSERT INTO adba.maintenance_window (name, days_of_week, start_time, end_time, timezone, window_type,
                                             active_from_date, active_to_date, enabled, modified_by)
        VALUES (@name, @days_of_week, @start_time, @end_time, N'server-local', @window_type,
                @active_from_date, @active_to_date, ISNULL(@enabled, 1), @actor);
        SET @window_id = SCOPE_IDENTITY();
    END
    ELSE
        UPDATE adba.maintenance_window
        SET window_type = @window_type, days_of_week = @days_of_week, start_time = @start_time, end_time = @end_time,
            active_from_date = @active_from_date, active_to_date = @active_to_date, enabled = ISNULL(@enabled, 1),
            modified_utc = SYSUTCDATETIME(), modified_by = @actor
        WHERE window_id = @window_id;
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = NULL;
END;
GO
