-- =============================================================================
-- adba.metric_sample — history of each adaptive metric, in the unit its check compares.
-- =============================================================================
-- Written by adba.usp_collect_metric_samples and read by adba.usp_baseline_refresh. The
-- check and the baseline share one formula (adba.usp_metric_value), so a threshold learned
-- here can be compared with the live value.
--
-- raw_value holds the cumulative counter for metrics that are sampled as a change since the
-- previous sample. Expired by adba.usp_housekeeping (metric_sample_retention_days).
-- =============================================================================
CREATE TABLE [adba].[metric_sample]
(
    [metric_key]    NVARCHAR (128) NOT NULL,
    [sql_instance]  VARCHAR  (32)  NOT NULL,
    [database_name] NVARCHAR (128) NOT NULL CONSTRAINT [DF_adba_metric_sample_db] DEFAULT (N''),   -- N'' = instance-level
    [snapshot_time] DATETIME2 (0)  NOT NULL,                                                       -- UTC
    [sample_value]  FLOAT (53)     NULL,
    [raw_value]     FLOAT (53)     NULL,
    CONSTRAINT [PK_adba_metric_sample]
        PRIMARY KEY CLUSTERED ([metric_key] ASC, [sql_instance] ASC, [database_name] ASC, [snapshot_time] ASC)
);
GO
