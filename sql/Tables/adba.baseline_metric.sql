-- adba.baseline_metric — CONFIG for the adaptive-baseline subsystem (ADR-012).
--
-- One row per metric aDBA baselines. A "metric" names a numeric signal collected by the
-- vendored SQLWATCH loggers (dbo.sqlwatch_logger_* / trend tables) and tells the refresh
-- proc HOW to extract it (source object + value column + aggregation + window), and tells
-- the dynamic-threshold function HOW to turn the computed baseline into warn/crit cuts
-- (method + sensitivity), guarded by a static floor/ceiling so a sparse/young baseline can
-- never produce an absurd threshold (ADR-012 §b "static floor/ceiling guard").
--
-- This is the adaptive CORE only: a small, representative seed of metrics is shipped to
-- prove the engine end-to-end (a wait-rate, PLE, a file-IO latency). The full check catalog
-- (R4 Domains A–J) is a separate increment and does NOT live here.
--
-- DESIGN NOTES
--   * source_object / value_column / filter_predicate are read by adba.usp_baseline_refresh
--     as a generic "pull a numeric series per instance (and optional database) over a rolling
--     window" descriptor, so new metrics are added by INSERTing config rows, not by editing
--     the proc. They are validated/whitelisted by the refresh proc (it only ever reads from
--     dbo.sqlwatch_* objects — see the proc header) so config-as-data cannot widen the read
--     surface beyond the vendored logger layer.
--   * direction tells the threshold function which tail is "bad": 'high' = larger is worse
--     (latency, wait rate), 'low' = smaller is worse (e.g. PLE / page life expectancy).
--   * threshold_method selects the formula (std-dev band vs percentile) — see
--     adba.ufn_dynamic_threshold for the exact maths.
--   * floor/ceiling are the static safety clamp; warn/crit are always pinned inside them.
--   * Operator override: an operator may set is_pinned=1 with pinned_warn/pinned_crit to
--     ignore the baseline entirely (ADR-012 "operator pin/override"); the threshold function
--     honours the pin. Per-DB/instance precedence config is a later increment (ADR-012
--     follow-up) and intentionally not modelled here.
--
-- CHECK constraints are written as explicit ORs (SQL Server's normalized stored form) so a
-- re-publish is a TRUE no-op delta and DacFx does not re-script them (the DacFx churn lesson;
-- mirrors adba.config).
CREATE TABLE [adba].[baseline_metric]
(
    [metric_key]            NVARCHAR (128)  NOT NULL,
    -- WHAT to read (a dbo.sqlwatch_* logger/trend object) and HOW to reduce it.
    [source_object]         NVARCHAR (256)  NOT NULL,   -- e.g. N'dbo.sqlwatch_logger_perf_os_wait_stats'
    [value_column]          NVARCHAR (128)  NOT NULL,   -- numeric column to baseline, e.g. N'wait_time_ms_delta'
    [filter_predicate]      NVARCHAR (1000) NULL,       -- optional extra WHERE (e.g. a specific wait_type_id / counter)
    [aggregation]           NVARCHAR (10)   NOT NULL CONSTRAINT [DF_adba_baseline_metric_aggregation]  DEFAULT (N'avg'),
    [is_per_database]       BIT             NOT NULL CONSTRAINT [DF_adba_baseline_metric_is_per_db]      DEFAULT ((0)),
    -- Rolling-window + seasonality config (ADR-012 §a).
    [baseline_window_days]  INT             NOT NULL CONSTRAINT [DF_adba_baseline_metric_window_days]    DEFAULT ((14)),
    [use_seasonality]       BIT             NOT NULL CONSTRAINT [DF_adba_baseline_metric_use_seasonality] DEFAULT ((0)),
    [ewma_alpha]            DECIMAL (5, 4)  NOT NULL CONSTRAINT [DF_adba_baseline_metric_ewma_alpha]     DEFAULT ((0.3)),
    -- HOW to turn the baseline into thresholds (ADR-012 §b).
    [direction]             NVARCHAR (4)    NOT NULL CONSTRAINT [DF_adba_baseline_metric_direction]      DEFAULT (N'high'),
    [threshold_method]      NVARCHAR (12)   NOT NULL CONSTRAINT [DF_adba_baseline_metric_method]         DEFAULT (N'stddev'),
    [default_sensitivity]   NVARCHAR (4)    NOT NULL CONSTRAINT [DF_adba_baseline_metric_sensitivity]    DEFAULT (N'med'),
    -- Static floor/ceiling guard + operator pin/override.
    [static_floor]          FLOAT (53)      NULL,
    [static_ceiling]        FLOAT (53)      NULL,
    -- Crit floor when it differs from the warn floor (static_floor); NULL = same floor.
    [static_floor_crit]     FLOAT (53)      NULL,
    -- 1 = check against the static floors until the baseline is mature; 0 = stay quiet.
    [static_until_mature]   BIT             NOT NULL CONSTRAINT [DF_adba_baseline_metric_static_until_mature] DEFAULT ((0)),
    [is_pinned]             BIT             NOT NULL CONSTRAINT [DF_adba_baseline_metric_is_pinned]       DEFAULT ((0)),
    [pinned_warn]           FLOAT (53)      NULL,
    [pinned_crit]           FLOAT (53)      NULL,
    [enabled]               BIT             NOT NULL CONSTRAINT [DF_adba_baseline_metric_enabled]         DEFAULT ((1)),
    [unit]                  NVARCHAR (32)   NULL,
    [description]           NVARCHAR (1000) NULL,
    [modified_utc]          DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_baseline_metric_modified_utc]   DEFAULT (SYSUTCDATETIME()),
    [modified_by]           SYSNAME         NOT NULL CONSTRAINT [DF_adba_baseline_metric_modified_by]     DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_baseline_metric] PRIMARY KEY CLUSTERED ([metric_key] ASC),
    -- Explicit-OR CHECK constraints (normalized form -> re-publish no-op, AC7 / DacFx churn lesson).
    CONSTRAINT [CK_adba_baseline_metric_aggregation]
        CHECK ([aggregation]=N'avg' OR [aggregation]=N'sum' OR [aggregation]=N'max' OR [aggregation]=N'min'),
    CONSTRAINT [CK_adba_baseline_metric_direction]
        CHECK ([direction]=N'high' OR [direction]=N'low'),
    CONSTRAINT [CK_adba_baseline_metric_method]
        CHECK ([threshold_method]=N'stddev' OR [threshold_method]=N'percentile'),
    CONSTRAINT [CK_adba_baseline_metric_sensitivity]
        CHECK ([default_sensitivity]=N'low' OR [default_sensitivity]=N'med' OR [default_sensitivity]=N'high'),
    CONSTRAINT [CK_adba_baseline_metric_window_days]
        CHECK ([baseline_window_days]>=(1) AND [baseline_window_days]<=(365)),
    CONSTRAINT [CK_adba_baseline_metric_ewma_alpha]
        CHECK ([ewma_alpha]>(0) AND [ewma_alpha]<=(1)),
    -- floor must not exceed ceiling when both are set.
    CONSTRAINT [CK_adba_baseline_metric_floor_ceiling]
        CHECK ([static_floor] IS NULL OR [static_ceiling] IS NULL OR [static_floor]<=[static_ceiling])
);
GO
