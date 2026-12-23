-- =============================================================================
-- adba.ufn_dynamic_threshold — deterministic dynamic threshold (ADR-012 §b)
-- =============================================================================
-- Inline table-valued function. Given a metric + instance (+ optional database,
-- current value, and sensitivity override) it returns ONE row with the effective
-- warn/crit thresholds derived from that metric's own rolling baseline for that
-- instance, clamped to the static floor/ceiling and honouring an operator pin.
--
-- This is pure, closed-form arithmetic over the precomputed baseline stats
-- (adba.metric_baseline) — NO AI, NO model (D3-safe). It is an inline TVF so it
-- composes into views (adba.vw_metric_threshold) and check queries with no
-- per-row scalar-UDF penalty.
--
-- ---------------------------------------------------------------------------
-- FORMULA
-- ---------------------------------------------------------------------------
-- sensitivity (default_sensitivity unless @sensitivity overrides) maps to a
-- "tightness" factor k:
--     low  -> wider band (k_warn = 3.0, k_crit = 4.0 ; pct_warn = p95, pct_crit = p99)
--     med  -> default    (k_warn = 2.0, k_crit = 3.0 ; pct_warn = p95, pct_crit = p99)
--     high -> tighter     (k_warn = 1.5, k_crit = 2.0 ; pct_warn = p50, pct_crit = p95)
-- (higher sensitivity = fire sooner = smaller deviation tolerated.)
--
-- threshold_method = 'stddev'      (band around the EWMA-tracked mean):
--     for direction 'high' (larger is worse):
--         raw_warn = center + k_warn * stddev
--         raw_crit = center + k_crit * stddev
--     for direction 'low' (smaller is worse, e.g. PLE):
--         raw_warn = center - k_warn * stddev
--         raw_crit = center - k_crit * stddev
--     where center = COALESCE(ewma, mean)  -- EWMA preferred so the threshold
--                                             tracks recent behaviour / drift.
--
-- threshold_method = 'percentile'  (cut at a percentile of the observed dist):
--     direction 'high': raw_warn = pct_warn, raw_crit = pct_crit
--     direction 'low' : the mirror image, because the bad tail is the LOW end:
--                       low/med -> warn = p05, crit = p01 ; high -> warn = p50, crit = p05.
--
-- GUARD (always applied last): every raw threshold is clamped into the configured
-- [static_floor, static_ceiling]; crit uses static_floor_crit when set. A NULL floor/ceiling means "unbounded on that side".
-- This is the safety net so a sparse or pathological baseline can never emit an
-- absurd threshold (ADR-012: free-space must never relax below a hard floor, etc.).
--
-- PIN / OVERRIDE: if the metric is pinned (is_pinned = 1) the baseline is ignored
-- entirely and pinned_warn / pinned_crit are returned verbatim (still reported as
-- source 'pinned'). ADR-012 "operator pin/override".
--
-- COLD START: if there is no matching baseline row (or sample_count = 0) the
-- function returns the static floor/ceiling as warn/crit (source 'floor_ceiling')
-- so a young instance fails safe to the static guard until a baseline matures.
--
-- ---------------------------------------------------------------------------
-- PARAMS
--   @metric_key   metric to resolve
--   @sql_instance instance whose baseline to use
--   @database_name optional DB (NULL -> instance-level grain, stored as N'')
--   @seasonal_bucket optional seasonal bucket id (NULL -> non-seasonal row, -1)
--   @current_value optional observed value; echoed back + a breached flag computed
--   @sensitivity   optional 'low'|'med'|'high' override of default_sensitivity
-- RETURNS a single row (warn_threshold, crit_threshold, source, ...).
-- =============================================================================
CREATE FUNCTION [adba].[ufn_dynamic_threshold]
(
    @metric_key      NVARCHAR (128),
    @sql_instance    VARCHAR  (32),
    @database_name   NVARCHAR (128) = NULL,
    @seasonal_bucket SMALLINT       = NULL,
    @current_value   FLOAT (53)     = NULL,
    @sensitivity     NVARCHAR (4)   = NULL
)
RETURNS TABLE
AS
RETURN
(
    WITH cfg AS
    (
        SELECT
            m.metric_key,
            m.direction,
            m.threshold_method,
            m.static_floor,
            m.static_ceiling,
            floor_crit = COALESCE(m.static_floor_crit, m.static_floor),
            m.is_pinned,
            m.pinned_warn,
            m.pinned_crit,
            -- effective sensitivity: explicit override wins over the configured default.
            sensitivity = COALESCE(@sensitivity, m.default_sensitivity)
        FROM adba.baseline_metric AS m
        WHERE m.metric_key = @metric_key
    ),
    -- sensitivity -> factors (see header).
    k AS
    (
        SELECT
            cfg.*,
            k_warn  = CASE cfg.sensitivity WHEN N'low' THEN 3.0 WHEN N'high' THEN 1.5 ELSE 2.0 END,
            k_crit  = CASE cfg.sensitivity WHEN N'low' THEN 4.0 WHEN N'high' THEN 2.0 ELSE 3.0 END,
            use_p50_warn = CASE cfg.sensitivity WHEN N'high' THEN 1 ELSE 0 END
        FROM cfg
    ),
    b AS
    (
        SELECT
            mb.mean, mb.stddev, mb.p01, mb.p05, mb.p50, mb.p95, mb.p99, mb.ewma, mb.sample_count
        FROM adba.metric_baseline AS mb
        WHERE mb.metric_key   = @metric_key
          AND mb.sql_instance = @sql_instance
          AND mb.database_name   = COALESCE(@database_name, N'')
          AND mb.seasonal_bucket = COALESCE(@seasonal_bucket, -1)
    ),
    raw AS
    (
        SELECT
            k.*,
            b.sample_count,
            center = COALESCE(b.ewma, b.mean),
            -- pick the percentile pair per sensitivity.
            pct_warn = CASE WHEN k.use_p50_warn = 1 THEN b.p50
                            WHEN k.direction = N'low' THEN b.p05 ELSE b.p95 END,
            pct_crit = CASE WHEN k.direction = N'low' THEN CASE WHEN k.use_p50_warn = 1 THEN b.p05 ELSE b.p01 END
                            WHEN k.use_p50_warn = 1 THEN b.p95 ELSE b.p99 END,
            b.stddev,
            b.mean
        FROM k
        LEFT JOIN b ON 1 = 1
    ),
    computed AS
    (
        SELECT
            raw.*,
            -- raw (pre-guard) thresholds by method + direction.
            raw_warn =
                CASE
                    WHEN raw.is_pinned = 1 THEN raw.pinned_warn
                    WHEN raw.sample_count IS NULL OR raw.sample_count = 0 THEN NULL   -- cold start
                    WHEN raw.threshold_method = N'percentile'
                        THEN raw.pct_warn
                    ELSE -- stddev band
                        CASE WHEN raw.direction = N'low'
                             THEN raw.center - raw.k_warn * raw.stddev
                             ELSE raw.center + raw.k_warn * raw.stddev END
                END,
            raw_crit =
                CASE
                    WHEN raw.is_pinned = 1 THEN raw.pinned_crit
                    WHEN raw.sample_count IS NULL OR raw.sample_count = 0 THEN NULL
                    WHEN raw.threshold_method = N'percentile'
                        THEN raw.pct_crit
                    ELSE
                        CASE WHEN raw.direction = N'low'
                             THEN raw.center - raw.k_crit * raw.stddev
                             ELSE raw.center + raw.k_crit * raw.stddev END
                END
        FROM raw
    )
    SELECT
        @metric_key   AS metric_key,
        @sql_instance AS sql_instance,
        COALESCE(@database_name, N'')  AS database_name,
        COALESCE(@seasonal_bucket, -1) AS seasonal_bucket,
        c.direction,
        c.sensitivity,
        c.threshold_method,
        -- effective warn/crit: clamp the raw value into [floor, ceiling]; on cold start /
        -- no-baseline fall back to the static guard itself.
        warn_threshold = adba.ufn_clamp_threshold(
                            COALESCE(c.raw_warn,
                                     CASE WHEN c.direction = N'low' THEN c.static_floor ELSE c.static_ceiling END),
                            c.static_floor, c.static_ceiling),
        crit_threshold = adba.ufn_clamp_threshold(
                            COALESCE(c.raw_crit,
                                     CASE WHEN c.direction = N'low' THEN c.floor_crit ELSE c.static_ceiling END),
                            c.floor_crit, c.static_ceiling),
        baseline_center = c.center,
        baseline_stddev = c.stddev,
        sample_count    = COALESCE(c.sample_count, 0),
        @current_value  AS current_value,
        -- provenance: how was the threshold derived?
        threshold_source =
            CASE
                WHEN c.is_pinned = 1 THEN N'pinned'
                WHEN c.sample_count IS NULL OR c.sample_count = 0 THEN N'floor_ceiling'
                ELSE c.threshold_method
            END,
        -- convenience breach flag against the crit threshold (NULL when no value supplied).
        is_breaching =
            CASE
                WHEN @current_value IS NULL THEN NULL
                ELSE CASE
                        WHEN c.direction = N'low'
                             AND @current_value <= adba.ufn_clamp_threshold(
                                     COALESCE(c.raw_crit, c.floor_crit), c.floor_crit, c.static_ceiling) THEN 1
                        WHEN c.direction = N'high'
                             AND @current_value >= adba.ufn_clamp_threshold(
                                     COALESCE(c.raw_crit, c.static_ceiling), c.floor_crit, c.static_ceiling) THEN 1
                        ELSE 0
                     END
            END
    FROM computed AS c
);
GO
