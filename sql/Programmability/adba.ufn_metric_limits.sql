-- =============================================================================
-- adba.ufn_metric_limits — the thresholds a check should use right now.
-- =============================================================================
-- One row, or none when the check has nothing trustworthy to compare with:
--   * pinned metric                     -> the operator's pin
--   * mature baseline for this database (and hour of the week, when seasonal)
--                                       -> adba.ufn_dynamic_threshold
--   * static_until_mature = 1           -> the static floors
-- Mature = at least 20 samples, the first at least 7 days old. A few minutes of history on a
-- quiet server has almost no spread, so any normal activity would look like a breach.
-- =============================================================================
CREATE FUNCTION [adba].[ufn_metric_limits]
(
    @metric_key    NVARCHAR (128),
    @database_name NVARCHAR (128)
)
RETURNS TABLE
AS
RETURN
(
    SELECT m.direction,
           warn_threshold = CASE WHEN x.usable = 1 THEN t.warn_threshold ELSE m.static_floor END,
           crit_threshold = CASE WHEN x.usable = 1 THEN t.crit_threshold ELSE COALESCE(m.static_floor_crit, m.static_floor) END,
           threshold_source = CASE WHEN x.usable = 1 THEN t.threshold_source ELSE N'static' END
    FROM adba.baseline_metric AS m
    CROSS APPLY adba.ufn_seasonal_bucket(SYSUTCDATETIME()) AS s
    CROSS APPLY (SELECT bucket = CASE WHEN m.use_seasonality = 1 THEN s.seasonal_bucket ELSE CONVERT(SMALLINT, -1) END) AS b
    LEFT JOIN adba.metric_baseline AS mb
           ON mb.metric_key = m.metric_key
          AND mb.sql_instance = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName'))
          AND mb.database_name = @database_name
          AND mb.seasonal_bucket = b.bucket
    CROSS APPLY (SELECT usable = CASE WHEN m.is_pinned = 1
                                        OR (mb.sample_count >= 20 AND mb.first_sample_utc <= DATEADD(DAY, -7, SYSUTCDATETIME()))
                                      THEN 1 ELSE 0 END) AS x
    CROSS APPLY adba.ufn_dynamic_threshold(m.metric_key, CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')),
                                           @database_name, b.bucket, NULL, NULL) AS t
    WHERE m.metric_key = @metric_key
      AND (x.usable = 1 OR m.static_until_mature = 1)
);
GO
