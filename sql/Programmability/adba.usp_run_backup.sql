-- =============================================================================
-- adba.usp_run_backup — the body of the run_backup action (canon B1/B2).
-- =============================================================================
-- Called by the run_backup template in adba.action_catalog. The decision logic lives in
-- a procedure, not the catalog row, so a DACPAC upgrade reaches existing installs.
--
-- INPUTS:
--   @database_name  the database to back up.
--   @backup_type    FULL (B1, full backup overdue) | LOG (B2, log backup overdue).
--   @plan_only      1 = run every check and return the plan in @result, but take no backup.
--
-- BEHAVIOUR:
--   FULL  BACKUP DATABASE ... COPY_ONLY, so the server's own differential base is untouched.
--   LOG   a normal BACKUP LOG. It has to be a normal one: a COPY_ONLY log backup would
--         clear the alert but never let the log truncate, hiding the risk B2 exists to show.
--         If the database has no log chain yet, SQL Server refuses a log backup (Msg 4214),
--         and a COPY_ONLY full does not start a chain. A normal full is taken first.
--   A FULL is skipped when aDBA took one of the same database in the last hour. B1 and B2 can
--   both be overdue on a new database, and the B2 action has then just taken the base full.
--   A backup that a person asked for is always taken.
--   MI    EngineEdition 8 allows only COPY_ONLY full backups TO URL; LOG is refused.
--
-- SAFETY:
--   * Log-shipping primaries are refused: an extra log backup would break the secondary.
--   * In an availability group, only the preferred backup replica takes backups.
--   * The estimated size plus adba.config backup_min_free_mb must fit on the destination.
--     Free space can only be read for local drives; for a network share the plan records
--     "free_mb":null and the backup goes ahead.
--   * Every backup is written with NAME = 'aDBA run_backup'. adba.usp_backup_cleanup
--     deletes only files carrying that name.
--   * Identifiers are QUOTENAME'd and the path is a bound parameter (ADR-010).
-- =============================================================================
CREATE PROCEDURE [adba].[usp_run_backup]
    @database_name SYSNAME,
    @backup_type   NVARCHAR (4)   = N'FULL',
    @plan_only     BIT            = 0,
    @result        NVARCHAR (MAX) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @msg NVARCHAR (2048);
    SET @backup_type = UPPER(ISNULL(@backup_type, N'FULL'));

    IF @database_name IS NULL
        THROW 50012, 'run_backup requires @database_name', 1;
    IF @backup_type NOT IN (N'FULL', N'LOG')
        THROW 50012, 'run_backup: @backup_type must be FULL or LOG', 1;

    DECLARE @recovery NVARCHAR (60);
    SELECT @recovery = recovery_model_desc
    FROM sys.databases
    WHERE name = @database_name AND state_desc = N'ONLINE';
    IF @recovery IS NULL
        THROW 50012, 'run_backup: database not found or not ONLINE', 1;

    IF EXISTS (SELECT 1 FROM adba.vw_user_database WHERE name = @database_name AND takes_backups = 0)
        THROW 50016, 'run_backup: another replica of this availability group is the preferred place for backups', 1;

    DECLARE @is_mi BIT = CASE WHEN CONVERT(INT, SERVERPROPERTY('EngineEdition')) = 8 THEN 1 ELSE 0 END;

    -- Operator-configured destination (config-as-data, not a check value). Missing => fail safe.
    DECLARE @dest NVARCHAR (4000) =
        (SELECT config_value FROM adba.config WHERE config_key = N'backup_destination');
    WHILE RIGHT(@dest, 1) IN (N'\', N'/') SET @dest = LEFT(@dest, LEN(@dest) - 1);
    IF NULLIF(@dest, N'') IS NULL
        THROW 50013, 'run_backup: adba.config backup_destination not set; refusing to guess a path', 1;

    IF @backup_type = N'FULL' AND EXISTS
    (
        SELECT 1
        FROM msdb.dbo.backupset b
        JOIN sys.database_recovery_status r ON r.database_guid = b.database_guid
        WHERE r.database_id = DB_ID(@database_name)
          AND b.name = N'aDBA run_backup' AND b.type = 'D' AND ISNULL(b.is_damaged, 0) = 0
          AND b.backup_finish_date > DATEADD(HOUR, -1, GETDATE())
    )
    AND NOT EXISTS (SELECT 1 FROM adba.change_request cr
                    WHERE cr.action_code = N'run_backup' AND cr.state = N'implementing' AND cr.requested_by <> N'system'
                      AND JSON_VALUE(cr.params, N'$.database_name') = @database_name)
    BEGIN
        SET @result = (SELECT action = N'run_backup', [database] = @database_name, backup_type = @backup_type,
                              skipped = N'aDBA took a full backup within the last hour'
                       FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
        RETURN;
    END;

    DECLARE @needs_base BIT = 0;
    IF @backup_type = N'LOG'
    BEGIN
        IF @is_mi = 1
            THROW 50015, 'run_backup: log backups are managed by the platform on Azure SQL Managed Instance', 1;
        IF @recovery = N'SIMPLE'
            THROW 50015, 'run_backup: a SIMPLE recovery database has no log backups', 1;
        IF EXISTS (SELECT 1 FROM msdb.dbo.log_shipping_primary_databases WHERE primary_database = @database_name)
            THROW 50016, 'run_backup: database is a log-shipping primary; an extra log backup would break the secondary', 1;
        IF EXISTS (SELECT 1 FROM sys.database_recovery_status
                   WHERE database_id = DB_ID(@database_name) AND last_log_backup_lsn IS NULL)
            SET @needs_base = 1;
    END;

    ---------------------------------------------------------------------------
    -- Space check. Uncompressed size is used, so the estimate errs on the safe side.
    ---------------------------------------------------------------------------
    DECLARE @estimate_mb BIGINT = 0, @free_mb BIGINT = NULL, @min_free_mb BIGINT, @part_mb BIGINT, @sql NVARCHAR (MAX);

    IF @is_mi = 0
    BEGIN
        IF @backup_type = N'FULL' OR @needs_base = 1
        BEGIN
            SET @sql = N'SELECT @mb = SUM(allocated_extent_page_count) / 128 FROM '
                     + QUOTENAME(@database_name) + N'.sys.dm_db_file_space_usage;';
            EXEC sys.sp_executesql @sql, N'@mb bigint OUTPUT', @mb = @part_mb OUTPUT;
            SET @estimate_mb = @estimate_mb + ISNULL(@part_mb, 0);
        END;
        IF @backup_type = N'LOG'
        BEGIN
            SET @sql = N'SELECT @mb = used_log_space_in_bytes / 1048576 FROM '
                     + QUOTENAME(@database_name) + N'.sys.dm_db_log_space_usage;';
            EXEC sys.sp_executesql @sql, N'@mb bigint OUTPUT', @mb = @part_mb OUTPUT;
            SET @estimate_mb = @estimate_mb + ISNULL(@part_mb, 0);
        END;

        EXEC adba.usp_free_space_mb @folder = @dest, @free_mb = @free_mb OUTPUT;   -- NULL is recorded as unknown in @result

        SET @min_free_mb = ISNULL(TRY_CONVERT(BIGINT,
            (SELECT config_value FROM adba.config WHERE config_key = N'backup_min_free_mb')), 5120);

        IF @free_mb IS NOT NULL AND @free_mb - @estimate_mb < @min_free_mb
        BEGIN
            SET @msg = CONCAT(N'run_backup: not enough free space for ', @database_name, N'. Free ', @free_mb,
                              N' MB, backup up to ', @estimate_mb, N' MB, and ', @min_free_mb,
                              N' MB must stay free (adba.config backup_min_free_mb).');
            THROW 50014, @msg, 1;
        END;
    END;

    SET @result =
    (
        SELECT action       = N'run_backup',
               [database]   = @database_name,
               backup_type  = @backup_type,
               base_full    = @needs_base,
               estimate_mb  = @estimate_mb,
               free_mb      = @free_mb,
               platform_mi  = @is_mi
        FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
    );
    IF @plan_only = 1 RETURN;

    ---------------------------------------------------------------------------
    -- Take the backup(s).
    ---------------------------------------------------------------------------
    DECLARE @safe_name NVARCHAR (128) = TRANSLATE(@database_name, N'\/:*?"<>|', N'_________');
    DECLARE @stem NVARCHAR (4000) =
        CONCAT(@dest, CASE WHEN @is_mi = 1 THEN N'/' ELSE N'\' END, @safe_name, N'_',
               REPLACE(CONVERT(NVARCHAR (30), SYSUTCDATETIME(), 126), N':', N'-'));
    DECLARE @file NVARCHAR (4000), @since DATETIME = DATEADD(SECOND, -1, GETDATE());

    BEGIN TRY
    IF @is_mi = 1
    BEGIN
        SET @file = @stem + N'.bak';
        SET @sql = N'BACKUP DATABASE ' + QUOTENAME(@database_name)
                 + N' TO URL = @f WITH COPY_ONLY, CHECKSUM, NAME = N''aDBA run_backup'';';
        EXEC sys.sp_executesql @sql, N'@f nvarchar(4000)', @f = @file;
        RETURN;
    END;

    IF @backup_type = N'FULL' OR @needs_base = 1
    BEGIN
        SET @file = @stem + N'.bak';
        SET @sql = N'BACKUP DATABASE ' + QUOTENAME(@database_name) + N' TO DISK = @f WITH '
                 + CASE WHEN @needs_base = 1 THEN N'' ELSE N'COPY_ONLY, ' END
                 + N'CHECKSUM, INIT, NAME = N''aDBA run_backup'';';
        EXEC sys.sp_executesql @sql, N'@f nvarchar(4000)', @f = @file;
    END;

    IF @backup_type = N'LOG'
    BEGIN
        SET @file = @stem + N'.trn';
        SET @sql = N'BACKUP LOG ' + QUOTENAME(@database_name)
                 + N' TO DISK = @f WITH CHECKSUM, INIT, NAME = N''aDBA run_backup'';';
        EXEC sys.sp_executesql @sql, N'@f nvarchar(4000)', @f = @file;
    END;
    END TRY
    BEGIN CATCH
        -- A failed backup raises two errors and T-SQL sees only the last one, "BACKUP DATABASE is
        -- terminating abnormally". The first, with the cause, is in the SQL Server error log.
        -- It is found by the file's name alone, because Windows may write the folder differently.
        DECLARE @cause NVARCHAR (1000) = NULL, @name NVARCHAR (4000) = STUFF(@file, 1, LEN(@dest) + 1, N'');
        SET @msg = ERROR_MESSAGE();
        IF XACT_STATE() <> -1
        BEGIN TRY
            CREATE TABLE #log (log_date DATETIME, process_info NVARCHAR (100), line NVARCHAR (MAX));
            INSERT INTO #log EXEC sys.xp_readerrorlog 0, 1, @name, NULL, @since, NULL;
            SELECT TOP (1) @cause = LEFT(line, 1000) FROM #log
            ORDER BY CASE WHEN line LIKE N'%perating system error%' THEN 0 ELSE 1 END, log_date;
        END TRY
        BEGIN CATCH
            SET @cause = NULL;    -- the login may not read the log: report what we have
        END CATCH;
        SET @msg = LEFT(CONCAT(N'run_backup: ', ISNULL(@cause + N' ', N''), @msg), 2000);
        THROW 50026, @msg, 1;
    END CATCH;
END;
GO
