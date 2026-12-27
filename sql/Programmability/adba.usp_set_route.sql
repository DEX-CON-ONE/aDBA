-- adba.usp_set_route — switch one alert route (severity to channel) on or off.
-- The last route for Emergency alerts cannot be switched off.
CREATE PROCEDURE [adba].[usp_set_route]
    @escalation_tier NVARCHAR (16),
    @channel         NVARCHAR (16),
    @enabled         BIT,
    @actor           SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF @enabled IS NULL OR NOT EXISTS (SELECT 1 FROM adba.notification_route WHERE escalation_tier = @escalation_tier AND channel = @channel)
        THROW 50100, 'There is no such alert route.', 1;
    IF @enabled = 0 AND @escalation_tier = N'Emergency'
       AND NOT EXISTS (SELECT 1 FROM adba.notification_route
                       WHERE escalation_tier = N'Emergency' AND enabled = 1 AND channel NOT IN (@channel, N'ROLLUP'))
        THROW 50100, 'Emergency alerts must go somewhere. Switch another route on first.', 1;

    SET @actor = ISNULL(@actor, ORIGINAL_LOGIN());
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = @actor;
    UPDATE adba.notification_route SET enabled = @enabled
    WHERE escalation_tier = @escalation_tier AND channel = @channel AND enabled <> @enabled;
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = NULL;
END;
GO
