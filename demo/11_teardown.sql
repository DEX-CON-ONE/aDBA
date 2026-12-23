-- demo/11_teardown.sql
-- =============================================================================
-- aDBA demo step 11 - idempotent cleanup of the demo state.
--
--   * disable ALL maintenance windows;
--   * un-pin the demo metrics (J1 stats_mod_ratio, J2 index_frag_pct,
--     E2 proc_avg_duration_us) so they return to baseline-driven thresholds;
--   * restore remediation_reopen_after_minutes to 60 (the seeded default);
--   * DROP the induced demo tables + the slow demo proc;
--   * OPTIONALLY DROP DATABASE aDBA_demo when @DropDatabase=1 (run from master).
--
-- Guarded - refuses 'aDBA'. Idempotent. Run INSIDE aDBA_demo for object cleanup:
--   sqlcmd -S <inst> -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo\11_teardown.sql
-- To also drop the database, run the @DropDatabase branch from master (see RUNBOOK).
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

:setvar TargetDb "aDBA_demo"
DECLARE @TargetDb sysname = N'$(TargetDb)';
DECLARE @DropDatabase BIT = 0;   -- set to 1 only when connected to master (see RUNBOOK)
:r demo\_guard.sql

PRINT '';
PRINT '== 11_teardown: disabling windows, un-pinning metrics, dropping demo objects ==';

-- 1) windows off (instance returns to all-closed).
UPDATE adba.maintenance_window SET enabled = 0 WHERE enabled = 1;
PRINT CONCAT('[11] disabled ', @@ROWCOUNT, ' window(s).');

-- 2) un-pin demo metrics.
UPDATE adba.baseline_metric
   SET is_pinned = 0, pinned_warn = NULL, pinned_crit = NULL
 WHERE metric_key IN (N'stats_mod_ratio', N'index_frag_pct', N'proc_avg_duration_us');
PRINT CONCAT('[11] un-pinned ', @@ROWCOUNT, ' demo metric(s).');

-- 3) restore reopen default.
UPDATE adba.config SET config_value = N'60'
 WHERE config_key = N'remediation_reopen_after_minutes';
PRINT '[11] restored remediation_reopen_after_minutes = 60.';

-- NOTE: 02 also set check_frequency_minutes=0 on the target's per-DB checks (demo
-- pacing fix). Deliberately NOT restored here: the demo DB is disposable (dropped or
-- rebuilt by 01_deploy -Recreate) and is never left in service as a monitored DB.

-- 4) drop induced objects (in aDBA_demo).
IF UPPER(DB_NAME()) <> N'ADBA'   -- belt-and-braces; never drop app objects in aDBA
BEGIN
    IF OBJECT_ID(N'dbo.aDBA_demo_stats', N'U') IS NOT NULL DROP TABLE dbo.aDBA_demo_stats;
    IF OBJECT_ID(N'dbo.aDBA_demo_frag',  N'U') IS NOT NULL DROP TABLE dbo.aDBA_demo_frag;
    IF OBJECT_ID(N'dbo.usp_aDBA_demo_slow', N'P') IS NOT NULL DROP PROCEDURE dbo.usp_aDBA_demo_slow;
    PRINT '[11] dropped demo tables + slow proc (if present).';
END

-- 5) optional: drop the whole demo DB (must be connected to master; guarded).
IF @DropDatabase = 1
BEGIN
    IF UPPER(@TargetDb) = N'ADBA'
        THROW 51001, N'demo guard: refusing to DROP DATABASE aDBA.', 1;
    IF DB_ID(@TargetDb) IS NOT NULL
    BEGIN
        DECLARE @sql nvarchar(max) =
            N'ALTER DATABASE ' + QUOTENAME(@TargetDb) + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE;' +
            N'DROP DATABASE ' + QUOTENAME(@TargetDb) + N';';
        EXEC sys.sp_executesql @sql;
        PRINT CONCAT('[11] DROP DATABASE ', @TargetDb, ' complete.');
    END
END

PRINT '== 11_teardown: done. ==';
GO
