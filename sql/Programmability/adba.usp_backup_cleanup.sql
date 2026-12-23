-- =============================================================================
-- adba.usp_backup_cleanup — remove aDBA's own expired backup files.
-- =============================================================================
-- Without this, run_backup fills the destination: nothing else knows about its files.
--
-- WHAT IT MAY DELETE: only files that msdb records as written by adba.usp_run_backup
-- (backupset.name = 'aDBA run_backup') on this server. Backups made by any other tool, and
-- backups aDBA made before this procedure existed, are never touched.
--
-- WHAT IT KEEPS, per database:
--   * everything newer than adba.config backup_retention_days (default 7);
--   * the newest good full at or before that cutoff, plus every later log backup, so any
--     point inside the retention period can still be restored.
-- If there is no such full, nothing is deleted. The newest good full is therefore always kept.
--
-- It does nothing when backup_retention_days is 0 or invalid, when remediation_mode is
-- detect_only, or on Azure SQL Managed Instance (files are in blob storage).
--
--   @plan_only 1 = return the files it would delete, and delete nothing.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_backup_cleanup]
    @plan_only BIT = 0
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @days INT = TRY_CONVERT(INT, ISNULL(
        (SELECT config_value FROM adba.config WHERE config_key = N'backup_retention_days'), N'7'));
    IF ISNULL(@days, 0) < 1 OR CONVERT(INT, SERVERPROPERTY('EngineEdition')) = 8 RETURN;
    IF @plan_only = 0
       AND EXISTS (SELECT 1 FROM adba.config
                   WHERE config_key = N'remediation_mode' AND config_value = N'detect_only') RETURN;

    DECLARE @cutoff DATETIME = DATEADD(DAY, -@days, GETDATE());   -- msdb stores local time

    CREATE TABLE #own
    (
        backup_set_id INT              NOT NULL PRIMARY KEY,
        database_guid UNIQUEIDENTIFIER NULL,
        type          CHAR (1)         NOT NULL,
        started       DATETIME         NOT NULL,
        finished      DATETIME         NOT NULL,
        is_damaged    BIT              NOT NULL,
        path          NVARCHAR (260)   NOT NULL,
        on_disk       BIT              NOT NULL DEFAULT (0)
    );
    INSERT INTO #own (backup_set_id, database_guid, type, started, finished, is_damaged, path)
    SELECT b.backup_set_id, b.database_guid, b.type, b.backup_start_date, b.backup_finish_date,
           ISNULL(b.is_damaged, 0), f.physical_device_name
    FROM msdb.dbo.backupset b
    JOIN msdb.dbo.backupmediafamily f ON f.media_set_id = b.media_set_id
    WHERE b.name = N'aDBA run_backup'
      AND b.server_name = CONVERT(NVARCHAR (128), SERVERPROPERTY('ServerName'))
      AND b.type IN ('D', 'L')
      AND b.backup_start_date IS NOT NULL AND b.backup_finish_date IS NOT NULL
      AND f.device_type = 2 AND f.physical_device_name IS NOT NULL;

    EXEC sys.sp_executesql N'UPDATE o SET on_disk = 1 FROM #own o
        CROSS APPLY sys.dm_os_file_exists(o.path) e WHERE e.file_exists = 1;';

    -- The full each database must keep. Log files fall back to another tool's full when
    -- aDBA has none, so they do not pile up on servers where B1 never fires.
    CREATE TABLE #expired (path NVARCHAR (260) NOT NULL);
    INSERT INTO #expired (path)
    SELECT o.path
    FROM #own o
    CROSS APPLY
    (
        SELECT own_full = MAX(k.started)
        FROM #own k
        WHERE k.database_guid = o.database_guid AND k.type = 'D' AND k.is_damaged = 0
          AND k.on_disk = 1 AND k.finished <= @cutoff
    ) a
    CROSS APPLY
    (
        SELECT any_full = MAX(b.backup_start_date)
        FROM msdb.dbo.backupset b
        WHERE b.database_guid = o.database_guid AND b.type = 'D'
          AND ISNULL(b.is_damaged, 0) = 0 AND ISNULL(b.is_snapshot, 0) = 0
          AND ISNULL(b.name, N'') <> N'aDBA run_backup' AND b.backup_finish_date <= @cutoff
    ) x
    WHERE o.on_disk = 1
      AND o.finished < CASE WHEN o.type = 'L' THEN ISNULL(a.own_full, x.any_full) ELSE a.own_full END;

    IF @plan_only = 1
    BEGIN
        SELECT path FROM #expired ORDER BY path;
        RETURN;
    END;

    DECLARE @path NVARCHAR (260), @still_there INT, @failed INT = 0;
    DECLARE c CURSOR LOCAL STATIC FOR SELECT path FROM #expired;
    OPEN c;
    FETCH NEXT FROM c INTO @path;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        -- xp_delete_file checks the header and refuses anything that is not a SQL Server backup.
        BEGIN TRY
            EXEC sys.sp_executesql N'EXEC master.dbo.xp_delete_file 0, @p;', N'@p nvarchar(260)', @p = @path;
        END TRY
        BEGIN CATCH
            PRINT CONCAT(N'backup_cleanup: ', ERROR_MESSAGE());
        END CATCH;
        EXEC sys.sp_executesql N'SELECT @x = file_exists FROM sys.dm_os_file_exists(@p);',
            N'@p nvarchar(260), @x int OUTPUT', @p = @path, @x = @still_there OUTPUT;
        IF @still_there = 1 SET @failed += 1;
        PRINT CONCAT(N'backup_cleanup: ', CASE WHEN @still_there = 1 THEN N'could not delete ' ELSE N'deleted ' END, @path);
        FETCH NEXT FROM c INTO @path;
    END;
    CLOSE c;
    DEALLOCATE c;

    IF @failed > 0
    BEGIN
        DECLARE @msg NVARCHAR (2048) =
            CONCAT(N'backup_cleanup: ', @failed, N' expired backup file(s) could not be deleted; see the job output.');
        THROW 50017, @msg, 1;
    END;
END;
GO
