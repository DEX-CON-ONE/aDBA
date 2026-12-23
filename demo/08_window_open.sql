-- demo/08_window_open.sql
-- =============================================================================
-- aDBA demo step 08 (OPEN) - MERGE-enable ONE narrow demo maintenance window.
--
-- The engine has NO per-DB window scope; we enforce discipline by TIME (a narrow,
-- today-only window) and DB scope by WHICH DB carries the induced breach (only
-- aDBA_demo has a window-gated J1 breach -> the only window-gated action touches
-- aDBA_demo). Window covers now-2m .. now+15m, today's weekday bit only, enabled=1.
--
-- ALWAYS paired with 08_window_close.sql. Never an instance-wide / always-on window.
-- Idempotent (MERGE on the unique name). Guarded.
--
--   sqlcmd -S <inst> -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo\08_window_open.sql
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

:setvar TargetDb "aDBA_demo"
DECLARE @TargetDb sysname = N'$(TargetDb)';
:r demo\_guard.sql

DECLARE @now   TIME(0) = CONVERT(TIME(0), SYSDATETIME());
DECLARE @start TIME(0) = CONVERT(TIME(0), DATEADD(MINUTE, -2,  SYSDATETIME()));
DECLARE @end   TIME(0) = CONVERT(TIME(0), DATEADD(MINUTE, 15, SYSDATETIME()));
-- Today's weekday bit (bit0=Sun .. bit6=Sat) per POWER(2, weekday-1).
DECLARE @today TINYINT = CONVERT(TINYINT, POWER(2, DATEPART(WEEKDAY, SYSDATETIME()) - 1));

PRINT '';
PRINT CONCAT('== 08_window_open: enabling narrow today-only window ', CONVERT(varchar(8), @start),
             ' .. ', CONVERT(varchar(8), @end), ' (mask=', @today, ') ==');

MERGE adba.maintenance_window AS tgt
USING (SELECT N'aDBA demo window' AS name) AS src
   ON tgt.name = src.name
WHEN MATCHED THEN
    UPDATE SET days_of_week = @today, start_time = @start, end_time = @end,
               enabled = 1, timezone = N'server-local (demo)',
               modified_utc = SYSUTCDATETIME(), modified_by = SUSER_SNAME()
WHEN NOT MATCHED THEN
    INSERT (name, days_of_week, start_time, end_time, timezone, enabled)
    VALUES (N'aDBA demo window', @today, @start, @end, N'server-local (demo)', 1);

PRINT '[08-open] aDBA demo window enabled. ufn_window_is_open() should now return 1.';
SELECT window_id, name, days_of_week, start_time, end_time, enabled
FROM   adba.maintenance_window
WHERE  enabled = 1
ORDER BY window_id;
GO
