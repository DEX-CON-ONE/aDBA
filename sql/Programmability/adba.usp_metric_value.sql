-- =============================================================================
-- adba.usp_metric_value — measure one adaptive metric now.
-- =============================================================================
-- The single formula per metric, used by both the collector (adba.usp_collect_metric_samples)
-- and the check (adba.usp_metric_check). Two copies of these formulas had drifted apart: the
-- baseline held bytes where the check compared percent, so a filled baseline raised false
-- Criticals.
--
-- @value is NULL when there is nothing to measure. For wait_rate_pagelatch_ms and
-- deadlock_rate it is the CUMULATIVE counter; the collector turns it into a change.
-- Read-only. @database_name is used only through QUOTENAME.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_metric_value]
    @metric_key    NVARCHAR (128),
    @database_name NVARCHAR (128) = N'',
    @value         FLOAT (53) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @value = NULL;

    DECLARE @cmd NVARCHAR (MAX), @in_db NVARCHAR (300) = QUOTENAME(@database_name) + N'.sys.sp_executesql';

    -- Per-database metrics: a dropped or offline database has no value.
    IF @database_name <> N'' AND ISNULL(CONVERT(NVARCHAR (60), DATABASEPROPERTYEX(@database_name, 'Status')), N'') <> N'ONLINE'
        RETURN;
    -- An availability group secondary is read-only at best: the primary reports for it.
    IF EXISTS (SELECT 1 FROM adba.vw_user_database WHERE name = @database_name AND is_secondary = 1)
        RETURN;

    IF @metric_key = N'db_free_space_pct'
    BEGIN
        -- Room left counts the space the file can still grow into (its own limit, or what is
        -- free on the drive). Without that, a small file that grows normally reads as nearly
        -- full. FILEPROPERTY only works in the current database, so run inside the target.
        SET @cmd = N'SELECT @o = MIN(100.0 * (f.size - ISNULL(FILEPROPERTY(f.name, ''SpaceUsed''), 0) + g.pages)
                                     / NULLIF(f.size + g.pages, 0))
                     FROM sys.database_files f
                     OUTER APPLY sys.dm_os_volume_stats(DB_ID(), f.file_id) v
                     CROSS APPLY (SELECT drive = ISNULL(v.available_bytes, 0) / 8192.0,
                                         own = CASE WHEN f.max_size = -1 THEN 1E18 ELSE CONVERT(FLOAT, f.max_size) - f.size END) l
                     CROSS APPLY (SELECT pages = CASE WHEN f.growth = 0 OR l.own <= 0 THEN 0
                                                      WHEN l.own < l.drive THEN l.own ELSE l.drive END) g
                     WHERE f.type IN (0, 1);';
        EXEC @in_db @cmd, N'@o float OUTPUT', @o = @value OUTPUT;
    END
    ELSE IF @metric_key = N'stats_mod_ratio'
    BEGIN
        SET @cmd = N'SELECT @o = ISNULL(MAX(sp.modification_counter), 0)
                     FROM sys.stats s
                     JOIN sys.objects o ON o.object_id = s.object_id AND o.type = ''U'' AND o.is_ms_shipped = 0
                     CROSS APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp;';
        EXEC @in_db @cmd, N'@o float OUTPUT', @o = @value OUTPUT;
    END
    ELSE IF @metric_key = N'index_frag_pct'
        SELECT @value = ISNULL(MAX(ps.avg_fragmentation_in_percent), 0)
        FROM sys.dm_db_index_physical_stats(DB_ID(@database_name), NULL, NULL, NULL, 'LIMITED') ps
        WHERE ps.page_count > 1000 AND ps.index_id > 0;
    ELSE IF @metric_key = N'volume_free_space_pct'
        SELECT @value = MIN(100.0 * vs.available_bytes / NULLIF(vs.total_bytes, 0))
        FROM sys.master_files mf
        CROSS APPLY sys.dm_os_volume_stats(mf.database_id, mf.file_id) vs;
    ELSE IF @metric_key = N'tempdb_used_bytes'
        SELECT @value = SUM(user_object_reserved_page_count + internal_object_reserved_page_count
                            + version_store_reserved_page_count) * 8192.0
        FROM tempdb.sys.dm_db_file_space_usage;
    ELSE IF @metric_key = N'wait_rate_pagelatch_ms'
        SELECT @value = SUM(wait_time_ms) FROM sys.dm_os_wait_stats WHERE wait_type LIKE 'PAGELATCH%';
    ELSE IF @metric_key = N'deadlock_rate'
        SELECT @value = MAX(cntr_value) FROM sys.dm_os_performance_counters
        WHERE counter_name = N'Number of Deadlocks/sec' AND instance_name = N'_Total';
    ELSE IF @metric_key = N'proc_avg_duration_us'
        -- Only plans that ran recently: otherwise one slow query keeps the value high until
        -- its plan leaves the cache.
        SELECT @value = ISNULL(MAX(total_elapsed_time / NULLIF(execution_count, 0)), 0)
        FROM sys.dm_exec_query_stats
        WHERE last_execution_time > DATEADD(MINUTE, -10, GETDATE());
    ELSE IF @metric_key = N'ple_seconds'
        SELECT @value = MIN(cntr_value) FROM sys.dm_os_performance_counters
        WHERE counter_name LIKE N'Page life expectancy%';
    ELSE IF @metric_key = N'lead_blocker_seconds'
        SELECT @value = ISNULL(MAX(wait_duration_ms), 0) FROM sys.dm_os_waiting_tasks
        WHERE blocking_session_id IS NOT NULL AND blocking_session_id <> 0;
    ELSE IF @metric_key = N'job_run_duration_s'
        -- Current Agent session only: a job cut off by an Agent restart keeps an open row in
        -- the old session and would look like it is still running.
        SELECT @value = ISNULL(MAX(DATEDIFF(SECOND, ja.start_execution_date, GETDATE())), 0)
        FROM msdb.dbo.sysjobactivity ja
        WHERE ja.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
          AND ja.start_execution_date IS NOT NULL AND ja.stop_execution_date IS NULL;
    ELSE IF @metric_key = N'missing_index_impact'
        SELECT @value = ISNULL(MAX(avg_user_impact), 0) FROM sys.dm_db_missing_index_group_stats;
END;
GO
