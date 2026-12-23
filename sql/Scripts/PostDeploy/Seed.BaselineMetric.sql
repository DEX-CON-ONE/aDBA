/*
  Seed.BaselineMetric.sql — idempotent seed of the baseline metrics for the
  adaptive-threshold engine (ADR-012). Included by Script.PostDeployment.sql via :r.

  Every shipped metric is sampled by adba.usp_collect_metric_samples into adba.metric_sample,
  in the unit its check compares (adba.usp_metric_value holds the formula).

  static_floor / static_floor_crit: the threshold never goes below these. They keep a quiet
  server, whose baseline has almost no spread, from alerting on trivial activity. They are
  starting points to tune per instance, not measured limits.

  Safe to re-run. The MERGE never overwrites an operator's values, with one exception: a row
  that still reads the source aDBA first shipped. Those sources held other units than the check
  (bytes against percent, totals against changes) or had no scheduled collector, so the row,
  including its floors, is moved to the new definition. Pins and sensitivity are kept.
*/

MERGE [adba].[baseline_metric] AS tgt
USING (VALUES
    -- metric_key, old_value_column, is_per_database, window_days, seasonality,
    -- direction, method, sensitivity, floor, floor_crit, ceiling, static_until_mature,
    -- is_pinned, pinned_warn, pinned_crit, unit, description

    -- E1. 6000 ms per minute = a tenth of one worker's time spent waiting.
    (N'wait_rate_pagelatch_ms', N'wait_time_ms_delta', 0, 28, 1,
     N'high', N'stddev', N'med', 6000E0, 12000E0, NULL, 0, 0, NULL, NULL, N'ms per minute',
     N'E1: PAGELATCH wait time per minute; seasonal.'),
    -- E3. The ceiling keeps a server whose pages normally live for hours from alerting at 30+ minutes.
    (N'ple_seconds', N'cntr_value', 0, 14, 0,
     N'low', N'percentile', N'med', 300E0, NULL, 1800E0, 1, 0, NULL, NULL, N'seconds',
     N'E3: Page Life Expectancy; LOW is bad. Between 300 s and 1800 s whatever the baseline says.'),
    -- Report only: no shipped check compares it.
    (N'data_file_read_latency_ms', N'io_stall_read_ms_delta', 1, 14, 0,
     N'high', N'stddev', N'med', 20E0, 50E0, NULL, 0, 0, NULL, NULL, N'ms per read',
     N'Average read latency per database. Baseline only: no shipped check uses it yet.'),
    -- D1/D2 are pinned: how much free space is enough does not depend on how much there usually is.
    (N'db_free_space_pct', N'unallocated_space_bytes', 1, 14, 0,
     N'low', N'percentile', N'med', 10E0, 5E0, 100E0, 1, 1, 20E0, 10E0, N'percent',
     N'D1: least room left in any file of the database, counting space it can grow into; LOW is bad.'),
    (N'volume_free_space_pct', N'volume_free_space_bytes', 0, 14, 0,
     N'low', N'percentile', N'med', 7E0, 5E0, 100E0, 1, 1, 15E0, 7E0, N'percent',
     N'D2: least free space on any volume that holds a database file; LOW is bad.'),
    (N'tempdb_used_bytes', N'data_bytes', 0, 28, 1,
     N'high', N'stddev', N'med', 1073741824E0, 4294967296E0, NULL, 0, 0, NULL, NULL, N'bytes',
     N'D3: tempdb space in use; HIGH vs baseline = runaway query or version store. Seasonal.'),
    (N'proc_avg_duration_us', N'delta_elapsed_time', 0, 28, 1,
     N'high', N'stddev', N'med', 1000000E0, 5000000E0, NULL, 0, 0, NULL, NULL, N'microseconds',
     N'E2: worst average elapsed time among recently run queries; HIGH vs baseline = plan regression. Seasonal.'),
    -- F1. The key says seconds but the unit is ms; it is kept because operators may have pinned it.
    (N'lead_blocker_seconds', N'blocking_duration_ms', 0, 14, 0,
     N'high', N'percentile', N'med', 30000E0, 120000E0, NULL, 1, 0, NULL, NULL, N'ms',
     N'F1: longest blocked-task wait; HIGH is bad. Never below 30 s warn / 120 s crit (canon).'),
    (N'deadlock_rate', N'occurence', 0, 14, 0,
     N'high', N'stddev', N'med', 1E0, 5E0, NULL, 0, 0, NULL, NULL, N'count per sample',
     N'F2: deadlocks since the previous sample (5 minutes by default); HIGH vs baseline = aborted transactions.'),
    (N'job_run_duration_s', N'run_duration_s', 0, 28, 0,
     N'high', N'stddev', N'low', 3600E0, 14400E0, NULL, 0, 0, NULL, NULL, N'seconds',
     N'G2: longest currently-running Agent job; HIGH vs baseline = stuck job. Low sensitivity.'),
    (N'stats_mod_ratio', N'user_updates_delta', 1, 14, 0,
     N'high', N'percentile', N'med', 100000E0, 1000000E0, NULL, 0, 0, NULL, NULL, N'rows changed',
     N'J1: most rows changed since a statistic was last updated.'),
    (N'index_frag_pct', N'user_scans_delta', 1, 28, 0,
     N'high', N'percentile', N'low', 30E0, 60E0, NULL, 0, 0, NULL, NULL, N'percent',
     N'J2: worst index fragmentation (over 1000 pages), sampled daily.'),
    (N'missing_index_impact', N'avg_user_impact', 0, 28, 0,
     N'high', N'percentile', N'low', 80E0, 95E0, NULL, 0, 0, NULL, NULL, N'impact',
     N'J3: highest missing-index impact estimate; HIGH = tuning opportunity. Advisory.')
    ) AS src ([metric_key], [old_value_column], [is_per_database], [baseline_window_days], [use_seasonality],
              [direction], [threshold_method], [default_sensitivity], [static_floor], [static_floor_crit],
              [static_ceiling], [static_until_mature], [is_pinned], [pinned_warn], [pinned_crit], [unit], [description])
    ON tgt.[metric_key] = src.[metric_key]
WHEN MATCHED AND tgt.[source_object] LIKE N'dbo.sqlwatch[_]logger[_]%' AND tgt.[value_column] = src.[old_value_column] THEN
    UPDATE SET [source_object] = N'adba.metric_sample', [value_column] = N'sample_value', [filter_predicate] = NULL,
               [is_per_database] = src.[is_per_database], [baseline_window_days] = src.[baseline_window_days],
               [use_seasonality] = src.[use_seasonality], [threshold_method] = src.[threshold_method],
               [static_floor] = src.[static_floor], [static_floor_crit] = src.[static_floor_crit],
               [static_ceiling] = src.[static_ceiling], [static_until_mature] = src.[static_until_mature],
               [is_pinned]   = CASE WHEN tgt.[is_pinned] = 1 THEN 1 ELSE src.[is_pinned] END,
               [pinned_warn] = CASE WHEN tgt.[is_pinned] = 1 THEN tgt.[pinned_warn] ELSE src.[pinned_warn] END,
               [pinned_crit] = CASE WHEN tgt.[is_pinned] = 1 THEN tgt.[pinned_crit] ELSE src.[pinned_crit] END,
               [unit] = src.[unit], [description] = src.[description],
               [modified_utc] = SYSUTCDATETIME(), [modified_by] = SUSER_SNAME()
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([metric_key], [source_object], [value_column], [filter_predicate], [aggregation],
            [is_per_database], [baseline_window_days], [use_seasonality], [ewma_alpha],
            [direction], [threshold_method], [default_sensitivity], [static_floor], [static_floor_crit],
            [static_ceiling], [static_until_mature], [is_pinned], [pinned_warn], [pinned_crit], [enabled], [unit], [description])
    VALUES (src.[metric_key], N'adba.metric_sample', N'sample_value', NULL, N'avg',
            src.[is_per_database], src.[baseline_window_days], src.[use_seasonality], 0.3,
            src.[direction], src.[threshold_method], src.[default_sensitivity], src.[static_floor], src.[static_floor_crit],
            src.[static_ceiling], src.[static_until_mature], src.[is_pinned], src.[pinned_warn], src.[pinned_crit], 1, src.[unit], src.[description]);
GO
