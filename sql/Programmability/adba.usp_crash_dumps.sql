-- =============================================================================
-- adba.usp_crash_dumps — find, and on request remove, SQL Server's own crash dumps.
-- =============================================================================
-- SQL Server writes a dump each time it crashes or hits a serious internal error. Nothing
-- removes them. On Linux a single one can be several GB, so a server that crashes now and then
-- fills its own disk. Used by the checks A3 (new dumps) and D4 (space used), and by the
-- remove_crash_dumps action, which always needs a person's approval.
--
-- WHAT COUNTS AS A DUMP: entries directly in the folder that holds the SQL Server error log,
-- named SQLDump<number>.mdmp/.txt/.log (one dump is up to three files) or
-- core.sqlservr.<date and time>.<process number>
-- (Linux: one dump is a folder ending .d plus a .json and a .txt file, or a bare file plus a
-- .log file). Nothing else is ever counted or removed.
--
-- WHAT @remove = 1 KEEPS: every dump written in the last @keep_days days, and the newest
-- @keep_newest dumps however old they are, so there is always something to send to Microsoft.
--
-- On Azure SQL Managed Instance the platform looks after dumps; every output is 0.
-- Needs VIEW SERVER STATE to look and sysadmin to remove.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_crash_dumps]
    @remove       BIT             = 0,
    @keep_days    INT             = 7,
    @keep_newest  INT             = 2,
    @recent_count INT             = NULL OUTPUT,   -- dumps written in the last 7 days
    @total_gb     DECIMAL (28, 5) = NULL OUTPUT,   -- space all dumps use
    @removable_gb DECIMAL (28, 5) = NULL OUTPUT,   -- space @remove = 1 would free
    @result       NVARCHAR (MAX)  = NULL OUTPUT    -- JSON summary of what was removed
AS
BEGIN
    SET NOCOUNT ON;

    SELECT @recent_count = 0, @total_gb = 0, @removable_gb = 0;
    IF CONVERT(INT, SERVERPROPERTY('EngineEdition')) NOT IN (1, 2, 3, 4) RETURN;
    IF ISNULL(@keep_days, -1) < 0 OR ISNULL(@keep_newest, 0) < 1
        THROW 50023, 'crash_dumps: keep_days must be 0 or more and keep_newest at least 1', 1;

    DECLARE @log NVARCHAR (260) = CONVERT(NVARCHAR (260), SERVERPROPERTY('ErrorLogFileName'));
    DECLARE @sep NCHAR (1) = CASE WHEN CHARINDEX(N'/', @log) > 0 THEN N'/' ELSE N'\' END;
    IF ISNULL(CHARINDEX(@sep, @log), 0) = 0 RETURN;   -- error log location unknown
    DECLARE @dir NVARCHAR (260) = LEFT(@log, LEN(@log) - CHARINDEX(@sep, REVERSE(@log)));

    CREATE TABLE #file (path NVARCHAR (512) NOT NULL, name NVARCHAR (260) NOT NULL, lvl INT NOT NULL,
                        bytes BIGINT NOT NULL, is_dir BIT NOT NULL, written DATETIME2 (0) NOT NULL);
    INSERT INTO #file (path, name, lvl, bytes, is_dir, written)
    EXEC sys.sp_executesql
        N'SELECT full_filesystem_path, file_or_directory_name, level, ISNULL(size_in_bytes, 0), is_directory, last_write_time
          FROM sys.dm_os_enumerate_filesystem(@dir, N''SQLDump*'')
          UNION ALL
          SELECT full_filesystem_path, file_or_directory_name, level, ISNULL(size_in_bytes, 0), is_directory, last_write_time
          FROM sys.dm_os_enumerate_filesystem(@dir, N''core.sqlservr*'');',
        N'@dir nvarchar(260)', @dir = @dir;

    -- The search also looks inside subfolders. Keep only what sits directly in the log folder.
    CREATE TABLE #dump (path NVARCHAR (512) NOT NULL, dump_name NVARCHAR (260) NOT NULL,
                        is_dir BIT NOT NULL, bytes BIGINT NOT NULL, written DATETIME2 (0) NOT NULL);
    INSERT INTO #dump (path, dump_name, is_dir, bytes, written)
    SELECT f.path,
           -- the parts of one dump share a name
           CASE WHEN f.name LIKE N'SQLDump%' THEN LEFT(f.name, CHARINDEX(N'.', f.name + N'.') - 1)
                WHEN f.name LIKE N'%.d' THEN LEFT(f.name, LEN(f.name) - 2)
                WHEN f.name LIKE N'%.json' THEN LEFT(f.name, LEN(f.name) - 5)
                WHEN f.name LIKE N'%.txt' OR f.name LIKE N'%.log' THEN LEFT(f.name, LEN(f.name) - 4)
                ELSE f.name END,
           f.is_dir, CASE WHEN f.is_dir = 1 THEN 0 ELSE f.bytes END, f.written
    FROM #file f
    WHERE f.path = CONCAT(@dir, @sep, f.name)
      AND ( (f.is_dir = 0 AND f.name LIKE N'SQLDump[0-9]%'
             AND (f.name LIKE N'%.mdmp' OR f.name LIKE N'%.txt' OR f.name LIKE N'%.log'))
            OR (@sep = N'/' AND f.name LIKE N'core.sqlservr.[0-9]%') );

    -- A real core dump's name holds only digits, _ and . after core.sqlservr. Anything else is a
    -- file somebody made, for example a bundle saved for a support case.
    DELETE FROM #dump WHERE dump_name LIKE N'core.sqlservr.%' AND STUFF(dump_name, 1, 14, N'') LIKE N'%[^0-9._]%';

    DECLARE @path NVARCHAR (512), @bytes BIGINT;
    DECLARE dirs CURSOR LOCAL STATIC FOR SELECT path FROM #dump WHERE is_dir = 1;
    OPEN dirs;
    FETCH NEXT FROM dirs INTO @path;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        EXEC sys.sp_executesql
            N'SELECT @b = SUM(size_in_bytes) FROM sys.dm_os_enumerate_filesystem(@p, N''*'') WHERE is_directory = 0;',
            N'@p nvarchar(512), @b bigint OUTPUT', @p = @path, @b = @bytes OUTPUT;
        UPDATE #dump SET bytes = ISNULL(@bytes, 0) WHERE path = @path;
        FETCH NEXT FROM dirs INTO @path;
    END;
    CLOSE dirs;
    DEALLOCATE dirs;

    SELECT @total_gb = ISNULL(SUM(bytes), 0) / 1073741824.0 FROM #dump;
    SELECT @recent_count = COUNT(*)
    FROM (SELECT dump_name FROM #dump GROUP BY dump_name
          HAVING MAX(written) > DATEADD(DAY, -7, SYSDATETIME())) r;

    CREATE TABLE #old (path NVARCHAR (512) NOT NULL, dump_name NVARCHAR (260) NOT NULL, bytes BIGINT NOT NULL, gone BIT NOT NULL DEFAULT (0));
    INSERT INTO #old (path, dump_name, bytes)
    SELECT d.path, d.dump_name, d.bytes
    FROM #dump d
    JOIN (SELECT dump_name, written = MAX(written), rn = ROW_NUMBER() OVER (ORDER BY MAX(written) DESC, dump_name DESC)
          FROM #dump GROUP BY dump_name) g ON g.dump_name = d.dump_name
    WHERE g.rn > @keep_newest AND g.written <= DATEADD(DAY, -@keep_days, SYSDATETIME());

    SELECT @removable_gb = ISNULL(SUM(bytes), 0) / 1073741824.0 FROM #old;
    IF @remove = 0 RETURN;

    DECLARE @there INT;
    DECLARE old CURSOR LOCAL STATIC FOR SELECT path FROM #old;
    OPEN old;
    FETCH NEXT FROM old INTO @path;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRY
            EXEC sys.sp_executesql N'EXEC master.sys.xp_delete_files @p;', N'@p nvarchar(512)', @p = @path;
        END TRY
        BEGIN CATCH
            PRINT CONCAT(N'crash_dumps: ', ERROR_MESSAGE());
        END CATCH;
        EXEC sys.sp_executesql
            N'SELECT @x = CASE WHEN file_exists = 1 OR file_is_a_directory = 1 THEN 1 ELSE 0 END FROM sys.dm_os_file_exists(@p);',
            N'@p nvarchar(512), @x int OUTPUT', @p = @path, @x = @there OUTPUT;
        IF @there = 0 UPDATE #old SET gone = 1 WHERE path = @path;
        FETCH NEXT FROM old INTO @path;
    END;
    CLOSE old;
    DEALLOCATE old;

    DECLARE @left INT = (SELECT COUNT(*) FROM #old WHERE gone = 0);
    SET @result =
    (
        SELECT action        = N'remove_crash_dumps',
               removed_dumps = (SELECT COUNT(DISTINCT dump_name) FROM #old WHERE gone = 1),
               freed_mb      = (SELECT ISNULL(SUM(bytes), 0) / 1048576 FROM #old WHERE gone = 1),
               kept_dumps    = (SELECT COUNT(DISTINCT d.dump_name) FROM #dump d
                                WHERE NOT EXISTS (SELECT 1 FROM #old o WHERE o.path = d.path)),
               not_removed   = @left
        FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
    );
    IF @left > 0
    BEGIN
        DECLARE @msg NVARCHAR (2048) = CONCAT(N'crash_dumps: ', @left, N' old dump file(s) could not be removed. ', @result);
        THROW 50023, @msg, 1;
    END;
END;
GO
