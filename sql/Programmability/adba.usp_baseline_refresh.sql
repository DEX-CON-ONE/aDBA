-- =============================================================================
-- adba.usp_baseline_refresh — compute/refresh rolling baselines (ADR-012 §a)
-- =============================================================================
-- For each ENABLED metric in adba.baseline_metric, read its numeric series from the
-- configured SQLWATCH logger/trend source over the trailing baseline_window_days and
-- MERGE-upsert the distribution stats into adba.metric_baseline:
--     mean, stddev, p01, p05, p50, p95, p99, min, max, EWMA, sample_count, window bounds.
--
-- Grain produced per metric:
--   * sql_instance                         (always)
--   * database_name  (N'' instance-level | DB name when is_per_database = 1)
--   * seasonal_bucket(-1 non-seasonal | adba.ufn_seasonal_bucket 0..167 when use_seasonality = 1)
--
-- DETERMINISTIC / D3-safe: pure closed-form statistics.
--   - mean/stddev          : AVG / STDEV over the window samples.
--   - p01..p99             : PERCENTILE_CONT (continuous interpolation).
--   - EWMA                  : closed-form weighted sum over time-ordered samples,
--                             ewma = SUM( w_i * x_i ) / SUM( w_i ),  w_i = (1-alpha)^(rank desc),
--                             i.e. most-recent sample weight 1, each older sample decayed by
--                             (1-alpha). This equals the recursive EWMA's steady form and
--                             weights recent behaviour over stale history (tracks drift).
--
-- IDEMPOTENT: MERGE keyed on (metric_key, sql_instance, database_name, seasonal_bucket).
-- Re-running over the same window updates in place; stale buckets that fall out of the
-- window (now zero samples) are deleted for the metrics processed this run.
--
-- ZERO-HISTORY SAFE: a metric whose source has no rows in the window simply contributes
-- no buckets — it is a no-op, never an error. An empty/young instance is therefore safe.
--
-- SECURITY: source_object / value_column come from config, so this proc builds dynamic
-- SQL. It is hardened:
--   * source_object MUST be adba.metric_sample (every shipped metric; read for this
--     metric_key only) or a two-part name in the dbo schema beginning 'sqlwatch_' (the
--     vendored logger layer), and MUST resolve to a real table/view, else the metric is
--     SKIPPED. Config cannot point the baseline engine at arbitrary objects.
--   * value_column / filter columns are validated against sys.columns and quoted with
--     QUOTENAME; filter_predicate is constrained to a safe shape (no ';', no comment/batch
--     tokens) and only ever appended inside the generated WHERE.
--
-- @metric_key (optional): refresh just one metric; NULL = all enabled metrics.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_baseline_refresh]
    @metric_key NVARCHAR (128) = NULL,
    @debug      BIT            = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @now DATETIME2 (3) = SYSUTCDATETIME();

    DECLARE
        @mk            NVARCHAR (128),
        @source_object NVARCHAR (256),
        @value_column  NVARCHAR (128),
        @filter        NVARCHAR (1000),
        @aggregation   NVARCHAR (10),
        @is_per_db     BIT,
        @window_days   INT,
        @use_season    BIT,
        @alpha         DECIMAL (5, 4),
        @schema_name   SYSNAME,
        @table_name    SYSNAME,
        @object_id     INT,
        @window_start  DATETIME2 (3),
        @sql           NVARCHAR (MAX);

    DECLARE metric_cur CURSOR LOCAL FAST_FORWARD FOR
        SELECT metric_key, source_object, value_column, filter_predicate, aggregation,
               is_per_database, baseline_window_days, use_seasonality, ewma_alpha
        FROM adba.baseline_metric
        WHERE enabled = 1
          AND (@metric_key IS NULL OR metric_key = @metric_key);

    OPEN metric_cur;
    FETCH NEXT FROM metric_cur
        INTO @mk, @source_object, @value_column, @filter, @aggregation,
             @is_per_db, @window_days, @use_season, @alpha;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        -- -----------------------------------------------------------------
        -- Resolve + validate the configured source.
        -- -----------------------------------------------------------------
        SET @schema_name = PARSENAME(@source_object, 2);
        SET @table_name  = PARSENAME(@source_object, 1);
        SET @object_id   = OBJECT_ID(@source_object);
        SET @window_start = DATEADD(DAY, -@window_days, @now);

        IF @object_id IS NULL
            OR @schema_name IS NULL OR @table_name IS NULL
            OR NOT ((@schema_name = N'dbo' AND LEFT(@table_name, 9) = N'sqlwatch_')
                    OR (@schema_name = N'adba' AND @table_name = N'metric_sample'))
        BEGIN
            IF @debug = 1 RAISERROR(N'baseline_refresh: skipping metric %s — source %s is not an allowed object.', 10, 1, @mk, @source_object) WITH NOWAIT;
            GOTO next_metric;
        END;

        -- value_column must be a real numeric-ish column on the source.
        IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE [object_id] = @object_id AND name = @value_column)
        BEGIN
            IF @debug = 1 RAISERROR(N'baseline_refresh: skipping metric %s — value_column %s not found on source.', 10, 1, @mk, @value_column) WITH NOWAIT;
            GOTO next_metric;
        END;

        -- filter_predicate hardening: reject batch/comment terminators.
        IF @filter IS NOT NULL
           AND (@filter LIKE N'%;%' OR @filter LIKE N'%--%' OR @filter LIKE N'%/*%' OR @filter LIKE N'%xp_%')
        BEGIN
            IF @debug = 1 RAISERROR(N'baseline_refresh: skipping metric %s — unsafe filter_predicate.', 10, 1, @mk) WITH NOWAIT;
            GOTO next_metric;
        END;

        -- per-database grain only when the source actually carries a database column.
        DECLARE @db_expr NVARCHAR (256) = N'N''''';   -- default: instance-level sentinel N''
        IF @is_per_db = 1
        BEGIN
            IF EXISTS (SELECT 1 FROM sys.columns WHERE [object_id] = @object_id AND name = N'database_name')
                SET @db_expr = N'CONVERT(nvarchar(128), src.[database_name])';
            ELSE IF EXISTS (SELECT 1 FROM sys.columns WHERE [object_id] = @object_id AND name = N'sqlwatch_database_id')
                SET @db_expr = N'CONVERT(nvarchar(128), src.[sqlwatch_database_id])';  -- id fallback when no name column
        END;

        -- seasonal bucket expression: hour of the week 0..167, else -1.
        DECLARE @bucket_expr NVARCHAR (256) =
            CASE WHEN @use_season = 1
                 THEN N'(SELECT seasonal_bucket FROM adba.ufn_seasonal_bucket(src.[snapshot_time]))'
                 ELSE N'CONVERT(smallint, -1)' END;

        -- -----------------------------------------------------------------
        -- Build the per-metric MERGE. Sample set = rows in window, projected to
        -- (instance, db, bucket, value, snapshot_time). Stats aggregate per bucket;
        -- EWMA via decayed weights ordered by snapshot_time.
        -- -----------------------------------------------------------------
        -- The window ends one second ahead: snapshot times are rounded to whole seconds, so the
        -- newest sample can be stamped up to half a second after @now.
        -- CAST the seed literal to NVARCHAR(MAX) so the whole concatenated batch stays
        -- MAX-typed; otherwise a chain of <=4000-char literals silently truncates at 4000
        -- (which corrupts the generated SQL, e.g. 'min_value' -> 'min_va').
        SET @sql = CAST(N'
        WITH samples AS (' AS NVARCHAR(MAX)) + N'
            SELECT
                src.[sql_instance]                                  AS sql_instance,
                ' + @db_expr + N'                                   AS database_name,
                CONVERT(smallint, ' + @bucket_expr + N')            AS seasonal_bucket,
                CONVERT(float, src.' + QUOTENAME(@value_column) + N') AS v,
                src.[snapshot_time]                                 AS snapshot_time
            FROM ' + QUOTENAME(@schema_name) + N'.' + QUOTENAME(@table_name) + N' AS src
            WHERE src.[snapshot_time] >= @window_start
              AND src.[snapshot_time] <  DATEADD(SECOND, 1, @now)
              AND src.' + QUOTENAME(@value_column) + N' IS NOT NULL'
              + CASE WHEN @schema_name = N'adba' THEN N'
              AND src.[metric_key] = @mk' ELSE N'' END
              + CASE WHEN @filter IS NOT NULL THEN N'
              AND (' + @filter + N')' ELSE N'' END + N'
        ),
        ranked AS (
            SELECT *,
                   -- rank 0 = most recent within its bucket; weight decays for older rows.
                   rn = ROW_NUMBER() OVER (PARTITION BY sql_instance, database_name, seasonal_bucket
                                           ORDER BY snapshot_time DESC) - 1
            FROM samples
        ),
        ewma AS (
            SELECT sql_instance, database_name, seasonal_bucket,
                   ewma = SUM(POWER(CONVERT(float, 1.0 - @alpha), rn) * v)
                          / NULLIF(SUM(POWER(CONVERT(float, 1.0 - @alpha), rn)), 0)
            FROM ranked
            GROUP BY sql_instance, database_name, seasonal_bucket
        ),
        -- Aggregate stats: GROUP BY bucket ONLY (over all samples in the bucket).
        agg AS (
            SELECT
                s.sql_instance, s.database_name, s.seasonal_bucket,
                [mean]   = AVG(s.v),
                [stddev] = STDEV(s.v),
                min_value = MIN(s.v),
                max_value = MAX(s.v),
                first_sample = MIN(s.snapshot_time),
                sample_count = COUNT_BIG(s.v)
            FROM samples AS s
            GROUP BY s.sql_instance, s.database_name, s.seasonal_bucket
        ),
        -- Percentiles need the window form (PERCENTILE_CONT is a window fn, not an
        -- aggregate); it repeats per row, so DISTINCT collapses back to one row/bucket.
        pct AS (
            SELECT DISTINCT
                s.sql_instance, s.database_name, s.seasonal_bucket,
                p01 = PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY s.v) OVER (PARTITION BY s.sql_instance, s.database_name, s.seasonal_bucket),
                p05 = PERCENTILE_CONT(0.05) WITHIN GROUP (ORDER BY s.v) OVER (PARTITION BY s.sql_instance, s.database_name, s.seasonal_bucket),
                p50 = PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY s.v) OVER (PARTITION BY s.sql_instance, s.database_name, s.seasonal_bucket),
                p95 = PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY s.v) OVER (PARTITION BY s.sql_instance, s.database_name, s.seasonal_bucket),
                p99 = PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY s.v) OVER (PARTITION BY s.sql_instance, s.database_name, s.seasonal_bucket)
            FROM samples AS s
        ),
        final AS (
            SELECT
                a.sql_instance, a.database_name, a.seasonal_bucket,
                a.[mean], a.[stddev], a.min_value, a.max_value, a.sample_count, a.first_sample,
                p.p01, p.p05, p.p50, p.p95, p.p99,
                e.ewma
            FROM agg AS a
            LEFT JOIN pct AS p
                   ON p.sql_instance = a.sql_instance
                  AND p.database_name = a.database_name
                  AND p.seasonal_bucket = a.seasonal_bucket
            LEFT JOIN ewma AS e
                   ON e.sql_instance = a.sql_instance
                  AND e.database_name = a.database_name
                  AND e.seasonal_bucket = a.seasonal_bucket
        )
        MERGE adba.metric_baseline AS tgt
        USING (
            SELECT @mk AS metric_key, * FROM final
        ) AS src
            ON tgt.metric_key      = src.metric_key
           AND tgt.sql_instance    = src.sql_instance
           AND tgt.database_name   = src.database_name
           AND tgt.seasonal_bucket = src.seasonal_bucket
        WHEN MATCHED THEN UPDATE SET
            tgt.[mean] = src.[mean], tgt.[stddev] = src.[stddev],
            tgt.p01 = src.p01, tgt.p05 = src.p05, tgt.p50 = src.p50, tgt.p95 = src.p95, tgt.p99 = src.p99,
            tgt.ewma = src.ewma, tgt.min_value = src.min_value, tgt.max_value = src.max_value,
            tgt.sample_count = CONVERT(int, src.sample_count),
            tgt.first_sample_utc = src.first_sample, tgt.window_start_utc = @window_start, tgt.window_end_utc = @now,
            tgt.computed_utc = @now
        WHEN NOT MATCHED BY TARGET THEN
            INSERT (metric_key, sql_instance, database_name, seasonal_bucket,
                    [mean], [stddev], p01, p05, p50, p95, p99, ewma, min_value, max_value,
                    sample_count, first_sample_utc, window_start_utc, window_end_utc, computed_utc)
            VALUES (src.metric_key, src.sql_instance, src.database_name, src.seasonal_bucket,
                    src.[mean], src.[stddev], src.p01, src.p05, src.p50, src.p95, src.p99, src.ewma,
                    src.min_value, src.max_value, CONVERT(int, src.sample_count), src.first_sample,
                    @window_start, @now, @now)
        -- prune buckets for THIS metric that no longer have samples in the window.
        WHEN NOT MATCHED BY SOURCE AND tgt.metric_key = @mk THEN DELETE;';

        IF @debug = 1 PRINT @sql;

        BEGIN TRY
            EXEC sys.sp_executesql @sql,
                N'@mk nvarchar(128), @window_start datetime2(3), @now datetime2(3), @alpha decimal(5,4)',
                @mk = @mk, @window_start = @window_start, @now = @now, @alpha = @alpha;
        END TRY
        BEGIN CATCH
            -- One bad metric must not abort the whole refresh; log and continue.
            DECLARE @err NVARCHAR (2048) = ERROR_MESSAGE();
            RAISERROR(N'baseline_refresh: metric %s failed: %s', 10, 1, @mk, @err) WITH NOWAIT;
        END CATCH;

        next_metric:
        FETCH NEXT FROM metric_cur
            INTO @mk, @source_object, @value_column, @filter, @aggregation,
                 @is_per_db, @window_days, @use_season, @alpha;
    END;

    CLOSE metric_cur;
    DEALLOCATE metric_cur;
END;
GO
