-- =============================================================================
-- adba.usp_test_restore — prove that backups can be restored (canon B4).
-- =============================================================================
-- Restores the newest full backup of a database to a short-lived copy named
-- aDBA_restore_test, runs DBCC CHECKDB on the copy, records the result in adba.restore_test
-- and drops the copy.
--
-- INPUTS:
--   @database_name  test this database now, even when test restores are switched off or it is
--                   not due. NULL (the nightly job) = every due database, longest wait first,
--                   until adba.config restore_test_max_minutes is used up.
--
-- WHAT A PASS MEANS: the newest full backup taken by ANY tool restored on this server and the
-- copy has no corruption. Differential and log backups are not replayed.
--
-- SAFETY:
--   * The copy gets its own file names and is restored WITHOUT the REPLACE option, so SQL
--     Server refuses to touch an existing database or file.
--   * A database named aDBA_restore_test is dropped only when adba.restore_test shows that a
--     test created it. Any other database with that name stops the run.
--   * The backup's full size plus adba.config backup_min_free_mb must fit on the volume.
--   * The copy is restored for administrators only (RESTRICTED_USER).
-- Azure SQL Managed Instance is refused: it takes and tests its own backups.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_test_restore]
    @database_name SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;

    IF @database_name IS NULL AND NOT EXISTS (SELECT 1 FROM adba.config
        WHERE config_key = N'restore_test_enabled' AND config_value IN (N'true', N'1')) RETURN;
    IF CONVERT(INT, SERVERPROPERTY('EngineEdition')) = 8
        THROW 50019, 'test_restore: Azure SQL Managed Instance restores are not supported', 1;
    IF @database_name IS NOT NULL AND NOT EXISTS (SELECT 1 FROM adba.vw_user_database WHERE name = @database_name)
        THROW 50019, 'test_restore: no user database has that name on this server', 1;

    DECLARE @lock INT;
    EXEC @lock = sys.sp_getapplock @Resource = N'adba.usp_test_restore', @LockMode = N'Exclusive',
                                   @LockOwner = N'Session', @LockTimeout = 0;
    IF @lock < 0
        THROW 50019, 'test_restore: another test restore is running', 1;

    DECLARE @copy SYSNAME = N'aDBA_restore_test',
            @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')),
            @begin DATETIME2 (3) = SYSUTCDATETIME(),
            @max_minutes INT, @every_days INT, @min_free_mb BIGINT, @folder NVARCHAR (4000),
            @db SYSNAME, @test_id BIGINT, @set_id INT, @position INT, @media_set_id INT,
            @finished DATETIME, @paths NVARCHAR (MAX), @missing NVARCHAR (4000), @size_mb BIGINT, @free_mb BIGINT,
            @sql NVARCHAR (MAX), @moves NVARCHAR (MAX), @err NVARCHAR (2000), @sep NCHAR (1), @check_start DATETIME;

    SELECT @max_minutes = ISNULL(MAX(CASE WHEN config_key = N'restore_test_max_minutes' THEN TRY_CONVERT(INT, config_value) END), 120),
           @every_days  = ISNULL(MAX(CASE WHEN config_key = N'restore_test_every_days'  THEN TRY_CONVERT(INT, config_value) END), 30),
           @min_free_mb = ISNULL(MAX(CASE WHEN config_key = N'backup_min_free_mb'       THEN TRY_CONVERT(BIGINT, config_value) END), 5120),
           @folder      = MAX(CASE WHEN config_key = N'restore_test_folder' THEN NULLIF(LTRIM(RTRIM(config_value)), N'') END)
    FROM adba.config;
    SET @folder = ISNULL(@folder, CONVERT(NVARCHAR (4000), SERVERPROPERTY('InstanceDefaultDataPath')));
    SET @sep = CASE WHEN LEFT(@folder, 1) = N'/' THEN N'/' ELSE N'\' END;
    WHILE RIGHT(@folder, 1) IN (N'\', N'/') SET @folder = LEFT(@folder, LEN(@folder) - 1);

    DECLARE @done TABLE (name SYSNAME PRIMARY KEY);

    BEGIN TRY
        -- A copy left behind by a run that was cut off.
        IF DB_ID(@copy) IS NOT NULL
        BEGIN
            IF NOT EXISTS (SELECT 1 FROM adba.restore_test WHERE sql_instance = @inst AND outcome = N'running')
                THROW 50019, 'test_restore: a database named aDBA_restore_test exists that aDBA did not create; rename or remove it', 1;
            EXEC adba.usp_test_restore_drop;
        END;
        UPDATE adba.restore_test
        SET outcome = N'failed', completed_utc = SYSUTCDATETIME(), detail = N'The test was cut off before it finished.'
        WHERE sql_instance = @inst AND outcome = N'running';

        WHILE 1 = 1
        BEGIN
            SET @db = NULL;
            SELECT TOP (1) @db = s.name
            FROM adba.vw_restore_test_status s
            WHERE s.name NOT IN (SELECT name FROM @done)
              AND ( s.name = @database_name
                    OR ( @database_name IS NULL AND s.in_scope = 1
                         AND ( s.last_outcome IS NULL OR s.last_outcome = N'failed'
                               OR s.last_tested_utc < DATEADD(DAY, -@every_days, SYSUTCDATETIME()) ) ) )
            ORDER BY s.last_tested_utc ASC, s.database_id ASC;
            IF @db IS NULL OR (@database_name IS NULL AND SYSUTCDATETIME() >= DATEADD(MINUTE, @max_minutes, @begin)) BREAK;
            INSERT INTO @done (name) VALUES (@db);

            SELECT @set_id = NULL, @finished = NULL, @paths = NULL, @missing = NULL, @size_mb = NULL,
                   @free_mb = NULL, @moves = NULL, @err = NULL;

            -- Newest full backup of THIS database: a dropped one of the same name does not count.
            SELECT TOP (1) @set_id = b.backup_set_id, @position = b.position, @media_set_id = b.media_set_id,
                           @finished = b.backup_finish_date
            FROM msdb.dbo.backupset b
            JOIN sys.database_recovery_status r ON r.database_guid = b.database_guid AND r.database_id = DB_ID(@db)
            WHERE b.type = 'D' AND ISNULL(b.is_snapshot, 0) = 0 AND ISNULL(b.is_damaged, 0) = 0
              AND EXISTS (SELECT 1 FROM msdb.dbo.backupmediafamily f WHERE f.media_set_id = b.media_set_id AND f.device_type IN (2, 102))
            ORDER BY b.backup_finish_date DESC, b.backup_set_id DESC;

            SELECT @paths = STRING_AGG(CONVERT(NVARCHAR (MAX), N'DISK = N''' + REPLACE(f.physical_device_name, N'''', N'''''') + N''''), N', ')
                            WITHIN GROUP (ORDER BY f.family_sequence_number)
            FROM msdb.dbo.backupmediafamily f WHERE f.media_set_id = @media_set_id AND f.mirror = 0 AND @set_id IS NOT NULL;

            SELECT @size_mb = SUM(CONVERT(BIGINT, bf.file_size)) / 1048576,
                   @moves = STRING_AGG(CONVERT(NVARCHAR (MAX),
                       N'MOVE N''' + REPLACE(bf.logical_name, N'''', N'''''') + N''' TO N'''
                       + REPLACE(CONCAT(@folder, @sep, @copy, N'_', bf.file_number,
                                        CASE bf.file_type WHEN 'L' THEN N'.ldf' WHEN 'D' THEN N'.mdf' ELSE N'' END), N'''', N'''''') + N''''), N', ')
            FROM msdb.dbo.backupfile bf
            WHERE bf.backup_set_id = @set_id;

            INSERT INTO adba.restore_test (sql_instance, database_name, backup_finish_date, backup_path, size_mb, outcome, started_utc)
            VALUES (@inst, @db, @finished, LEFT(@paths, 4000), @size_mb, N'running', SYSUTCDATETIME());
            SET @test_id = SCOPE_IDENTITY();

            BEGIN TRY
                IF @set_id IS NULL
                    THROW 50019, 'No full backup on disk is recorded for this database on this server.', 1;

                SELECT @missing = MIN(f.physical_device_name)
                FROM msdb.dbo.backupmediafamily f
                CROSS APPLY sys.dm_os_file_exists(f.physical_device_name) e
                WHERE f.media_set_id = @media_set_id AND f.mirror = 0 AND e.file_exists = 0;
                IF @missing IS NOT NULL
                BEGIN
                    SET @err = CONCAT(N'The backup file is no longer there: ', @missing);
                    THROW 50019, @err, 1;
                END;

                EXEC adba.usp_free_space_mb @folder = @folder, @free_mb = @free_mb OUTPUT;
                IF @free_mb - @size_mb < @min_free_mb
                BEGIN
                    SET @err = CONCAT(N'Not enough free space in ', @folder, N': ', @free_mb, N' MB free, the copy needs ',
                                      @size_mb, N' MB, and ', @min_free_mb, N' MB must stay free.');
                    THROW 50019, @err, 1;
                END;

                SET @sql = N'RESTORE DATABASE ' + QUOTENAME(@copy) + N' FROM ' + @paths
                         + N' WITH FILE = ' + CONVERT(NVARCHAR (10), @position) + N', ' + @moves + N', RESTRICTED_USER, RECOVERY;';
                EXEC (@sql);
                UPDATE adba.restore_test SET restored_utc = SYSUTCDATETIME() WHERE restore_test_id = @test_id;

                -- CHECKDB stamps the time of a clean run in the database it checked. That stamp is
                -- the proof: corruption messages do not always reach a CATCH block.
                SET @check_start = DATEADD(SECOND, -1, GETDATE());
                SET @sql = N'DBCC CHECKDB (' + QUOTENAME(@copy) + N') WITH NO_INFOMSGS, ALL_ERRORMSGS;';
                EXEC (@sql);
                IF ISNULL(CONVERT(DATETIME, DATABASEPROPERTYEX(@copy, 'LastGoodCheckDbTime')), '19000101') < @check_start
                    THROW 50019, 'The backup restored, but DBCC CHECKDB found corruption in the copy.', 1;
            END TRY
            BEGIN CATCH
                SET @err = ERROR_MESSAGE();
                IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
            END CATCH;

            EXEC adba.usp_test_restore_drop;
            UPDATE adba.restore_test
            SET outcome = CASE WHEN @err IS NULL THEN N'passed' ELSE N'failed' END, detail = @err, completed_utc = SYSUTCDATETIME()
            WHERE restore_test_id = @test_id;
            PRINT CONCAT(N'test_restore: ', @db, CASE WHEN @err IS NULL THEN N' passed' ELSE N' FAILED: ' + @err END);
        END;
    END TRY
    BEGIN CATCH
        EXEC sys.sp_releaseapplock @Resource = N'adba.usp_test_restore', @LockOwner = N'Session';
        THROW;
    END CATCH;

    EXEC sys.sp_releaseapplock @Resource = N'adba.usp_test_restore', @LockOwner = N'Session';
END;
GO
