-- =============================================================================
-- adba.ufn_check_reading — what a check's raw number means, for alerts and reports.
-- =============================================================================
-- Empty when the number is an internal score with no plain reading: "0.5" helps nobody.
-- Says the same as Get-ReportCheckReading in scripts/aDBAReportHtml.psm1.
-- =============================================================================
CREATE FUNCTION [adba].[ufn_check_reading] (@canon_ref VARCHAR (8), @value REAL)
RETURNS TABLE
AS
RETURN
(
    SELECT reading = CASE
        WHEN @value IS NULL THEN N''
        WHEN @canon_ref = 'B1' AND @value >= 9999 THEN N'At least one database has no full backup on record.'
        WHEN @canon_ref = 'B1' THEN CONCAT(N'The oldest full backup is ', v.n, N' hours old.')
        WHEN @canon_ref = 'B2' AND @value >= 9999 THEN N'At least one database has no log backup on record.'
        WHEN @canon_ref = 'B2' THEN CONCAT(N'The oldest log backup is ', v.n, N' hours old.')
        WHEN @canon_ref = 'A3' THEN CONCAT(N'Crash dumps written in the last 7 days: ', v.n, N'.')
        WHEN @canon_ref = 'C1' AND @value >= 9999 THEN N'At least one database has no successful integrity check on record.'
        WHEN @canon_ref = 'C1' THEN CONCAT(N'The last clean integrity check was ', v.n, N' days ago.')
        WHEN @canon_ref = 'C2' THEN CONCAT(N'Damaged pages recorded: ', v.n, N'.')
        WHEN @canon_ref = 'D4' THEN CONCAT(N'Old crash dumps use ', v.n, N' GB that can be freed.')
        WHEN @canon_ref = 'G1' THEN CONCAT(N'Jobs that failed the last time they ran: ', v.n, N'.')
        WHEN @canon_ref = 'H1' THEN CONCAT(N'Settings that differ from best practice: ', v.n, N'.')
        ELSE N'' END
    FROM (SELECT n = CONVERT(NVARCHAR (30), CONVERT(DECIMAL (18, 0), CASE WHEN ABS(@value) < 1E15 THEN @value END))) v
);
GO
