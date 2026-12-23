-- demo/08_window_close.sql
-- =============================================================================
-- aDBA demo step 08 (CLOSE) - disable ALL maintenance windows.
--
-- Disables BOTH the seeded instance-wide 'Default nightly' (127, 01:00-05:00) AND
-- the demo window, so adba.ufn_window_is_open() returns 0 at ALL times and the
-- window-gated J1 update_statistics always DEFERS (never auto-runs).
--
-- Run: FIRST (right after deploy), after EVERY 08_window_open, and at teardown.
-- Idempotent. Guarded.
--
--   sqlcmd -S <inst> -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo\08_window_close.sql
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

:setvar TargetDb "aDBA_demo"
DECLARE @TargetDb sysname = N'$(TargetDb)';
:r demo\_guard.sql

PRINT '';
PRINT '== 08_window_close: disabling ALL maintenance windows (instance returns to closed) ==';

UPDATE adba.maintenance_window
   SET enabled = 0, modified_utc = SYSUTCDATETIME(), modified_by = SUSER_SNAME()
 WHERE enabled = 1;

PRINT CONCAT('[08-close] disabled ', @@ROWCOUNT, ' window(s). ufn_window_is_open() now returns 0.');
SELECT window_id, name, days_of_week, start_time, end_time, enabled
FROM   adba.maintenance_window
ORDER BY window_id;
GO
