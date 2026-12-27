-- =============================================================================
-- adba.ufn_action_title — what a fix is called in emails and alerts.
-- =============================================================================
-- The same names as Get-ReportActionTitle in scripts/aDBAReportHtml.psm1, so an email and the app
-- call a change the same thing; tests/Notifications.Tests.ps1 compares them. An action added by
-- hand has its name from adba.action_catalog.
-- =============================================================================
CREATE FUNCTION [adba].[ufn_action_title] (@action_code NVARCHAR (64))
RETURNS TABLE
AS
RETURN
(
    SELECT title = CASE @action_code
        WHEN N'clear_single_plan' THEN N'Clear one cached query plan'
        WHEN N'cycle_errorlog' THEN N'Start a new SQL Server error log'
        WHEN N'fix_config_drift' THEN N'Set the server and database options to best practice'
        WHEN N'grow_file' THEN N'Grow a database file'
        WHEN N'index_rebuild' THEN N'Rebuild an index'
        WHEN N'kill_blocker' THEN N'End a blocking session'
        WHEN N'remove_crash_dumps' THEN N'Delete old crash dumps'
        WHEN N'repair_corruption' THEN N'Deal with corruption'
        WHEN N'retry_job' THEN N'Run a failed job again'
        WHEN N'run_backup' THEN N'Back up a database'
        WHEN N'run_checkdb' THEN N'Check a database for corruption'
        WHEN N'update_statistics' THEN N'Update statistics'
        ELSE ISNULL((SELECT ac.display_name FROM adba.action_catalog ac WHERE ac.action_code = @action_code), @action_code) END
);
GO
