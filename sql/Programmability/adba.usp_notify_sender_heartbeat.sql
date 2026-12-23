-- =============================================================================
-- adba.usp_notify_sender_heartbeat — records when the notification sender last ran.
-- =============================================================================
-- adba.usp_health_report reads the value to say whether alerts are being delivered. A
-- procedure, so the sender's login needs no write access to adba.config.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_notify_sender_heartbeat]
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @now NVARCHAR (30) = CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126);

    UPDATE adba.config SET config_value = @now WHERE config_key = N'notify_sender_last_run_utc';
    IF @@ROWCOUNT = 0
        INSERT INTO adba.config (config_key, config_value, data_type, description)
        VALUES (N'notify_sender_last_run_utc', @now, N'string', N'When the notification sender last ran (written by the sender).');
END;
GO
