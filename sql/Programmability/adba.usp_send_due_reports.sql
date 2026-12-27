-- =============================================================================
-- adba.usp_send_due_reports — queue the morning report and the weekly change report when due.
-- =============================================================================
-- Run by the 'aDBA - Digest' job every 15 minutes. The settings are read on each run, so a change
-- on the Settings page counts at once, and a server that was off at the hour sends when it is back.
--
--   morning_email_enabled   true | false
--   morning_email_hour      0 to 23, server time; both reports go out from this hour on
--   change_report_day       1 = Monday to 7 = Sunday, 0 = never; covers the seven days before
--
--   @at_local   the moment to decide for (tests)
-- =============================================================================
CREATE PROCEDURE [adba].[usp_send_due_reports]
    @at_local DATETIME2 (0) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @at_local = ISNULL(@at_local, CONVERT(DATETIME2 (0), SYSDATETIME()));
    DECLARE @today DATE = CONVERT(DATE, @at_local), @enabled NVARCHAR (10), @hour INT, @day INT;
    SELECT @enabled = MAX(CASE config_key WHEN N'morning_email_enabled' THEN config_value END),
           @hour    = MAX(CASE config_key WHEN N'morning_email_hour' THEN TRY_CONVERT(INT, config_value) END),
           @day     = MAX(CASE config_key WHEN N'change_report_day' THEN TRY_CONVERT(INT, config_value) END)
    FROM adba.config WHERE config_key IN (N'morning_email_enabled', N'morning_email_hour', N'change_report_day');

    -- Without a morning report nobody would ever collect the Info notices.
    IF @enabled = N'false'
        UPDATE adba.outbound_message SET exec_status = N'suppressed'
        WHERE digest_batch < @today AND escalation_tier = N'Info' AND exec_status = N'pending';

    IF DATEPART(HOUR, @at_local) < ISNULL(@hour, 7) RETURN;

    IF ISNULL(@enabled, N'true') <> N'false'
        EXEC adba.usp_build_digest @batch_date = @today;

    -- 1 January 1900 was a Monday, so this does not depend on SET DATEFIRST.
    IF DATEDIFF(DAY, '19000101', @today) % 7 + 1 = ISNULL(@day, 1)
    BEGIN
        DECLARE @yesterday DATE = DATEADD(DAY, -1, @today);
        EXEC adba.usp_build_change_report @last_day = @yesterday, @days = 7;
    END;
END;
GO
