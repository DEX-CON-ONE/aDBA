-- =============================================================================
-- adba.vw_metric_threshold — current effective thresholds (ADR-012 §c, ADR-006)
-- =============================================================================
-- One row per (metric_key, sql_instance, database_name, seasonal_bucket) that has a
-- computed baseline, exposing the CURRENT effective warn/crit thresholds resolved
-- through adba.ufn_dynamic_threshold (baseline -> band/percentile -> floor/ceiling
-- guard -> pin). This is the read surface the check framework and the ADR-006
-- proactive perf loop consume so they compare each signal to a per-instance dynamic
-- threshold instead of a hardcoded constant.
--
-- Pinned metrics (no baseline rows yet) are surfaced via a synthetic single row so a
-- freshly-pinned check still appears with its pinned thresholds before any baseline
-- has been computed.
-- =============================================================================
CREATE VIEW [adba].[vw_metric_threshold]
AS
    -- Metrics that have at least one computed baseline bucket.
    SELECT
        m.metric_key,
        mb.sql_instance,
        mb.database_name,
        mb.seasonal_bucket,
        m.direction,
        m.unit,
        dt.sensitivity,
        dt.threshold_method,
        dt.warn_threshold,
        dt.crit_threshold,
        dt.baseline_center,
        dt.baseline_stddev,
        dt.threshold_source,
        mb.sample_count,
        mb.computed_utc,
        m.enabled
    FROM adba.baseline_metric AS m
    JOIN adba.metric_baseline AS mb
         ON mb.metric_key = m.metric_key
    CROSS APPLY adba.ufn_dynamic_threshold(
                    m.metric_key, mb.sql_instance, mb.database_name, mb.seasonal_bucket,
                    NULL, NULL) AS dt;
GO
