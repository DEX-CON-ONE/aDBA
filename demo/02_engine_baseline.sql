-- demo/02_engine_baseline.sql
-- =============================================================================
-- aDBA demo step 02 - one-time engine baseline so aDBA_demo self-monitors and the
-- per-DB J1/J2/D1 checks fan out, then PIN J1/J2 thresholds (cold-start fix).
--
-- Run INSIDE aDBA_demo (the product DB). Idempotent + re-runnable. Guarded.
--
--   sqlcmd -S <inst> -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo\02_engine_baseline.sql
--
-- WHY THE PIN IS MANDATORY (confirmed from source):
--   adba.ufn_dynamic_threshold returns crit = NULL on a cold start (no
--   adba.metric_baseline row), and the J1/J2 check queries do
--   `CASE WHEN @crit IS NULL THEN 0.0` => NO breach. Setting is_pinned=1 makes
--   ufn_dynamic_threshold return pinned_warn/pinned_crit verbatim, so the checks
--   resolve a real crit and trip. Pins are BELOW the induced values:
--     J1 stats_mod_ratio : crit 500   (induced modification_counter ~50000)
--     J2 index_frag_pct  : crit 30 %% (induced fragmentation > 40 %%)
--   Demo-only; reverted by 11_teardown.sql.
--
-- LIVE-RUN FIXES (found on the first full run):
--   (D) the pin alone is NOT enough on a fresh DB: adba.vw_metric_threshold
--       INNER-JOINs adba.metric_baseline, so with no baseline row the view emits
--       NOTHING and the checks resolve @crit=NULL ('no breach'). Step 3b seeds the
--       minimal metric_baseline rows and VERIFIES the view surfaces both pinned
--       metrics (THROWs otherwise - fail loud, never a silently-inert demo).
--   (E) step 5 (after scoping) zeroes check_frequency_minutes on the target's per-DB
--       checks: the shipped J1=60min / J2=1440min frequencies made process_checks
--       skip them after the first evaluation, stalling every later demo tick.
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

:setvar TargetDb "aDBA_demo"
DECLARE @TargetDb sysname = N'$(TargetDb)';
:r demo\_guard.sql

PRINT '';
PRINT '== 02_engine_baseline: registering aDBA_demo + expanding per-DB checks ==';

-- 1) Register every is_current=1 user DB (incl. aDBA_demo) and materialise the
--    per-DB fan-out checks (J1/J2/D1) as positive-id dbo.sqlwatch_config_check rows.
EXEC dbo.usp_sqlwatch_internal_add_database;
EXEC dbo.usp_sqlwatch_internal_add_master_file;
EXEC dbo.usp_sqlwatch_internal_add_table;
EXEC dbo.usp_sqlwatch_internal_expand_checks;
PRINT '[02] add_database/add_master_file/add_table/expand_checks complete (J1/J2/D1 fan out for aDBA_demo).';

-- 2) Cold-start-safe baseline refresh (no-op-safe if logger history is sparse).
EXEC adba.usp_baseline_refresh;
PRINT '[02] baseline refreshed.';

-- 3) COLD-START THRESHOLD FIX - pin J1/J2 below the induced values so a real crit
--    exists and the checks trip deterministically. Idempotent UPDATE.
UPDATE adba.baseline_metric
   SET is_pinned = 1, pinned_warn = 200, pinned_crit = 500
 WHERE metric_key = N'stats_mod_ratio';
PRINT '[02] pinned J1 stats_mod_ratio  warn=200  crit=500  (induced mods ~50000).';

UPDATE adba.baseline_metric
   SET is_pinned = 1, pinned_warn = 15.0, pinned_crit = 30.0
 WHERE metric_key = N'index_frag_pct';
PRINT '[02] pinned J2 index_frag_pct   warn=15  crit=30   (induced frag > 40%).';

-- 3b) COLD-START VIEW FIX (live-run finding D) - the pin alone is NOT enough on a
--     fresh DB: adba.vw_metric_threshold INNER-JOINs adba.metric_baseline, so with
--     ZERO baseline rows (no history yet) the view emits NOTHING for the pinned
--     metrics, the J1/J2 check queries resolve @crit = NULL and CASE to 'no breach'.
--     Idempotently seed the minimal metric_baseline row per pinned metric: the PIN
--     makes the statistics irrelevant (ufn_dynamic_threshold returns pinned_warn/
--     pinned_crit verbatim); the row's EXISTENCE is what lets the view emit a
--     threshold_source='pinned' row the checks can read. mean/stddev are arbitrary.
DECLARE @inst_seed VARCHAR (32) = dbo.ufn_sqlwatch_get_servername();
INSERT INTO adba.metric_baseline
    (metric_key, sql_instance, database_name, seasonal_bucket, mean, stddev, sample_count, computed_utc)
SELECT v.metric_key, @inst_seed, N'', -1, 100.0, 10.0, 100, SYSUTCDATETIME()
FROM (VALUES (N'stats_mod_ratio'), (N'index_frag_pct')) AS v(metric_key)
WHERE NOT EXISTS (SELECT 1 FROM adba.metric_baseline mb
                  WHERE mb.metric_key = v.metric_key
                    AND mb.sql_instance = @inst_seed
                    AND mb.database_name = N''
                    AND mb.seasonal_bucket = -1);
PRINT CONCAT('[02] seeded ', @@ROWCOUNT, ' cold-start adba.metric_baseline row(s) for the pinned metrics.');

-- VERIFY (fail loud): the view must now surface BOTH pinned metrics through the EXACT
-- filter the J1/J2 check queries use (sql_instance = SERVERPROPERTY('ServerName')).
-- If this THROWs, the checks would silently never breach - stop the demo here.
DECLARE @vis INT;
SELECT @vis = COUNT(DISTINCT vt.metric_key)
FROM adba.vw_metric_threshold vt
WHERE vt.metric_key IN (N'stats_mod_ratio', N'index_frag_pct')
  AND vt.sql_instance = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'))
  AND vt.threshold_source = N'pinned';
PRINT CONCAT('[02] vw_metric_threshold now surfaces ', @vis,
             ' of 2 pinned demo metrics (threshold_source=pinned).');
IF @vis <> 2
BEGIN
    RAISERROR(N'[02] COLD-START FIX FAILED: vw_metric_threshold surfaces %d of 2 pinned metrics - the J1/J2 checks would resolve @crit=NULL and never breach.',
              16, 1, @vis) WITH NOWAIT;
    ;THROW 51003, N'02_engine_baseline: pinned thresholds are not visible through adba.vw_metric_threshold.', 1;
END;

-- 4) Deterministic re-dispatch: a fresh windowed tick must re-dispatch J1 even
--    after an earlier 'deferred' audit row. Setting the reopen window to 0 minutes
--    means a prior dispatch never suppresses a new one (single-pass + re-run safe).
UPDATE adba.config
   SET config_value = N'0'
 WHERE config_key = N'remediation_reopen_after_minutes';
IF @@ROWCOUNT = 0
    INSERT adba.config(config_key, config_value)
    VALUES (N'remediation_reopen_after_minutes', N'0');
PRINT '[02] set remediation_reopen_after_minutes = 0 (deterministic re-dispatch).';

PRINT '== 02_engine_baseline: done. aDBA_demo is registered, checks expanded, thresholds pinned. ==';
GO

-- SAFETY LAYER 1: immediately HARD-SCOPE the engine to @TargetDb so the per-DB
-- fan-out just expanded above is pruned to aDBA_demo ONLY and instance-scoped
-- action checks are disabled, BEFORE any detect/remediate tick can run. Runs in its
-- own batch (re-declares @TargetDb / re-includes the guard after the GO above).
:r demo\_scope_engine.sql
GO

-- 5) DEMO PACING FIX (live-run finding E) - kill the check-frequency throttle for the
--    target's per-DB checks. J1 ships freq=60min and J2 freq=1440min, so after the
--    FIRST evaluation dbo.usp_sqlwatch_internal_process_checks skips them for the rest
--    of the demo ("not due yet") and no later tick can re-detect. freq=0 = always due.
--    Runs AFTER the scope step so it touches only the surviving @TargetDb rows.
--    11_teardown.sql deliberately does NOT restore the shipped frequencies: the demo DB
--    is disposable (dropped or rebuilt by 01_deploy -Recreate), never left monitoring.
DECLARE @TargetDb sysname = N'$(TargetDb)';
:r demo\_guard.sql

DECLARE @freq0 INT;
UPDATE dbo.sqlwatch_config_check
   SET check_frequency_minutes = 0
 WHERE check_template_id IS NOT NULL
   AND base_object_name = @TargetDb;
SET @freq0 = @@ROWCOUNT;
PRINT CONCAT(N'[02] set check_frequency_minutes=0 on ', @freq0,
             N' per-DB check(s) for ', @TargetDb, N' (every tick re-evaluates; no due-time throttle).');
GO
