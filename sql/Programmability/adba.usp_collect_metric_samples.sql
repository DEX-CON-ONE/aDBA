-- =============================================================================
-- adba.usp_collect_metric_samples — record the adaptive metrics (feeds the baselines).
-- =============================================================================
-- Runs at the start of the 'aDBA - ProcessChecks' job. Each metric has its own interval, so
-- the index scan (index_frag_pct) runs once a day and not every five minutes.
--
-- A metric that fails is logged and skipped: it must not stop the checks that follow. A metric
-- with no recent sample is listed by adba.usp_health_report (result set 7) and the daily digest.
--
-- Reading the statistics of a busy database (tempdb above all) can be chosen as a deadlock victim.
-- That is a matter of timing and not a fault, so the metric is tried up to three times.
--
-- @force = 1 samples every metric now, whatever its interval.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_collect_metric_samples]
    @force BIT = 0
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')),
            @now DATETIME2 (0) = SYSUTCDATETIME();

    -- kind: I = instance value, C = change in a cumulative counter, D = one value per database.
    DECLARE @metric TABLE (metric_key NVARCHAR (128) PRIMARY KEY, kind CHAR (1) NOT NULL, every_minutes INT NOT NULL);
    INSERT INTO @metric (metric_key, kind, every_minutes)
    VALUES (N'ple_seconds', 'I', 0),            (N'tempdb_used_bytes', 'I', 0),
           (N'proc_avg_duration_us', 'I', 0),   (N'lead_blocker_seconds', 'I', 0),
           (N'job_run_duration_s', 'I', 0),     (N'volume_free_space_pct', 'I', 15),
           (N'missing_index_impact', 'I', 60),  (N'wait_rate_pagelatch_ms', 'C', 0),
           (N'deadlock_rate', 'C', 0),          (N'db_free_space_pct', 'D', 60),
           (N'stats_mod_ratio', 'D', 60),       (N'index_frag_pct', 'D', 1440);

    DECLARE @work TABLE (id INT IDENTITY (1, 1) PRIMARY KEY, metric_key NVARCHAR (128) NOT NULL,
                         kind CHAR (1) NOT NULL, database_name NVARCHAR (128) NOT NULL);
    INSERT INTO @work (metric_key, kind, database_name)
    SELECT m.metric_key, m.kind, t.database_name
    FROM @metric m
    JOIN adba.baseline_metric bm ON bm.metric_key = m.metric_key AND bm.enabled = 1
    CROSS APPLY (SELECT database_name = CONVERT(NVARCHAR (128), N'') WHERE m.kind <> 'D'
                 UNION ALL
                 SELECT d.name FROM sys.databases d
                 WHERE m.kind = 'D' AND d.state_desc = N'ONLINE' AND d.source_database_id IS NULL
                   AND HAS_DBACCESS(d.name) = 1 AND d.name <> N'aDBA_restore_test') t
    WHERE @force = 1
       OR NOT EXISTS (SELECT 1 FROM adba.metric_sample s
                      WHERE s.metric_key = m.metric_key AND s.sql_instance = @inst AND s.database_name = t.database_name
                        -- one minute of slack, so job start jitter does not skip a turn
                        AND s.snapshot_time > DATEADD(SECOND, -(m.every_minutes * 60 - 60), @now));

    DECLARE @id INT = 1, @key NVARCHAR (128), @kind CHAR (1), @db NVARCHAR (128),
            @value FLOAT, @raw FLOAT, @prev_raw FLOAT, @prev_time DATETIME2 (0), @err NVARCHAR (MAX),
            @attempt INT = 1;

    WHILE EXISTS (SELECT 1 FROM @work WHERE id = @id)
    BEGIN
        SELECT @key = metric_key, @kind = kind, @db = database_name FROM @work WHERE id = @id;
        SELECT @value = NULL, @raw = NULL, @prev_raw = NULL, @prev_time = NULL;
        BEGIN TRY
            EXEC adba.usp_metric_value @metric_key = @key, @database_name = @db, @value = @value OUTPUT;

            IF @kind = 'C'
            BEGIN
                SELECT TOP (1) @prev_raw = raw_value, @prev_time = snapshot_time
                FROM adba.metric_sample
                WHERE metric_key = @key AND sql_instance = @inst AND database_name = @db AND snapshot_time < @now
                ORDER BY snapshot_time DESC;

                -- No change to report for the first sample, or after a gap: a rate averaged over
                -- a long stop would hide or invent a spike. A lower counter means a restart.
                SET @raw = @value;
                SET @value = CASE WHEN @prev_time IS NULL OR @prev_time < DATEADD(HOUR, -1, @now) THEN NULL
                                  WHEN @raw >= @prev_raw THEN @raw - @prev_raw
                                  ELSE @raw END;
                IF @key = N'wait_rate_pagelatch_ms'
                    SET @value = @value * 60.0 / NULLIF(DATEDIFF(SECOND, @prev_time, @now), 0);
            END;

            IF (@value IS NOT NULL OR @raw IS NOT NULL)
               AND NOT EXISTS (SELECT 1 FROM adba.metric_sample
                               WHERE metric_key = @key AND sql_instance = @inst AND database_name = @db AND snapshot_time = @now)
                INSERT INTO adba.metric_sample (metric_key, sql_instance, database_name, snapshot_time, sample_value, raw_value)
                VALUES (@key, @inst, @db, @now, @value, @raw);
        END TRY
        BEGIN CATCH
            IF ERROR_NUMBER() = 1205 AND @@TRANCOUNT = 0 AND @attempt < 3
            BEGIN
                SET @attempt += 1;
                WAITFOR DELAY '00:00:01';
                CONTINUE;
            END;
            SET @err = CONCAT(N'collect_metric_samples: ', @key, N' ', @db, N': ', ERROR_MESSAGE());
            IF XACT_STATE() = -1 THROW;
            BEGIN TRY
                EXEC dbo.usp_sqlwatch_internal_log @proc_id = @@PROCID, @process_stage = 'ADBA-COLLECT-SAMPLES',
                     @process_message = @err, @process_message_type = 'ERROR';
            END TRY
            BEGIN CATCH
                PRINT @err;
            END CATCH;
        END CATCH;
        SELECT @id += 1, @attempt = 1;
    END;

    -- Average read latency per database, from the file statistics the Collectors job records.
    -- No reads in the interval means no latency to record.
    IF EXISTS (SELECT 1 FROM adba.baseline_metric WHERE metric_key = N'data_file_read_latency_ms' AND enabled = 1)
        INSERT INTO adba.metric_sample (metric_key, sql_instance, database_name, snapshot_time, sample_value)
        SELECT N'data_file_read_latency_ms', @inst, d.database_name, f.snapshot_time,
               SUM(CONVERT(FLOAT, f.io_stall_read_ms_delta)) / SUM(CONVERT(FLOAT, f.num_of_reads_delta))
        FROM dbo.sqlwatch_logger_perf_file_stats f
        JOIN dbo.sqlwatch_meta_database d
          ON d.sql_instance = f.sql_instance AND d.sqlwatch_database_id = f.sqlwatch_database_id
        WHERE f.sql_instance = @inst AND d.is_current = 1
          AND f.snapshot_time = (SELECT MAX(snapshot_time) FROM dbo.sqlwatch_logger_perf_file_stats WHERE sql_instance = @inst)
          AND NOT EXISTS (SELECT 1 FROM adba.metric_sample s
                          WHERE s.metric_key = N'data_file_read_latency_ms' AND s.sql_instance = @inst
                            AND s.database_name = d.database_name AND s.snapshot_time = f.snapshot_time)
        GROUP BY d.database_name, f.snapshot_time
        HAVING SUM(CONVERT(FLOAT, f.num_of_reads_delta)) > 0;
END;
GO
