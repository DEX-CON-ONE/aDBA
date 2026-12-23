-- adba.metric_baseline — COMPUTED rolling baselines (ADR-012 §a).
--
-- One row per (metric_key, sql_instance, database_name, seasonal_bucket). The refresh proc
-- adba.usp_baseline_refresh MERGE-upserts these from the SQLWATCH collected history over the
-- metric's rolling window. Checks / the proactive loop (ADR-006) and adba.ufn_dynamic_threshold
-- read these stats — they NEVER recompute from raw history at evaluation time.
--
-- Closed-form statistics only (mean/stddev/percentiles/EWMA) — no model training, D3-safe.
--
--   * database_name  : NULL for instance-level metrics; the DB name for per-database metrics.
--                      A non-NULL sentinel (N'') is stored for the instance-level grain so the
--                      column can sit in the PK (SQL Server PK columns are NOT NULL).
--   * seasonal_bucket: NULL-equivalent sentinel (-1) when the metric does not use seasonality;
--                      otherwise the day-of-week/hour bucket id = dow*24 + hour (0..167), so
--                      "Sunday 02:00" and "Monday 10:00" baseline independently (ADR-012 §a).
--   * ewma           : exponentially-weighted moving average over the ordered window samples
--                      (recent weighted over stale), so the baseline tracks gradual drift.
--   * sample_count   : how many raw samples fed this bucket — checks use it for the cold-start
--                      guard (too few samples -> fail safe to the static floor/ceiling).
CREATE TABLE [adba].[metric_baseline]
(
    [metric_key]      NVARCHAR (128) NOT NULL,
    [sql_instance]    VARCHAR  (32)  NOT NULL,
    [database_name]   NVARCHAR (128) NOT NULL CONSTRAINT [DF_adba_metric_baseline_db]     DEFAULT (N''),   -- N'' = instance-level grain
    [seasonal_bucket] SMALLINT       NOT NULL CONSTRAINT [DF_adba_metric_baseline_bucket] DEFAULT ((-1)),  -- -1 = non-seasonal; else 0..167
    [mean]            FLOAT (53)      NULL,
    [stddev]          FLOAT (53)      NULL,
    [p01]             FLOAT (53)      NULL,
    [p05]             FLOAT (53)      NULL,
    [p50]             FLOAT (53)      NULL,
    [p95]             FLOAT (53)      NULL,
    [p99]             FLOAT (53)      NULL,
    [ewma]            FLOAT (53)      NULL,
    [min_value]       FLOAT (53)      NULL,
    [max_value]       FLOAT (53)      NULL,
    [sample_count]    INT             NOT NULL CONSTRAINT [DF_adba_metric_baseline_sample_count] DEFAULT ((0)),
    [first_sample_utc] DATETIME2 (3)  NULL,   -- oldest sample in the window; tells a mature baseline from a young one
    [window_start_utc] DATETIME2 (3)  NULL,
    [window_end_utc]   DATETIME2 (3)  NULL,
    [computed_utc]    DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_metric_baseline_computed_utc] DEFAULT (SYSUTCDATETIME()),
    CONSTRAINT [PK_adba_metric_baseline]
        PRIMARY KEY CLUSTERED ([metric_key] ASC, [sql_instance] ASC, [database_name] ASC, [seasonal_bucket] ASC),
    CONSTRAINT [FK_adba_metric_baseline_metric]
        FOREIGN KEY ([metric_key]) REFERENCES [adba].[baseline_metric] ([metric_key]) ON DELETE CASCADE,
    CONSTRAINT [CK_adba_metric_baseline_sample_count] CHECK ([sample_count]>=(0)),
    CONSTRAINT [CK_adba_metric_baseline_bucket]      CHECK ([seasonal_bucket]>=(-1) AND [seasonal_bucket]<=(167))
);
GO

-- Lookup path used by ufn_dynamic_threshold / vw_metric_threshold: resolve a metric for an
-- instance fast, including the seasonal fan-out.
CREATE NONCLUSTERED INDEX [IX_adba_metric_baseline_instance]
    ON [adba].[metric_baseline] ([sql_instance] ASC, [metric_key] ASC)
    INCLUDE ([database_name], [seasonal_bucket], [mean], [stddev], [p95], [p99], [ewma], [sample_count]);
GO
