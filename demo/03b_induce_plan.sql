-- demo/03b_induce_plan.sql   (OPTIONAL second clean SAFE_AUTO auto-fix)
-- =============================================================================
-- aDBA demo step 03b - induce an E2 plan-regression breach inside aDBA_demo.
--
--   E2 (check_meta -112) 'Plan regression' -> metric proc_avg_duration_us ->
--   action clear_single_plan -> tier SAFE_AUTO, requires_window=0, no guards.
--   E2 is INSTANCE-scoped (reads dm_exec_query_stats across the instance), so the
--   worst plan is whatever this demo workload primes.
--
-- This is the recommended OPTIONAL second clean auto-fix (J1 already provides the
-- mandatory window-gated auto-fix; J2 is the human/approval path). Slot it before 05.
--
-- Mechanism: create a procedure with a deliberately expensive plan and run it so its
-- cached plan dominates avg_elapsed; pin proc_avg_duration_us LOW so it breaches.
-- The worker runs DBCC FREEPROCCACHE(@plan_handle) for the SINGLE worst handle only.
--
-- Idempotent, guarded. Run INSIDE aDBA_demo:
--   sqlcmd -S <inst> -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo\03b_induce_plan.sql
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

:setvar TargetDb "aDBA_demo"
DECLARE @TargetDb sysname = N'$(TargetDb)';
:r demo\_guard.sql

PRINT '';
PRINT '== 03b_induce_plan: priming a high-avg-elapsed cached plan (E2) ==';

-- Pin E2 metric LOW so any non-trivial avg duration breaches. Demo-only; teardown un-pins.
UPDATE adba.baseline_metric
   SET is_pinned = 1, pinned_warn = 1000, pinned_crit = 5000   -- microseconds
 WHERE metric_key = N'proc_avg_duration_us';
PRINT '[03b] pinned E2 proc_avg_duration_us warn=1000us crit=5000us.';

-- Deliberately expensive demo proc (cartesian aggregate). Recreate idempotently.
IF OBJECT_ID(N'dbo.usp_aDBA_demo_slow', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_aDBA_demo_slow;
GO
CREATE PROCEDURE dbo.usp_aDBA_demo_slow
AS
BEGIN
    SET NOCOUNT ON;
    -- Forces a sizeable plan + runtime so its cached plan tops dm_exec_query_stats.
    SELECT COUNT_BIG(*) AS n
    FROM sys.all_columns a
    CROSS JOIN sys.all_columns b
    OPTION (MAXDOP 1);
END;
GO

-- Run it a few times so the cached plan accumulates elapsed time.
EXEC dbo.usp_aDBA_demo_slow;
EXEC dbo.usp_aDBA_demo_slow;
EXEC dbo.usp_aDBA_demo_slow;

PRINT '[03b] primed dbo.usp_aDBA_demo_slow cached plan (high avg elapsed). E2 will breach.';
PRINT '== 03b_induce_plan: done. ==';
GO
