/*
  EndToEnd.aDBA.sql — cases that need real databases and real backups.

  BACKUP, CREATE DATABASE and ALTER DATABASE cannot run inside the transaction tSQLt wraps
  around a test, so these run as a plain script. Each failed expectation THROWs, and
  sqlcmd -b turns that into a failed run.

  DISPOSABLE INSTANCE ONLY: it creates and drops databases named aDBA_e2e_*, edits msdb
  backup dates for them, and adds and removes one msdb.dbo.suspect_pages row. It also creates and
  drops aDBA_restore_test.
*/
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
CREATE OR ALTER PROCEDURE #expect @ok BIT, @what NVARCHAR (400) AS
BEGIN
    DECLARE @m NVARCHAR (500) = CONCAT(N'FAILED: ', @what);
    IF ISNULL(@ok, 0) = 0 THROW 51000, @m, 1;
    PRINT CONCAT(N'ok: ', @what);
END;
GO
CREATE OR ALTER PROCEDURE #reset AS
BEGIN
    DECLARE @s NVARCHAR (MAX) = N'';
    SELECT @s += N'IF N''' + state_desc + N''' = N''OFFLINE'' ALTER DATABASE ' + QUOTENAME(name) + N' SET ONLINE;
        ALTER DATABASE ' + QUOTENAME(name) + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE ' + QUOTENAME(name) + N';'
    FROM sys.databases WHERE name LIKE N'aDBA[_]e2e[_]%';
    EXEC (@s);
    -- Remove the files and the msdb history too: B1/B2 match backups by database NAME, so a
    -- previous run's history would make a new database look backed up.
    SET @s = N'';
    SELECT @s += N'EXEC master.dbo.xp_delete_file 0, N''' + REPLACE(f.physical_device_name, N'''', N'''''') + N''';'
    FROM msdb.dbo.backupset b JOIN msdb.dbo.backupmediafamily f ON f.media_set_id = b.media_set_id
    CROSS APPLY sys.dm_os_file_exists(f.physical_device_name) e
    WHERE e.file_exists = 1 AND b.database_name LIKE N'aDBA[_]e2e[_]%';
    SELECT @s += N'EXEC msdb.dbo.sp_delete_database_backuphistory N''' + database_name + N''';'
    FROM (SELECT DISTINCT database_name FROM msdb.dbo.backupset WHERE database_name LIKE N'aDBA[_]e2e[_]%') h;
    EXEC (@s);
    DELETE FROM msdb.dbo.suspect_pages WHERE file_id = 999;
END;
GO
-- Evaluate one check now and return its status.
CREATE OR ALTER PROCEDURE #check @canon VARCHAR (8), @status VARCHAR (50) OUTPUT AS
BEGIN
    DECLARE @id BIGINT = (SELECT check_id FROM adba.check_meta WHERE canon_ref = @canon);
    WAITFOR DELAY '00:00:01.100';   -- the check log is keyed to the second
    UPDATE dbo.sqlwatch_config_check SET check_enabled = CASE WHEN check_id = @id THEN 1 ELSE 0 END;
    UPDATE dbo.sqlwatch_meta_check SET last_check_date = NULL WHERE check_id = @id;
    EXEC dbo.usp_sqlwatch_internal_process_checks;
    SELECT @status = last_check_status FROM dbo.sqlwatch_meta_check WHERE check_id = @id;
END;
GO
-- One detect -> dispatch -> execute cycle inside the seeded nightly window.
CREATE OR ALTER PROCEDURE #cycle AS
BEGIN
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:00:00';
    EXEC adba.usp_remediation_worker @max_items = 25, @at_local = '2026-06-29 03:00:00';
END;
GO
CREATE OR ALTER FUNCTION dbo.e2e_backups (@db SYSNAME, @type CHAR (1)) RETURNS INT AS
BEGIN
    RETURN (SELECT COUNT(*) FROM msdb.dbo.backupset b JOIN sys.database_recovery_status d
              ON d.database_guid = b.database_guid
            WHERE d.database_id = DB_ID(@db) AND b.type = @type);
END;
GO

EXEC #reset;
DECLARE @s VARCHAR (50), @n INT, @ok BIT, @r NVARCHAR (MAX), @err INT;
DECLARE @dir NVARCHAR (4000) = CONVERT(NVARCHAR (4000), SERVERPROPERTY('InstanceDefaultBackupPath'));
DELETE FROM adba.config WHERE config_key IN (N'backup_destination', N'remediation_mode');
INSERT INTO adba.config (config_key, config_value, data_type) VALUES (N'backup_destination', @dir, N'string');
UPDATE adba.config SET config_value = N'100' WHERE config_key = N'backup_min_free_mb';
DELETE FROM adba.remediation_audit WHERE action_code = N'run_backup';
-- Statuses from earlier job runs would start repairs that these cases do not expect.
UPDATE dbo.sqlwatch_meta_check SET last_check_status = NULL;

---------------------------------------------------------------- one fault raises an alert
CREATE DATABASE aDBA_e2e_offline;
ALTER DATABASE aDBA_e2e_offline SET OFFLINE;
EXEC #check 'A2', @s OUTPUT;
SET @ok = IIF(@s = 'CRITICAL', 1, 0);
EXEC #expect @ok, N'one offline database is CRITICAL (A2)';
EXEC #reset;

INSERT INTO msdb.dbo.suspect_pages (database_id, file_id, page_id, event_type, error_count, last_update_date)
VALUES (DB_ID(), 999, 1, 1, 1, GETDATE());
EXEC #check 'C2', @s OUTPUT;
SET @ok = IIF(@s = 'CRITICAL', 1, 0);
EXEC #expect @ok, N'one corrupt page is CRITICAL (C2)';
DELETE FROM msdb.dbo.suspect_pages WHERE file_id = 999;

---------------------------------------------------------------- B2 takes a log backup, once
-- Every other database is made SIMPLE or given a log chain by being out of scope here.
DECLARE @others INT = (SELECT COUNT(*) FROM sys.databases WHERE database_id > 4 AND name <> DB_NAME());
SET @ok = IIF(@others = 0, 1, 0);
EXEC #expect @ok, N'the instance holds no other user database (disposable instance)';
DECLARE @alter NVARCHAR (400) = N'ALTER DATABASE ' + QUOTENAME(DB_NAME()) + N' SET RECOVERY SIMPLE;';
EXEC (@alter);
EXEC #check 'B2', @s OUTPUT;
SET @ok = IIF(@s = 'OK', 1, 0);
EXEC #expect @ok, N'with no FULL recovery database there is nothing to alert on (B2)';
CREATE DATABASE aDBA_e2e_full;    ALTER DATABASE aDBA_e2e_full SET RECOVERY FULL;
CREATE DATABASE aDBA_e2e_simple;  ALTER DATABASE aDBA_e2e_simple SET RECOVERY SIMPLE;

EXEC #check 'B2', @s OUTPUT;
SET @ok = IIF(@s = 'CRITICAL', 1, 0);
EXEC #expect @ok, N'a FULL database without log backups is CRITICAL (B2)';
EXEC #cycle;
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_full', 'L') = 1 AND dbo.e2e_backups(N'aDBA_e2e_full', 'D') = 1, 1, 0);
EXEC #expect @ok, N'first run starts the log chain: one normal full, one log backup';
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_simple', 'D') = 0, 1, 0);
EXEC #expect @ok, N'the SIMPLE database is left alone';

-- The alert has not been re-evaluated yet, so it still says CRITICAL. More cycles must do
-- nothing, even with the look-back that normally suppresses repeats removed.
UPDATE adba.config SET config_value = N'0' WHERE config_key = N'remediation_reopen_after_minutes';
EXEC #cycle; EXEC #cycle; EXEC #cycle;
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_full', 'L') = 1 AND dbo.e2e_backups(N'aDBA_e2e_full', 'D') = 1
              AND dbo.e2e_backups(N'aDBA_e2e_simple', 'D') = 0, 1, 0);
EXEC #expect @ok, N'repeat cycles take no further backups';
EXEC #check 'B2', @s OUTPUT;
SET @ok = IIF(@s = 'OK', 1, 0);
EXEC #expect @ok, N'one run clears the log backup alert';

-- Once the chain exists, the next overdue log backup is a log backup only.
UPDATE msdb.dbo.backupset SET backup_start_date = DATEADD(HOUR, -5, backup_start_date), backup_finish_date = DATEADD(HOUR, -5, backup_finish_date)
WHERE database_name = N'aDBA_e2e_full' AND type = 'L';
EXEC #check 'B2', @s OUTPUT;
EXEC #cycle;
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_full', 'L') = 2 AND dbo.e2e_backups(N'aDBA_e2e_full', 'D') = 1, 1, 0);
EXEC #expect @ok, N'with a chain in place only a log backup is taken';

---------------------------------------------------------------- B1 takes a COPY_ONLY full
EXEC #check 'B1', @s OUTPUT;
SET @ok = IIF(@s = 'CRITICAL', 1, 0);
EXEC #expect @ok, N'a never-backed-up database is CRITICAL even when another has a backup (B1)';
EXEC #cycle; EXEC #cycle; EXEC #cycle; EXEC #cycle;
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_simple', 'D') = 1 AND dbo.e2e_backups(N'aDBA_e2e_full', 'D') = 1, 1, 0);
EXEC #expect @ok, N'B1 backs up each overdue database once and skips the current one';
SET @ok = IIF(EXISTS (SELECT 1 FROM msdb.dbo.backupset WHERE database_name = N'aDBA_e2e_simple' AND is_copy_only = 1), 1, 0);
EXEC #expect @ok, N'the B1 full is COPY_ONLY';
EXEC #check 'B1', @s OUTPUT;
SET @ok = IIF(@s = 'OK', 1, 0);
EXEC #expect @ok, N'the full backup alert clears';

---------------------------------------------------------------- refusals
EXEC adba.usp_run_backup N'aDBA_e2e_simple', N'FULL';
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_simple', 'D') = 1, 1, 0);
EXEC #expect @ok, N'a second full within the hour is skipped';
DECLARE @cid BIGINT;
EXEC adba.usp_change_raise @action_code = N'run_backup', @reason = N'before the upgrade', @requested_by = N'app:sam',
    @database_name = N'aDBA_e2e_simple', @backup_type = N'full', @run_now = 1, @change_id = @cid OUTPUT;
DECLARE @tok VARBINARY (32) = HASHBYTES('SHA2_256', CONVERT(NVARCHAR (36), NEWID())), @res NVARCHAR (24), @aid BIGINT;
UPDATE adba.approval SET token_hash = @tok WHERE approval_id = (SELECT approval_id FROM adba.change_request WHERE change_id = @cid);
EXEC adba.usp_approval_decide @token_hash = @tok, @decision = N'approve', @approver = N'app:kim', @result = @res OUTPUT, @approval_id = @aid OUTPUT;
EXEC adba.usp_remediation_worker @max_items = 25, @at_local = '2026-06-29 12:00:00';
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_simple', 'D') = 2
              AND EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @cid AND state = N'implemented'), 1, 0);
EXEC #expect @ok, N'a backup that a person asked for is taken all the same, and at once if they chose that';
UPDATE adba.config SET config_value = N'/no/such/folder/' WHERE config_key = N'backup_destination';
SET @r = N'';
BEGIN TRY EXEC adba.usp_run_backup N'aDBA_e2e_full', N'LOG'; END TRY BEGIN CATCH SET @r = ERROR_MESSAGE(); END CATCH;
UPDATE adba.config SET config_value = @dir WHERE config_key = N'backup_destination';
PRINT @r;
SET @ok = IIF(@r LIKE N'%perating system error%', 1, 0);
EXEC #expect @ok, N'a failed backup says why';
UPDATE msdb.dbo.backupset SET backup_start_date = DATEADD(HOUR, -2, backup_start_date), backup_finish_date = DATEADD(HOUR, -2, backup_finish_date)
WHERE database_name = N'aDBA_e2e_full' AND type = 'D';
UPDATE adba.config SET config_value = N'999999999' WHERE config_key = N'backup_min_free_mb';
SET @err = 0;
BEGIN TRY EXEC adba.usp_run_backup N'aDBA_e2e_full', N'FULL'; END TRY BEGIN CATCH SET @err = ERROR_NUMBER(); END CATCH;
SET @ok = IIF(@err = 50014 AND dbo.e2e_backups(N'aDBA_e2e_full', 'D') = 1, 1, 0);
EXEC #expect @ok, N'a backup that would not leave enough free space is refused';
UPDATE adba.config SET config_value = N'100' WHERE config_key = N'backup_min_free_mb';
SET @err = 0;
BEGIN TRY EXEC adba.usp_run_backup N'aDBA_e2e_simple', N'LOG'; END TRY BEGIN CATCH SET @err = ERROR_NUMBER(); END CATCH;
SET @ok = IIF(@err = 50015, 1, 0);
EXEC #expect @ok, N'a log backup of a SIMPLE database is refused';
BEGIN TRANSACTION;
INSERT INTO msdb.dbo.log_shipping_primary_databases
    (primary_id, primary_database, backup_directory, backup_share, backup_retention_period, backup_job_id, monitor_server, monitor_server_security_mode)
VALUES (NEWID(), N'aDBA_e2e_full', N'x', N'x', 1, NEWID(), N'x', 1);
SET @err = 0;
BEGIN TRY EXEC adba.usp_run_backup N'aDBA_e2e_full', N'LOG', 1; END TRY BEGIN CATCH SET @err = ERROR_NUMBER(); END CATCH;
ROLLBACK;
SET @ok = IIF(@err = 50016, 1, 0);
EXEC #expect @ok, N'a log backup of a log-shipping primary is refused';

---------------------------------------------------------------- clean-up
-- Five aDBA fulls and three logs, aged by editing msdb, plus one full from another tool.
CREATE DATABASE aDBA_e2e_clean; ALTER DATABASE aDBA_e2e_clean SET RECOVERY FULL;
CREATE TABLE #age (path NVARCHAR (260), days INT, keep BIT);
DECLARE @i INT = 0, @path NVARCHAR (260), @foreign NVARCHAR (4000) = @dir + N'\aDBA_e2e_clean_other_tool.bak';
BACKUP DATABASE aDBA_e2e_clean TO DISK = @foreign WITH INIT;
UPDATE msdb.dbo.backupset SET backup_start_date = DATEADD(DAY, -90, GETDATE()), backup_finish_date = DATEADD(DAY, -90, GETDATE())
WHERE database_name = N'aDBA_e2e_clean';
INSERT INTO #age VALUES (@foreign, 90, 1);

DECLARE @plan TABLE (i INT PRIMARY KEY, type NVARCHAR (4), days INT, keep BIT);
INSERT INTO @plan VALUES (1, N'FULL', 30, 0), (2, N'LOG', 25, 0), (3, N'FULL', 20, 0), (4, N'LOG', 15, 0),
                         (5, N'FULL', 10, 1), (6, N'LOG', 9, 1), (7, N'FULL', 2, 1);
WHILE @i < 7
BEGIN
    SET @i += 1;
    DECLARE @t NVARCHAR (4), @d INT, @k BIT;
    SELECT @t = type, @d = days, @k = keep FROM @plan WHERE i = @i;
    EXEC adba.usp_run_backup N'aDBA_e2e_clean', @t;
    DECLARE @set INT = (SELECT MAX(backup_set_id) FROM msdb.dbo.backupset WHERE database_name = N'aDBA_e2e_clean');
    UPDATE msdb.dbo.backupset SET backup_start_date = DATEADD(DAY, -@d, GETDATE()), backup_finish_date = DATEADD(DAY, -@d, GETDATE())
    WHERE backup_set_id = @set;
    INSERT INTO #age
    SELECT f.physical_device_name, @d, @k FROM msdb.dbo.backupset b JOIN msdb.dbo.backupmediafamily f ON f.media_set_id = b.media_set_id
    WHERE b.backup_set_id = @set;
END;

INSERT INTO adba.config (config_key, config_value, data_type) VALUES (N'remediation_mode', N'detect_only', N'string');
EXEC adba.usp_backup_cleanup;
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM #age a CROSS APPLY sys.dm_os_file_exists(a.path) e WHERE e.file_exists = 0), 1, 0);
EXEC #expect @ok, N'detect_only deletes nothing';
UPDATE adba.config SET config_value = N'auto_within_windows' WHERE config_key = N'remediation_mode';

EXEC adba.usp_backup_cleanup;
SELECT a.days, a.keep, e.file_exists FROM #age a CROSS APPLY sys.dm_os_file_exists(a.path) e ORDER BY a.days DESC;
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM #age a CROSS APPLY sys.dm_os_file_exists(a.path) e WHERE e.file_exists <> a.keep), 1, 0);
EXEC #expect @ok, N'clean-up removes only expired aDBA files, and keeps the full that covers the retention period';

-- With every aDBA backup past the cutoff, the newest good full must survive.
UPDATE b SET backup_start_date = DATEADD(DAY, -40, backup_start_date), backup_finish_date = DATEADD(DAY, -40, backup_finish_date)
FROM msdb.dbo.backupset b WHERE b.database_name = N'aDBA_e2e_clean' AND b.name = N'aDBA run_backup';
EXEC adba.usp_backup_cleanup;
SET @ok = IIF((SELECT MAX(CONVERT(INT, e.file_exists)) FROM #age a CROSS APPLY sys.dm_os_file_exists(a.path) e WHERE a.days = 2) = 1, 1, 0);
EXEC #expect @ok, N'the newest good full is never removed, however old it is';
EXEC #reset;
GO
----------------------------------------------------------------------------------------------
-- Staying healthy: work is done before the limit is passed, once, and what needs a person is asked for.
----------------------------------------------------------------------------------------------
DECLARE @s VARCHAR (50), @ok BIT, @err INT, @n INT, @before NVARCHAR (MAX), @after NVARCHAR (MAX), @r NVARCHAR (MAX), @gb DECIMAL (28, 5), @gb2 DECIMAL (28, 5);
DECLARE @b1 BIGINT = (SELECT check_id FROM adba.check_meta WHERE canon_ref = 'B1'), @c1 BIGINT = (SELECT check_id FROM adba.check_meta WHERE canon_ref = 'C1');
EXEC #reset;
UPDATE dbo.sqlwatch_meta_check SET last_check_status = NULL;
UPDATE adba.config SET config_value = N'60' WHERE config_key = N'remediation_reopen_after_minutes';
DELETE FROM adba.remediation_audit WHERE action_code IN (N'run_backup', N'run_checkdb');
DECLARE @self SYSNAME = DB_NAME();
EXEC adba.usp_run_backup @self, N'FULL';
CREATE DATABASE aDBA_e2e_ahead;  ALTER DATABASE aDBA_e2e_ahead SET RECOVERY SIMPLE;
CREATE DATABASE aDBA_e2e_theirs; ALTER DATABASE aDBA_e2e_theirs SET RECOVERY SIMPLE;
DECLARE @theirs NVARCHAR (4000) = CONVERT(NVARCHAR (4000), SERVERPROPERTY('InstanceDefaultBackupPath')) + N'/aDBA_e2e_theirs.bak';
BACKUP DATABASE aDBA_e2e_theirs TO DISK = @theirs WITH INIT;   -- the server's own backup job
CREATE DATABASE aDBA_e2e_recent; ALTER DATABASE aDBA_e2e_recent SET RECOVERY SIMPLE;
EXEC adba.usp_run_backup N'aDBA_e2e_ahead', N'FULL';
EXEC adba.usp_run_backup N'aDBA_e2e_recent', N'FULL';
UPDATE msdb.dbo.backupset SET backup_start_date = DATEADD(HOUR, -x.h, backup_start_date), backup_finish_date = DATEADD(HOUR, -x.h, backup_finish_date)
FROM msdb.dbo.backupset b JOIN (VALUES (N'aDBA_e2e_ahead', 23), (N'aDBA_e2e_theirs', 19), (N'aDBA_e2e_recent', 1)) x(db, h) ON x.db = b.database_name;
EXEC #check 'B1', @s OUTPUT;
SET @ok = IIF(@s = 'OK', 1, 0);
EXEC #expect @ok, N'a 23 hour old backup is still inside the 25 hour limit (B1)';
EXEC adba.usp_process_remediations @at_local = '2026-06-29 12:00:00';
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM adba.remediation_audit WHERE action_code = N'run_backup'), 1, 0);
EXEC #expect @ok, N'outside a window a healthy database is left alone';
EXEC #cycle; EXEC #cycle;
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_ahead', 'D') = 2 AND dbo.e2e_backups(N'aDBA_e2e_recent', 'D') = 1, 1, 0);
EXEC #expect @ok, N'a backup that would pass the limit before the next window is taken now, once; a recent one is not';
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_theirs', 'D') = 1, 1, 0);
EXEC #expect @ok, N'a healthy database that another job backs up is left to that job';
-- Backed up by hand in the evening: under half the limit, but too old before the next window.
DECLARE @evening INT = (SELECT CASE WHEN w.is_open = 1 THEN 11 ELSE 6 END FROM adba.ufn_window_resolve(DATEADD(HOUR, -6, SYSDATETIME()), NULL, N'instance') w);
UPDATE msdb.dbo.backupset SET backup_start_date = DATEADD(HOUR, 1 - @evening, backup_start_date), backup_finish_date = DATEADD(HOUR, 1 - @evening, backup_finish_date)
WHERE database_name = N'aDBA_e2e_recent';
EXEC #cycle; EXEC #cycle;
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_recent', 'D') = 2, 1, 0);
EXEC #expect @ok, N'an evening backup does not leave a gap before the next window';
-- The same evening, but the last backup is a copy that somebody took by hand before an upgrade.
DELETE FROM adba.remediation_audit WHERE action_code = N'run_backup';
UPDATE msdb.dbo.backupset SET backup_start_date = DATEADD(HOUR, -1 - @evening, backup_start_date), backup_finish_date = DATEADD(HOUR, -1 - @evening, backup_finish_date)
WHERE database_name = N'aDBA_e2e_recent';
DECLARE @copy NVARCHAR (4000) = CONVERT(NVARCHAR (4000), SERVERPROPERTY('InstanceDefaultBackupPath')) + N'/aDBA_e2e_copy.bak';
BACKUP DATABASE aDBA_e2e_recent TO DISK = @copy WITH INIT, COPY_ONLY;
UPDATE msdb.dbo.backupset SET backup_start_date = DATEADD(HOUR, -@evening, backup_start_date), backup_finish_date = DATEADD(HOUR, -@evening, backup_finish_date)
WHERE database_name = N'aDBA_e2e_recent' AND ISNULL(name, N'') <> N'aDBA run_backup';
EXEC #cycle; EXEC #cycle;
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_recent', 'D') = 4, 1, 0);
EXEC #expect @ok, N'a copy-only backup by hand does not stop the nightly backup';
ALTER DATABASE aDBA_e2e_theirs SET READ_ONLY;

-- Asked for just before the window opens, and put off: it must run when the window opens.
UPDATE msdb.dbo.backupset SET backup_start_date = DATEADD(HOUR, -30, backup_start_date), backup_finish_date = DATEADD(HOUR, -30, backup_finish_date)
WHERE database_name = N'aDBA_e2e_ahead';
DELETE FROM adba.remediation_audit WHERE action_code = N'run_backup';
EXEC #check 'B1', @s OUTPUT;
-- Deferrals are stamped with the real time, so the real window is closed for this case.
UPDATE adba.maintenance_window SET days_of_week = POWER(2, DATEPART(WEEKDAY, DATEADD(DAY, 2, SYSDATETIME())) - 1) WHERE name = N'Default nightly';
EXEC adba.usp_process_remediations;
SET @ok = IIF(@s <> 'OK' AND (SELECT COUNT(*) FROM adba.remediation_audit WHERE action_code = N'run_backup' AND outcome = N'deferred') = 1, 1, 0);
EXEC #expect @ok, N'an overdue backup is put off while no window is open';
EXEC adba.usp_process_remediations;
SET @ok = IIF((SELECT COUNT(*) FROM adba.remediation_audit WHERE action_code = N'run_backup' AND outcome = N'deferred') = 1, 1, 0);
EXEC #expect @ok, N'it is not put off again at every run';
DECLARE @open DATETIME2 (0) = (SELECT DATEADD(MINUTE, DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME()) + 60, next_open_utc)
                               FROM adba.ufn_window_resolve(SYSDATETIME(), NULL, N'instance'));
EXEC adba.usp_process_remediations @at_local = @open;
EXEC adba.usp_remediation_worker @at_local = @open;
SET @ok = IIF(dbo.e2e_backups(N'aDBA_e2e_ahead', 'D') = 3, 1, 0);
EXEC #expect @ok, N'and it runs as soon as the window opens';
UPDATE adba.maintenance_window SET days_of_week = 127 WHERE name = N'Default nightly';

-- CHECKDB: the check result stays as it was all night, but each database is checked once.
UPDATE dbo.sqlwatch_meta_check SET last_check_status = NULL;
UPDATE dbo.sqlwatch_meta_check SET last_check_status = 'WARNING', last_check_value = 8 WHERE check_id = @c1;
UPDATE dbo.sqlwatch_config_check SET check_enabled = 1;   -- #check left only one on, and a check that is off is not acted on
UPDATE adba.config SET config_value = N'0' WHERE config_key = N'remediation_reopen_after_minutes';
EXEC #cycle; EXEC #cycle; EXEC #cycle; EXEC #cycle; EXEC #cycle; EXEC #cycle;
SELECT @n = COUNT(*) FROM adba.remediation_audit WHERE action_code = N'run_checkdb' AND after_snapshot IS NOT NULL AND outcome = N'success';
SET @ok = IIF(@n = 4 AND NOT EXISTS (SELECT 1 FROM sys.databases WHERE database_id > 4 AND is_read_only = 0
                                     AND CONVERT(DATETIME, DATABASEPROPERTYEX(name, 'LastGoodCheckDbTime')) < DATEADD(DAY, -1, GETDATE())), 1, 0);
EXEC #expect @ok, N'every overdue database gets one CHECKDB, and none is repeated, even a read-only one';
UPDATE adba.config SET config_value = N'60' WHERE config_key = N'remediation_reopen_after_minutes';
UPDATE dbo.sqlwatch_meta_check SET last_check_status = NULL;

---------------------------------------------------------------- failed jobs
DECLARE @job SYSNAME, @jid UNIQUEIDENTIFIER;
DECLARE jobs CURSOR LOCAL STATIC FOR SELECT v FROM (VALUES (N'aDBA_e2e load'), (N'aDBA_e2e named'), (N'aDBA - e2e own')) x(v);
OPEN jobs;
FETCH NEXT FROM jobs INTO @job;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @job) EXEC msdb.dbo.sp_delete_job @job_name = @job;
    SET @jid = NULL;
    EXEC msdb.dbo.sp_add_job @job_name = @job, @job_id = @jid OUTPUT;
    INSERT INTO msdb.dbo.sysjobhistory (job_id, step_id, step_name, sql_message_id, sql_severity, message, run_status, run_date, run_time,
                                        run_duration, operator_id_emailed, operator_id_netsent, operator_id_paged, retries_attempted, server)
    VALUES (@jid, 0, N'(Job outcome)', 0, 0, N'e2e', 0, CONVERT(INT, CONVERT(CHAR (8), GETDATE(), 112)), CONVERT(INT, REPLACE(CONVERT(CHAR (8), GETDATE(), 108), ':', '')), 0, 0, 0, 0, 0, @@SERVERNAME);
    FETCH NEXT FROM jobs INTO @job;
END;
CLOSE jobs; DEALLOCATE jobs;
UPDATE adba.config SET config_value = N'other job; aDBA_e2e named' WHERE config_key = N'retry_job_names';
UPDATE adba.config SET config_value = N'0' WHERE config_key = N'remediation_reopen_after_minutes';
DELETE FROM adba.remediation_audit WHERE action_code = N'retry_job';
EXEC #check 'G1', @s OUTPUT;
EXEC adba.usp_process_remediations; EXEC adba.usp_process_remediations; EXEC adba.usp_process_remediations; EXEC adba.usp_process_remediations;
SELECT @r = STRING_AGG(trigger_ref, N', ') WITHIN GROUP (ORDER BY trigger_ref) FROM adba.remediation_audit WHERE action_code = N'retry_job' AND trigger_ref LIKE N'%e2e%';
SET @ok = IIF(@s <> 'OK' AND @r = N'chk:G1:aDBA - e2e own, chk:G1:aDBA_e2e named', 1, 0);
EXEC #expect @ok, N'only aDBA''s own jobs and named jobs are retried, once each; a data load is left alone';
INSERT INTO msdb.dbo.sysjobhistory (job_id, step_id, step_name, sql_message_id, sql_severity, message, run_status, run_date, run_time,
                                    run_duration, operator_id_emailed, operator_id_netsent, operator_id_paged, retries_attempted, server)
SELECT job_id, 0, N'(Job outcome)', 0, 0, N'e2e', 1, CONVERT(INT, CONVERT(CHAR (8), GETDATE(), 112)), CONVERT(INT, REPLACE(CONVERT(CHAR (8), GETDATE(), 108), ':', '')), 0, 0, 0, 0, 0, @@SERVERNAME
FROM msdb.dbo.sysjobs WHERE name LIKE N'aDBA[_]e2e %' OR name = N'aDBA - e2e own';
EXEC #check 'G1', @s OUTPUT;
SET @ok = IIF(@s = 'OK', 1, 0);
EXEC #expect @ok, N'the job alert clears once the jobs have run without failing';
EXEC msdb.dbo.sp_delete_job @job_name = N'aDBA_e2e load'; EXEC msdb.dbo.sp_delete_job @job_name = N'aDBA_e2e named'; EXEC msdb.dbo.sp_delete_job @job_name = N'aDBA - e2e own';
DELETE FROM dbo.sqlwatch_meta_action_queue;
UPDATE adba.config SET config_value = N'' WHERE config_key = N'retry_job_names';
UPDATE adba.config SET config_value = N'60' WHERE config_key = N'remediation_reopen_after_minutes';
UPDATE dbo.sqlwatch_meta_check SET last_check_status = NULL;

---------------------------------------------------------------- H1 asks, then fixes
DECLARE @adv INT, @dop INT, @ctp INT, @remote INT;
SELECT @adv = MAX(IIF(name = N'show advanced options', CONVERT(INT, value_in_use), 0)), @dop = MAX(IIF(name = N'max degree of parallelism', CONVERT(INT, value_in_use), 0)),
       @ctp = MAX(IIF(name = N'cost threshold for parallelism', CONVERT(INT, value_in_use), 0)), @remote = MAX(IIF(name = N'remote login timeout (s)', CONVERT(INT, value_in_use), 0))
FROM sys.configurations;
EXEC sys.sp_configure N'show advanced options', 1; RECONFIGURE;
EXEC sys.sp_configure N'max degree of parallelism', 0; EXEC sys.sp_configure N'cost threshold for parallelism', 5; RECONFIGURE;
EXEC sys.sp_configure N'show advanced options', 0; RECONFIGURE;
ALTER DATABASE aDBA_e2e_ahead SET AUTO_SHRINK ON;
ALTER DATABASE aDBA_e2e_recent SET PAGE_VERIFY NONE;
EXEC #check 'H1', @s OUTPUT;
SET @ok = IIF(@s = 'CRITICAL', 1, 0);
EXEC #expect @ok, N'four settings away from best practice raise H1';
DELETE FROM adba.approval WHERE action_code = N'fix_config_drift';
EXEC #cycle; EXEC #cycle;
SET @ok = IIF((SELECT COUNT(*) FROM adba.approval WHERE action_code = N'fix_config_drift' AND status = N'pending') = 1
              AND EXISTS (SELECT 1 FROM sys.configurations WHERE name = N'max degree of parallelism' AND CONVERT(INT, value_in_use) = 0), 1, 0);
EXEC #expect @ok, N'H1 asks once for approval and changes nothing by itself';
UPDATE adba.approval SET expires_utc = DATEADD(MINUTE, -1, SYSUTCDATETIME()) WHERE action_code = N'fix_config_drift';
EXEC #cycle;
SET @ok = IIF((SELECT COUNT(*) FROM adba.approval WHERE action_code = N'fix_config_drift' AND status = N'expired') = 1
              AND (SELECT COUNT(*) FROM adba.approval WHERE action_code = N'fix_config_drift' AND status = N'pending') = 1, 1, 0);
EXEC #expect @ok, N'a request nobody answered expires and is raised again';

EXEC adba.usp_fix_config_drift @plan_only = 1, @before = @before OUTPUT, @after = @after OUTPUT;
SET @ok = IIF((SELECT COUNT(*) FROM OPENJSON(@before)) = 4 AND EXISTS (SELECT 1 FROM sys.configurations WHERE name = N'cost threshold for parallelism' AND CONVERT(INT, value_in_use) = 5), 1, 0);
EXEC #expect @ok, N'the plan lists the four settings and changes none';
EXEC sys.sp_configure N'remote login timeout (s)', 77;   -- pending: not applied yet
SET @err = 0;
BEGIN TRY EXEC adba.usp_fix_config_drift; END TRY BEGIN CATCH SET @err = ERROR_NUMBER(); END CATCH;
SET @ok = IIF(@err = 50024 AND EXISTS (SELECT 1 FROM sys.databases WHERE name = N'aDBA_e2e_ahead' AND is_auto_shrink_on = 1), 1, 0);
EXEC #expect @ok, N'somebody else''s unapplied server setting is never applied by this fix';
EXEC sys.sp_configure N'remote login timeout (s)', @remote; RECONFIGURE;

-- One database that cannot be changed: the rest are, the old values are kept, the action fails.
CREATE DATABASE aDBA_e2e_stuck;
ALTER DATABASE aDBA_e2e_stuck SET AUTO_SHRINK ON;
EXEC (N'CREATE TRIGGER e2e_stuck ON ALL SERVER FOR ALTER_DATABASE AS IF EVENTDATA().value(''(/EVENT_INSTANCE/DatabaseName)[1]'', ''sysname'') = N''aDBA_e2e_stuck'' THROW 51001, ''e2e'', 1;');
DELETE FROM adba.remediation_audit WHERE action_code = N'fix_config_drift' AND error_text LIKE N'partly%';
DECLARE @drift NVARCHAR (MAX);
SET @err = 0;
BEGIN TRY EXEC adba.usp_fix_config_drift; END TRY BEGIN CATCH SELECT @err = ERROR_NUMBER(), @drift = ERROR_MESSAGE(); END CATCH;
DROP TRIGGER e2e_stuck ON ALL SERVER;
PRINT CONCAT(@err, N' ', @drift);
SET @ok = IIF(@err = 50024 AND @drift LIKE N'%aDBA_e2e_stuck AUTO_SHRINK%' AND @drift NOT LIKE N'%aDBA_e2e_recent%'
              AND EXISTS (SELECT 1 FROM sys.databases WHERE name = N'aDBA_e2e_recent' AND page_verify_option_desc = N'CHECKSUM')
              AND EXISTS (SELECT 1 FROM adba.remediation_audit WHERE action_code = N'fix_config_drift' AND error_text LIKE N'partly%'
                          AND before_snapshot LIKE N'%NONE%' AND before_snapshot NOT LIKE N'%aDBA_e2e_stuck%'), 1, 0);
EXEC #expect @ok, N'a setting that cannot be changed is named, the others are changed and their old values kept';
DROP DATABASE aDBA_e2e_stuck;
ALTER DATABASE aDBA_e2e_ahead SET AUTO_SHRINK ON;
ALTER DATABASE aDBA_e2e_recent SET PAGE_VERIFY NONE;
EXEC sys.sp_configure N'show advanced options', 1; RECONFIGURE;
EXEC sys.sp_configure N'max degree of parallelism', 0; EXEC sys.sp_configure N'cost threshold for parallelism', 5; RECONFIGURE;
EXEC sys.sp_configure N'show advanced options', 0; RECONFIGURE;

DECLARE @h VARBINARY (32) = HASHBYTES('SHA2_256', N'e2e-drift'), @res NVARCHAR (24), @apid BIGINT;
UPDATE adba.approval SET token_hash = @h WHERE action_code = N'fix_config_drift' AND status = N'pending';
EXEC adba.usp_approval_decide @h, N'approve', N'e2e', @res OUTPUT, @apid OUTPUT;
EXEC adba.usp_remediation_worker @at_local = '2026-06-29 03:00:00';
EXEC adba.usp_process_remediations;
SET @ok = IIF((SELECT last_check_date FROM dbo.sqlwatch_meta_check WHERE check_id = (SELECT check_id FROM adba.check_meta WHERE canon_ref = 'H1')) IS NULL, 1, 0);
EXEC #expect @ok, N'a finished fix makes its check due again at once';
EXEC #check 'H1', @s OUTPUT;
SET @ok = IIF(@s = 'OK' AND EXISTS (SELECT 1 FROM adba.remediation_audit WHERE action_code = N'fix_config_drift' AND outcome = N'success'
                                    AND before_snapshot LIKE N'%AUTO_SHRINK%' AND after_snapshot LIKE N'%CHECKSUM%')
              AND EXISTS (SELECT 1 FROM sys.configurations WHERE name = N'show advanced options' AND CONVERT(INT, value_in_use) = 0), 1, 0);
EXEC #expect @ok, N'once approved it is applied, the old values are recorded, and H1 clears';
UPDATE dbo.sqlwatch_meta_check SET last_check_status = 'WARNING' WHERE check_id IN (SELECT check_id FROM adba.check_meta WHERE canon_ref IN ('H1', 'D4'));
DELETE FROM adba.remediation_audit WHERE action_code = N'fix_config_drift';
DELETE FROM adba.approval WHERE action_code IN (N'fix_config_drift', N'remove_crash_dumps');
EXEC #cycle;
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM adba.approval WHERE action_code IN (N'fix_config_drift', N'remove_crash_dumps')), 1, 0);
EXEC #expect @ok, N'nobody is asked to approve a fix that has nothing to do';
EXEC sys.sp_configure N'show advanced options', 1; RECONFIGURE;
EXEC sys.sp_configure N'max degree of parallelism', @dop; EXEC sys.sp_configure N'cost threshold for parallelism', @ctp; RECONFIGURE;
EXEC sys.sp_configure N'show advanced options', @adv; RECONFIGURE;

---------------------------------------------------------------- crash dumps
-- A small backup stands in for a dump: only the name and place decide what counts.
DECLARE @log NVARCHAR (260) = CONVERT(NVARCHAR (260), SERVERPROPERTY('ErrorLogFileName')), @f NVARCHAR (400), @i INT = 0;
DECLARE @logdir NVARCHAR (260) = LEFT(@log, LEN(@log) - CHARINDEX(IIF(@log LIKE N'%/%', N'/', N'\'), REVERSE(@log)) + 1);
EXEC adba.usp_crash_dumps @recent_count = @n OUTPUT, @total_gb = @gb OUTPUT;
WHILE @i < 3
BEGIN
    SET @i += 1;
    SET @f = CONCAT(@logdir, N'SQLDump900', @i, N'.mdmp');
    BACKUP DATABASE aDBA_e2e_recent TO DISK = @f WITH INIT, COPY_ONLY;
    SET @f = CONCAT(@logdir, N'SQLDump900', @i, N'.txt');   -- one dump has several files
    BACKUP DATABASE aDBA_e2e_recent TO DISK = @f WITH INIT, COPY_ONLY;
    WAITFOR DELAY '00:00:01.100';
END;
SET @f = @logdir + N'SQLDump_notes.bak';
BACKUP DATABASE aDBA_e2e_recent TO DISK = @f WITH INIT, COPY_ONLY;
DECLARE @n2 INT;
EXEC adba.usp_crash_dumps @recent_count = @n2 OUTPUT, @total_gb = @gb2 OUTPUT;
SET @ok = IIF(@n2 = @n + 3 AND @gb2 > @gb, 1, 0);
EXEC #expect @ok, N'new crash dumps are counted, and a file with a similar name is not';
EXEC #check 'A3', @s OUTPUT;
SET @ok = IIF(@s = 'CRITICAL', 1, 0);
EXEC #expect @ok, N'three crash dumps in a week are CRITICAL (A3)';
EXEC adba.usp_crash_dumps @remove = 1, @recent_count = @n OUTPUT, @result = @r OUTPUT;
SET @ok = IIF((SELECT file_exists FROM sys.dm_os_file_exists(@logdir + N'SQLDump9001.mdmp')) = 1, 1, 0);
EXEC #expect @ok, N'the clean-up never removes a dump from the last week';
EXEC adba.usp_crash_dumps @remove = 1, @keep_days = 0, @keep_newest = 2, @result = @r OUTPUT;
PRINT @r;
SELECT @ok = IIF((SELECT file_exists FROM sys.dm_os_file_exists(@logdir + N'SQLDump9001.mdmp')) = 0
             AND (SELECT file_exists FROM sys.dm_os_file_exists(@logdir + N'SQLDump9002.mdmp')) = 1
             AND (SELECT file_exists FROM sys.dm_os_file_exists(@logdir + N'SQLDump9003.mdmp')) = 1
             AND (SELECT file_exists FROM sys.dm_os_file_exists(@f)) = 1
             AND (SELECT file_exists FROM sys.dm_os_file_exists(@log)) = 1, 1, 0);
EXEC #expect @ok, N'the clean-up removes the oldest dump, keeps the newest two, and touches nothing else';
SET @f = @logdir + N'SQLDump9002.*'; EXEC master.sys.xp_delete_files @f;
SET @f = @logdir + N'SQLDump9003.*'; EXEC master.sys.xp_delete_files @f;
EXEC adba.usp_crash_dumps @recent_count = @n OUTPUT;
SET @i = 0;
WHILE @i < 2 AND @log LIKE N'%/%'   -- Linux: the parts of one crash also count as one dump
BEGIN
    SET @i += 1;
    SET @f = @logdir + N'core.sqlservr.01_01_2026_00_00_00.99' + IIF(@i = 1, N'.json', N'.txt');
    BACKUP DATABASE aDBA_e2e_recent TO DISK = @f WITH INIT, COPY_ONLY;
END;
SET @f = @logdir + N'core.sqlservr.support-case.bak';
BACKUP DATABASE aDBA_e2e_recent TO DISK = @f WITH INIT, COPY_ONLY;
EXEC adba.usp_crash_dumps @recent_count = @n2 OUTPUT;
SET @ok = IIF(@n2 = @n + IIF(@log LIKE N'%/%', 1, 0), 1, 0);
EXEC #expect @ok, N'the files of one crash count as one dump, and a support bundle is not a dump';
EXEC master.sys.xp_delete_files @f;
IF @log LIKE N'%/%'
BEGIN
    SET @f = @logdir + N'core.sqlservr.01_01_2026_00_00_00.99.*'; EXEC master.sys.xp_delete_files @f;
END;
SET @f = @logdir + N'SQLDump_notes.bak'; EXEC master.sys.xp_delete_files @f;
UPDATE dbo.sqlwatch_meta_check SET last_check_status = NULL;
DELETE FROM adba.approval WHERE action_code = N'fix_config_drift';
DELETE FROM dbo.sqlwatch_meta_action_queue;
EXEC #reset;
GO
----------------------------------------------------------------------------------------------
-- Baselines: every metric collects, a young or steady baseline is silent, a real change alerts.
----------------------------------------------------------------------------------------------
DECLARE @ok BIT, @out DECIMAL (28, 5), @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')), @names NVARCHAR (MAX);
EXEC #reset;
CREATE DATABASE aDBA_e2e_a;
CREATE DATABASE aDBA_e2e_b;
DELETE FROM adba.metric_sample; DELETE FROM adba.metric_baseline;
EXEC adba.usp_metadata_refresh;
EXEC dbo.usp_sqlwatch_logger_performance;
CHECKPOINT; DBCC DROPCLEANBUFFERS WITH NO_INFOMSGS;
DECLARE @x BIGINT = (SELECT COUNT_BIG(*) FROM msdb.sys.all_columns);
EXEC adba.usp_collect_metric_samples @force = 1;
WAITFOR DELAY '00:00:03';
EXEC dbo.usp_sqlwatch_logger_performance;
EXEC adba.usp_collect_metric_samples @force = 1;

SELECT @names = STRING_AGG(metric_key, N', ') FROM adba.baseline_metric bm
WHERE NOT EXISTS (SELECT 1 FROM adba.metric_sample s WHERE s.metric_key = bm.metric_key AND s.sample_value IS NOT NULL);
IF @names IS NOT NULL PRINT CONCAT(N'without a sample: ', @names);
SET @ok = IIF(@names IS NULL AND (SELECT COUNT(*) FROM adba.baseline_metric WHERE enabled = 1) = 13, 1, 0);
EXEC #expect @ok, N'all 13 baselines receive data';

EXEC adba.usp_baseline_refresh;
SET @ok = IIF((SELECT COUNT(DISTINCT metric_key) FROM adba.metric_baseline) = 13, 1, 0);
EXEC #expect @ok, N'the refresh builds all 13 baselines';
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM adba.baseline_metric m CROSS APPLY adba.ufn_metric_limits(m.metric_key, N'aDBA_e2e_a') l
                          WHERE m.is_pinned = 0 AND m.static_until_mature = 0), 1, 0);
EXEC #expect @ok, N'a young baseline sets no threshold';

-- 28 days of history around today's values. Waits and query times get a high level instead,
-- because this script itself disturbs them.
;WITH cur AS (SELECT metric_key, database_name, v = CASE metric_key WHEN N'wait_rate_pagelatch_ms' THEN 100000 WHEN N'proc_avg_duration_us' THEN 6E8
                                                                    ELSE MAX(sample_value) END
              FROM adba.metric_sample WHERE sample_value IS NOT NULL GROUP BY metric_key, database_name),
      n AS (SELECT TOP (4032) i = ROW_NUMBER() OVER (ORDER BY (SELECT 1)) FROM sys.all_columns a CROSS JOIN sys.all_columns b)
INSERT INTO adba.metric_sample (metric_key, sql_instance, database_name, snapshot_time, sample_value)
SELECT c.metric_key, @inst, c.database_name, DATEADD(MINUTE, -10 * n.i, SYSUTCDATETIME()), c.v * (1 + (n.i % 7 - 3) * 0.02)
FROM cur c CROSS JOIN n;
-- Two databases with a different normal, and one metric that never moves.
UPDATE adba.metric_sample SET sample_value = CASE database_name WHEN N'aDBA_e2e_a' THEN 85 ELSE 5 END
WHERE metric_key = N'index_frag_pct' AND database_name LIKE N'aDBA[_]e2e[_]%';
UPDATE adba.metric_sample SET sample_value = 99.9 WHERE metric_key = N'missing_index_impact';
EXEC adba.usp_baseline_refresh;

SET @ok = IIF((SELECT COUNT(*) FROM adba.baseline_metric m CROSS APPLY adba.ufn_metric_limits(m.metric_key, CASE m.is_per_database WHEN 1 THEN N'aDBA_e2e_a' ELSE N'' END) l
               WHERE l.threshold_source <> N'static') >= 12, 1, 0);
EXEC #expect @ok, N'mature baselines set thresholds';

-- PLE and disk space are left out: a test instance has usually just started, so its PLE can
-- really be low, and the machine it runs on can really be short of disk.
UPDATE dbo.sqlwatch_config_check SET check_enabled = 0;
UPDATE c SET check_enabled = 1 FROM dbo.sqlwatch_config_check c
WHERE EXISTS (SELECT 1 FROM adba.check_meta m WHERE m.is_adaptive = 1 AND m.canon_ref NOT IN ('E3', 'D2')
              AND (m.check_id = c.check_id OR m.check_template_id = c.check_template_id));
UPDATE dbo.sqlwatch_meta_check SET last_check_date = NULL;
WAITFOR DELAY '00:00:01.100';
EXEC dbo.usp_sqlwatch_internal_process_checks;
SELECT @names = STRING_AGG(CONCAT(m.check_name, N'=', m.last_check_status), N', ')
FROM dbo.sqlwatch_meta_check m JOIN dbo.sqlwatch_config_check c ON c.check_id = m.check_id
WHERE c.check_enabled = 1 AND ISNULL(m.last_check_status, 'NONE') <> 'OK';
IF @names IS NOT NULL PRINT @names;
SET @ok = IIF(@names IS NULL, 1, 0);
EXEC #expect @ok, N'normal activity against mature baselines raises nothing';

EXEC adba.usp_metric_check N'missing_index_impact', N'', 60, @out OUTPUT;
SET @ok = IIF(@out = 0, 1, 0);
EXEC #expect @ok, N'a metric that never moves is not a breach of itself';

INSERT INTO adba.metric_sample (metric_key, sql_instance, database_name, snapshot_time, sample_value)
VALUES (N'index_frag_pct', @inst, N'aDBA_e2e_a', DATEADD(MINUTE, 1, SYSUTCDATETIME()), 85), (N'index_frag_pct', @inst, N'aDBA_e2e_b', DATEADD(MINUTE, 1, SYSUTCDATETIME()), 85),
       (N'deadlock_rate', @inst, N'', DATEADD(MINUTE, 1, SYSUTCDATETIME()), 50);
EXEC adba.usp_metric_check N'index_frag_pct', N'aDBA_e2e_a', 60, @out OUTPUT;
SET @ok = IIF(@out = 0, 1, 0);
EXEC #expect @ok, N'85% fragmentation is normal for the database that is always there';
EXEC adba.usp_metric_check N'index_frag_pct', N'aDBA_e2e_b', 60, @out OUTPUT;
SET @ok = IIF(@out = 1, 1, 0);
EXEC #expect @ok, N'and critical for the database that is normally at 5%';
DECLARE @st VARCHAR (50);
EXEC #check 'F2', @st OUTPUT;
SET @ok = IIF(@st = 'CRITICAL', 1, 0);
EXEC #expect @ok, N'a burst of deadlocks is CRITICAL (F2)';

----------------------------------------------------------------------------------------------
-- Alert delivery (the sender itself is covered by Invoke-SenderTest.ps1).
----------------------------------------------------------------------------------------------
DELETE FROM adba.outbound_message; DELETE FROM dbo.sqlwatch_meta_action_queue;
UPDATE adba.baseline_metric SET pinned_warn = 100, pinned_crit = 100 WHERE metric_key = N'db_free_space_pct';
UPDATE c SET check_enabled = CASE WHEN c.base_object_name LIKE N'aDBA[_]e2e[_]%' AND m.canon_ref = 'D1' THEN 1 ELSE 0 END
FROM dbo.sqlwatch_config_check c LEFT JOIN adba.check_meta m ON m.check_template_id = c.check_template_id;
UPDATE dbo.sqlwatch_meta_check SET last_check_date = NULL;
WAITFOR DELAY '00:00:01.100';
EXEC dbo.usp_sqlwatch_internal_process_checks;
EXEC adba.usp_process_alerts;
EXEC adba.usp_process_notifications;
SET @ok = IIF((SELECT COUNT(*) FROM adba.outbound_message WHERE channel = N'EMAIL' AND canon_ref = 'D1' AND subject LIKE N'%aDBA[_]e2e[_][ab]%') = 2, 1, 0);
EXEC #expect @ok, N'two databases short of space give two alerts, each naming its database';
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM adba.outbound_message WHERE approval_id IS NULL AND rendered_payload LIKE N'%{{%_URL}}%'), 1, 0);
EXEC #expect @ok, N'an alert without an approval carries no unfilled link';
UPDATE adba.baseline_metric SET pinned_warn = 20, pinned_crit = 10 WHERE metric_key = N'db_free_space_pct';

DELETE FROM adba.outbound_message; DELETE FROM dbo.sqlwatch_meta_action_queue;
INSERT INTO adba.outbound_message (sql_instance, channel, severity, escalation_tier, canon_ref, dedup_key, subject, rendered_payload, exec_status, created_utc, claimed_utc)
SELECT @inst, ch.c, N'Critical', N'Critical', 'B2', CONCAT(N'old', i), N'old', N'{}', CASE WHEN i % 10 = 0 THEN N'failed' ELSE N'pending' END, DATEADD(HOUR, -5 - i, SYSUTCDATETIME()), NULL
FROM (SELECT TOP (500) i = ROW_NUMBER() OVER (ORDER BY (SELECT 1)) FROM sys.all_columns) n CROSS JOIN (VALUES (N'EMAIL'), (N'SLACK')) ch(c);
INSERT INTO adba.outbound_message (sql_instance, channel, severity, escalation_tier, dedup_key, subject, rendered_payload, exec_status, digest_batch, created_utc, claimed_utc)
VALUES (@inst, N'EMAIL', N'Critical', N'Critical', N'fresh',   N'fresh',   N'{}', N'pending', NULL, SYSUTCDATETIME(), NULL),
       (@inst, N'EMAIL', N'Critical', N'Critical', N'crashed', N'crashed', N'{}', N'sending', NULL, DATEADD(HOUR, -1, SYSUTCDATETIME()), DATEADD(MINUTE, -20, SYSUTCDATETIME())),
       (@inst, N'EMAIL', N'Info',     N'Info',     N'info',    N'yesterday''s notice', NULL, N'pending', DATEADD(DAY, -1, SYSUTCDATETIME()), DATEADD(DAY, -1, SYSUTCDATETIME()), NULL);
INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, time_queued, action_exec)
VALUES (@inst, 'ADBA_NOTIFY', DATEADD(DAY, -2, SYSDATETIME()), '{"kind":"alert","canon_ref":"C2","severity":"Emergency","params":{"summary":"old"}}');

EXEC adba.usp_close_stale_notifications;
SET @ok = IIF((SELECT COUNT(*) FROM adba.outbound_message WHERE exec_status = N'pending' AND dedup_key LIKE N'%|BACKLOG|%') = 2
              AND (SELECT COUNT(*) FROM adba.outbound_message WHERE exec_status = N'expired') = 1001
              AND NOT EXISTS (SELECT 1 FROM adba.outbound_message WHERE dedup_key LIKE N'old%' AND exec_status <> N'expired'), 1, 0);
EXEC #expect @ok, N'an old backlog becomes one summary per channel';
SET @ok = IIF(EXISTS (SELECT 1 FROM adba.outbound_message WHERE channel = N'EMAIL' AND dedup_key LIKE N'%|BACKLOG|%' AND subject LIKE N'%501 older%'
                      AND body_md LIKE N'%B2: 500 %' AND body_md LIKE N'%C2: 1 %' AND rendered_payload IS NOT NULL), 1, 0);
EXEC #expect @ok, N'the summary counts every closed alert, including one never turned into a message';
SET @ok = IIF((SELECT COUNT(*) FROM adba.outbound_message WHERE dedup_key IN (N'fresh', N'crashed', N'info') AND exec_status = N'pending') = 3, 1, 0);
EXEC #expect @ok, N'a current alert stays queued, and a crashed send is returned to the queue';

UPDATE adba.outbound_message SET created_utc = DATEADD(HOUR, -6, SYSUTCDATETIME()) WHERE dedup_key = N'fresh';
EXEC adba.usp_close_stale_notifications;
SET @ok = IIF((SELECT COUNT(*) FROM adba.outbound_message WHERE dedup_key LIKE N'%|BACKLOG|%') = 2
              AND EXISTS (SELECT 1 FROM adba.outbound_message WHERE subject LIKE N'%502 older%'), 1, 0);
EXEC #expect @ok, N'while nothing is delivered the same summary is updated, not repeated';

UPDATE adba.outbound_message SET exec_status = N'sent' WHERE dedup_key LIKE N'%|BACKLOG|%';
EXEC adba.usp_close_stale_notifications;
SET @ok = IIF((SELECT COUNT(*) FROM adba.outbound_message WHERE dedup_key LIKE N'%|BACKLOG|%') = 2, 1, 0);
EXEC #expect @ok, N'a delivered summary is not sent again';

EXEC adba.usp_build_digest;
SET @ok = IIF(EXISTS (SELECT 1 FROM adba.outbound_message WHERE dedup_key LIKE N'%|DIGEST|%' AND body_md LIKE N'%yesterday''s notice%'), 1, 0);
EXEC #expect @ok, N'a notice raised after yesterday''s digest is in today''s';

-- Metrics without data are counted; a failing channel is never folded into a count.
BEGIN TRANSACTION;
DELETE FROM adba.outbound_message;
DELETE FROM adba.metric_sample;
INSERT INTO adba.outbound_message (sql_instance, channel, severity, escalation_tier, dedup_key, subject, rendered_payload, exec_status, retry_count, last_error)
SELECT @inst, c, N'Critical', N'Critical', CONCAT(N'gap', c), N'gap', N'{}', N'pending', 1, N'refused'
FROM (VALUES (N'EMAIL'), (N'SLACK'), (N'TEAMS'), (N'DISCORD')) ch(c);
EXEC adba.usp_build_digest;
SET @ok = IIF(EXISTS (SELECT 1 FROM adba.outbound_message WHERE dedup_key LIKE N'%|DIGEST|%'
                      AND body_md LIKE N'%more baselines in the last two days%'
                      AND (LEN(body_md) - LEN(REPLACE(body_md, N'No data for baseline ', N''))) / LEN(N'No data for baseline.') = 2
                      AND body_md LIKE N'%EMAIL: 1 message%' AND body_md LIKE N'%SLACK: 1 message%'
                      AND body_md LIKE N'%TEAMS: 1 message%' AND body_md LIKE N'%DISCORD: 1 message%'), 1, 0);
ROLLBACK TRANSACTION;
EXEC #expect @ok, N'the morning report counts metrics without data, and names every failing channel';

-- A name for the server changes the words only, never the keys.
BEGIN TRANSACTION;
DELETE FROM adba.outbound_message; DELETE FROM dbo.sqlwatch_meta_action_queue;
UPDATE adba.config SET config_value = N'Sales & <HR>' WHERE config_key = N'server_label';
EXEC adba.usp_build_digest;
INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec)
VALUES (@inst, 'ADBA_NOTIFY', '{"kind":"alert","canon_ref":"C2","trigger_ref":"chk:label","severity":"Critical","params":{"summary":"label"}}');
EXEC adba.usp_process_notifications;
SET @ok = IIF(EXISTS (SELECT 1 FROM adba.outbound_message WHERE dedup_key LIKE CONCAT(@inst, N'|DIGEST|%') AND subject LIKE N'Sales & <HR> morning report%'
                      AND JSON_QUERY(rendered_payload) LIKE N'%Sales &amp; &lt;HR&gt;%' AND JSON_QUERY(rendered_payload) NOT LIKE N'%<HR>%</td>%')
              AND EXISTS (SELECT 1 FROM adba.outbound_message WHERE channel = N'EMAIL' AND sql_instance = @inst AND dedup_key LIKE CONCAT(@inst, N'|C2|chk:label|%')
                          AND subject LIKE N'%Sales & <HR>: label%'), 1, 0);
ROLLBACK TRANSACTION;
EXEC #expect @ok, N'messages use the name given to the server, and the keys do not';

-- Reports: sent once, at the hour and on the day in the settings.
DELETE FROM adba.outbound_message;
DELETE FROM adba.change_request;
EXEC adba.usp_send_due_reports @at_local = '2026-06-29 06:45:00';
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM adba.outbound_message), 1, 0);
EXEC #expect @ok, N'no report is sent before its hour';
EXEC adba.usp_send_due_reports @at_local = '2026-06-29 07:00:00';
EXEC adba.usp_send_due_reports @at_local = '2026-06-29 07:15:00';
SET @ok = IIF((SELECT COUNT(*) FROM adba.outbound_message) = 1 AND EXISTS (SELECT 1 FROM adba.outbound_message WHERE dedup_key LIKE N'%|DIGEST|2026-06-29'), 1, 0);
EXEC #expect @ok, N'the morning report is sent once, and a week without changes sends no change report';

DECLARE @ended DATETIME2 (3) = DATEADD(MINUTE, DATEDIFF(MINUTE, SYSDATETIME(), SYSUTCDATETIME()), CONVERT(DATETIME2 (3), '2026-07-01 12:00:00')), @asked BIGINT;
INSERT INTO adba.incident (sql_instance, severity, summary, status) VALUES (@inst, N'Critical', N'e2e report', N'closed');
INSERT INTO adba.approval (incident_id, action_code, status, expires_utc, approver, decided_utc)
VALUES (SCOPE_IDENTITY(), N'grow_file', N'consumed', @ended, N'approver:sam', @ended);
SET @asked = SCOPE_IDENTITY();
INSERT INTO adba.change_request (sql_instance, action_code, tier, change_class, resolved_impact, state, target_ref, approval_id, closed_utc, closed_outcome, closed_by, closed_note, context)
VALUES (@inst, N'grow_file',  N'APPROVAL',  N'normal',   N'NON_IMPACTING', N'failed',      N'Sales <b>{{APP_URL}}', @asked, @ended, N'failed', N'system', N'The disk is full.', N'{"q":"secret query text"}'),
       (@inst, N'run_backup', N'SAFE_AUTO', N'standard', N'NON_IMPACTING', N'implemented', N'HR',    NULL, @ended, N'implemented', N'system', NULL, NULL),
       (@inst, N'run_backup', N'SAFE_AUTO', N'standard', N'NON_IMPACTING', N'implemented', N'Sales', NULL, @ended, N'implemented', N'system', NULL, NULL);
EXEC adba.usp_send_due_reports @at_local = '2026-07-06 09:00:00';
EXEC adba.usp_send_due_reports @at_local = '2026-07-06 09:15:00';
SET @ok = IIF((SELECT COUNT(*) FROM adba.outbound_message WHERE dedup_key LIKE N'%|CHANGES|2026-07-05|7' AND subject LIKE N'%2 done, 1 failed%' AND body_md LIKE N'%Approved by sam%'
                 AND body_md LIKE N'%Back up a database: 2 times%' AND CONCAT(body_md, rendered_payload) NOT LIKE N'%secret query text%') = 1, 1, 0);
EXEC #expect @ok, N'the Monday change report says who approved what, counts routine work, and leaves query text out';
SET @ok = IIF(EXISTS (SELECT 1 FROM adba.outbound_message WHERE dedup_key LIKE N'%|CHANGES|%' AND ISJSON(rendered_payload) = 1
                      AND JSON_QUERY(rendered_payload) LIKE N'%Sales &lt;b&gt;{{APP[_]URL} }%'), 1, 0);
EXEC #expect @ok, N'a name in a report cannot add markup or an address';

UPDATE adba.config SET config_value = N'false' WHERE config_key = N'morning_email_enabled';
UPDATE adba.config SET config_value = N'0' WHERE config_key = N'change_report_day';
EXEC adba.usp_send_due_reports @at_local = '2026-07-13 09:00:00';
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM adba.outbound_message WHERE dedup_key LIKE N'%2026-07-1%'), 1, 0);
EXEC #expect @ok, N'both reports can be turned off';
UPDATE adba.config SET config_value = N'true' WHERE config_key = N'morning_email_enabled';
UPDATE adba.config SET config_value = N'1' WHERE config_key = N'change_report_day';

-- How an approved change turned out.
DELETE FROM adba.outbound_message;
UPDATE adba.change_request SET closed_utc = SYSUTCDATETIME();
EXEC adba.usp_process_notifications; EXEC adba.usp_process_notifications;
SET @ok = IIF((SELECT COUNT(*) FROM adba.outbound_message WHERE channel = N'EMAIL') = 1 AND NOT EXISTS (SELECT 1 FROM adba.outbound_message WHERE channel = N'PAGER')
              AND EXISTS (SELECT 1 FROM adba.outbound_message WHERE subject LIKE N'[[]Failed]%Grow a database file%' AND body_md LIKE N'%The disk is full.%'), 1, 0);
EXEC #expect @ok, N'the outcome of an approved change is sent once, and automatic work is not announced';
DELETE FROM adba.outbound_message; DELETE FROM adba.change_request; DELETE FROM adba.approval WHERE approval_id = @asked;
DELETE FROM adba.incident WHERE summary = N'e2e report';

-- An unanswered page is repeated only if it was delivered.
DECLARE @inc BIGINT;
INSERT INTO adba.incident (sql_instance, severity, summary, status) VALUES (@inst, N'Critical', N'e2e', N'open');
SET @inc = SCOPE_IDENTITY();
INSERT INTO adba.outbound_message (sql_instance, channel, severity, escalation_tier, incident_id, dedup_key, subject, exec_status, ack_required, sla_deadline_utc)
VALUES (@inst, N'PAGER', N'Critical', N'Critical', @inc, N'page', N'page', N'skipped', 1, DATEADD(MINUTE, -5, SYSUTCDATETIME()));
DELETE FROM dbo.sqlwatch_meta_action_queue;
EXEC adba.usp_escalation_tick;
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = 'ADBA_NOTIFY'), 1, 0);
EXEC #expect @ok, N'a page that was never delivered is not escalated';
UPDATE adba.outbound_message SET exec_status = N'sent' WHERE dedup_key = N'page';
EXEC adba.usp_escalation_tick;
SET @ok = IIF((SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = 'ADBA_NOTIFY') = 1, 1, 0);
EXEC #expect @ok, N'a delivered page that nobody answered is escalated';

-- An approval says what may run; the maintenance window (nightly 01:00-05:00) says when.
DELETE FROM dbo.sqlwatch_meta_action_queue;
DELETE FROM adba.remediation_audit WHERE action_code LIKE N'e2e[_]%';
DELETE FROM adba.action_catalog WHERE action_code LIKE N'e2e[_]%';
INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, script_template)
VALUES (N'e2e_window', N'e2e', N'APPROVAL', 1, N'SET @after_snapshot = N''ran'';'),
       (N'e2e_anytime', N'e2e', N'APPROVAL', 0, N'SET @after_snapshot = N''ran'';');
DECLARE @disp NVARCHAR (16), @aud BIGINT, @ap_window BIGINT, @ap_anytime BIGINT, @res NVARCHAR (24), @apid BIGINT,
        @waits BIT, @next DATETIME2 (3), @h1 VARBINARY (32) = HASHBYTES('SHA2_256', N'e2e-window'), @h2 VARBINARY (32) = HASHBYTES('SHA2_256', N'e2e-anytime');
EXEC adba.usp_remediation_dispatch N'e2e_window', @inst, N'chk:e2e1', N'{"database_name":"master"}', NULL, @disp OUTPUT, @aud OUTPUT, @ap_window OUTPUT;
EXEC adba.usp_remediation_dispatch N'e2e_anytime', @inst, N'chk:e2e2', N'{"database_name":"master"}', NULL, @disp OUTPUT, @aud OUTPUT, @ap_anytime OUTPUT;
UPDATE adba.approval SET token_hash = CASE approval_id WHEN @ap_window THEN @h1 ELSE @h2 END WHERE approval_id IN (@ap_window, @ap_anytime);

-- Close the seeded window for the whole day, so the answer does not depend on when this runs.
UPDATE adba.maintenance_window SET days_of_week = POWER(2, DATEPART(WEEKDAY, DATEADD(DAY, 2, SYSDATETIME())) - 1) WHERE name = N'Default nightly';
EXEC adba.usp_approval_decide @h1, N'approve', N'e2e', @res OUTPUT, @apid OUTPUT, @waits OUTPUT, @next OUTPUT;
SET @ok = IIF(@res = N'approved' AND @waits = 1 AND @next > SYSUTCDATETIME(), 1, 0);
EXEC #expect @ok, N'approving a window-bound fix reports that it waits, and until when';
EXEC adba.usp_approval_decide @h2, N'approve', N'e2e', @res OUTPUT, @apid OUTPUT, @waits OUTPUT, @next OUTPUT;
SET @ok = IIF(@res = N'approved' AND @waits = 0 AND @next IS NULL, 1, 0);
EXEC #expect @ok, N'approving a fix that needs no window reports that it runs now';
UPDATE adba.maintenance_window SET days_of_week = 127 WHERE name = N'Default nightly';

EXEC adba.usp_remediation_worker @at_local = '2026-06-29 12:00:00';
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM adba.remediation_audit WHERE action_code = N'e2e_window' AND after_snapshot = N'ran')
              AND EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = 'ADBA_REMEDIATE' AND exec_status IS NULL), 1, 0);
EXEC #expect @ok, N'an approved fix is not run outside the maintenance window, and stays queued';
SET @ok = IIF(EXISTS (SELECT 1 FROM adba.remediation_audit WHERE action_code = N'e2e_anytime' AND after_snapshot = N'ran'), 1, 0);
EXEC #expect @ok, N'a waiting fix does not hold up an approved fix that needs no window';

INSERT INTO adba.maintenance_window (name, window_type, days_of_week, start_time, end_time, timezone)
VALUES (N'e2e blackout', N'blackout', 127, '00:00', '23:59', N'server-local');
EXEC adba.usp_remediation_worker @at_local = '2026-06-29 03:00:00';
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM adba.remediation_audit WHERE action_code = N'e2e_window' AND after_snapshot = N'ran'), 1, 0);
DELETE FROM adba.maintenance_window WHERE name = N'e2e blackout';
EXEC #expect @ok, N'a blackout also holds an approved fix';

EXEC adba.usp_remediation_worker @at_local = '2026-06-29 03:00:00';
SET @ok = IIF((SELECT COUNT(*) FROM adba.remediation_audit WHERE action_code = N'e2e_window' AND after_snapshot = N'ran' AND outcome = N'success') = 1, 1, 0);
EXEC #expect @ok, N'the approved fix runs once the window opens';

INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, time_queued)
VALUES (@inst, 'ADBA_REMEDIATE', '{"action_code":"e2e_window","approval_id":"999999","trigger_ref":"chk:e2e3"}', DATEADD(DAY, -9, SYSDATETIME()));
EXEC adba.usp_remediation_worker @at_local = '2026-06-29 03:00:00';
SET @ok = IIF(EXISTS (SELECT 1 FROM adba.remediation_audit WHERE trigger_ref = N'chk:e2e3' AND outcome = N'failed' AND error_text LIKE N'%not run within 8 days%')
              AND NOT EXISTS (SELECT 1 FROM adba.remediation_audit WHERE trigger_ref = N'chk:e2e3' AND after_snapshot = N'ran'), 1, 0);
EXEC #expect @ok, N'an approval that waited more than eight days is closed, not run';
DELETE FROM adba.action_catalog WHERE action_code LIKE N'e2e[_]%';
DELETE FROM adba.remediation_audit WHERE action_code LIKE N'e2e[_]%';
DELETE FROM dbo.sqlwatch_meta_action_queue;

-- Names in an alert are chosen by other people, so they must not become links in the email.
DECLARE @mail NVARCHAR (MAX) =
    (SELECT rendered_payload FROM adba.ufn_render_channel_payload(N'EMAIL', N'Warning', N'<a href="http://x">Approve</a>',
        N'db "<img src=x>" & more', N'http://ok/approve', NULL, NULL, N'k'));
SET @ok = IIF(ISJSON(@mail) = 1
              AND JSON_VALUE(@mail, N'$.html') LIKE N'%>&lt;a href=&quot;http://x&quot;&gt;Approve&lt;/a&gt;</td>%db &quot;&lt;img src=x&gt;&quot; &amp; more%<a href="http://ok/approve" style="%">Approve</a>%'
              AND JSON_VALUE(@mail, N'$.subject') = N'<a href="http://x">Approve</a>', 1, 0);
EXEC #expect @ok, N'an alert email shows markup in a name as text';

-- The owner of a monitored database must not gain server rights through a fix that runs there.
CREATE DATABASE aDBA_e2e_trigger;
EXEC aDBA_e2e_trigger.sys.sp_executesql N'CREATE TABLE dbo.t (id INT NOT NULL CONSTRAINT PK_t PRIMARY KEY, v INT INDEX IX_v); INSERT dbo.t VALUES (1, 1), (2, 2);';
DECLARE @fix NVARCHAR (MAX) = N'
INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec)
SELECT @inst, ''ADBA_REMEDIATE'', CONCAT(N''{"action_code":"'', a, N''","trigger_ref":"'', @ref, N''","params":{"database_name":"aDBA_e2e_trigger","schema_name":"dbo","object_name":"t","index_name":"IX_v"}}'')
FROM (VALUES (N''update_statistics''), (N''index_rebuild'')) x(a);
EXEC adba.usp_remediation_worker @at_local = ''2026-06-29 03:00:00'';';
EXEC sys.sp_executesql @fix, N'@inst VARCHAR (32), @ref NVARCHAR (50)', @inst, N'chk:e2e-plain';
SET @ok = IIF((SELECT COUNT(*) FROM adba.remediation_audit WHERE trigger_ref = N'chk:e2e-plain' AND outcome = N'success') = 2, 1, 0);
EXEC #expect @ok, N'statistics and index fixes work in an ordinary database';
EXEC aDBA_e2e_trigger.sys.sp_executesql N'CREATE TRIGGER climb ON DATABASE FOR UPDATE_STATISTICS, ALTER_INDEX AS
BEGIN
    REVERT;
    EXEC master.sys.sp_executesql N''CREATE LOGIN aDBA_e2e_climbed WITH PASSWORD = N''''aA1!e2e-throwaway'''';'';
END;';
EXEC sys.sp_executesql @fix, N'@inst VARCHAR (32), @ref NVARCHAR (50)', @inst, N'chk:e2e-trigger';
SET @ok = IIF(SUSER_ID(N'aDBA_e2e_climbed') IS NULL AND @@TRANCOUNT = 0
              AND (SELECT COUNT(*) FROM adba.remediation_audit WHERE trigger_ref = N'chk:e2e-trigger' AND outcome = N'failed') = 2, 1, 0);
IF SUSER_ID(N'aDBA_e2e_climbed') IS NOT NULL DROP LOGIN aDBA_e2e_climbed;
EXEC #expect @ok, N'a trigger in a monitored database cannot use the worker''s rights';

-- A database name is data, even when it looks like SQL.
CREATE DATABASE [aDBA_e2e_x]]; CREATE LOGIN aDBA_e2e_named WITH PASSWORD = N'aA1!e2e-throwaway'--];
CREATE TABLE #seen (name SYSNAME);
EXEC dbo.usp_sqlwatch_internal_foreachdb @command = N'use [?]; insert into #seen select db_name() where db_name() = ''?'';';
EXEC dbo.usp_sqlwatch_logger_disk_utilisation_table;
SET @ok = IIF(SUSER_ID(N'aDBA_e2e_named') IS NULL AND EXISTS (SELECT 1 FROM #seen WHERE name LIKE N'aDBA[_]e2e[_]x]%'), 1, 0);
IF SUSER_ID(N'aDBA_e2e_named') IS NOT NULL DROP LOGIN aDBA_e2e_named;
EXEC #expect @ok, N'a database name that looks like SQL is read, not run';

-- SQL Server reuses session numbers, so a kill must match the session that was reported.
INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec)
VALUES (@inst, 'ADBA_REMEDIATE', CONCAT(N'{"action_code":"kill_blocker","trigger_ref":"chk:e2e-kill","params":{"blocker_spid":', @@SPID, N',"blocker_login_time":"2020-01-01T00:00:00"}}'));
EXEC adba.usp_remediation_worker;
SET @ok = IIF(EXISTS (SELECT 1 FROM adba.remediation_audit WHERE trigger_ref = N'chk:e2e-kill' AND outcome = N'failed' AND error_text LIKE N'%has ended or no longer blocks%'), 1, 0);
EXEC #expect @ok, N'a session that only shares the number is not killed';

-- An automatic fix that the worker reaches after its window has closed waits for the next one.
INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec)
VALUES (@inst, 'ADBA_REMEDIATE', N'{"action_code":"update_statistics","trigger_ref":"chk:e2e-late","params":{"database_name":"master","object_name":"none"}}');
EXEC adba.usp_remediation_worker @at_local = '2026-06-29 12:00:00';
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM adba.remediation_audit WHERE trigger_ref = N'chk:e2e-late')
              AND EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue WHERE action_exec LIKE '%chk:e2e-late%' AND exec_status IS NULL), 1, 0);
EXEC #expect @ok, N'an automatic fix does not run after its window has closed';
DELETE FROM dbo.sqlwatch_meta_action_queue;

-- Monday is day 1 in some login languages. A Monday window must open on Monday in all of them.
UPDATE adba.maintenance_window SET days_of_week = 2 WHERE name = N'Default nightly';
SET DATEFIRST 1;
SELECT @ok = MIN(CASE WHEN w.is_open = d.want THEN 1 ELSE 0 END)
FROM (VALUES (CONVERT(DATETIME2 (0), '2026-06-28T02:00:00'), 0), ('2026-06-29T02:00:00', 1), ('2026-06-30T02:00:00', 0)) d(at_local, want)
CROSS APPLY adba.ufn_window_resolve(d.at_local, NULL, N'instance') w;
SET DATEFIRST 7;
UPDATE adba.maintenance_window SET days_of_week = 127 WHERE name = N'Default nightly';
EXEC #expect @ok, N'a one-day window opens on that day whatever the login''s language';

DECLARE @chat NVARCHAR (MAX) = N'';
SELECT @chat += IIF(ISJSON(p.rendered_payload) = 1 AND NOT (c.channel = N'SLACK' AND p.rendered_payload LIKE N'%<http%'), p.rendered_payload, N'](http')
FROM (VALUES (N'TEAMS'), (N'SLACK'), (N'DISCORD'), (N'EMAIL'), (N'PAGER')) c(channel)
CROSS APPLY adba.ufn_render_channel_payload(c.channel, N'Warning', N'[Approve](http://x) {{{APPROVE_URL}}', N'<http://x|Approve> [Approve](http://x) {{DENY_URL}}', NULL, NULL, NULL, N'k') p;
SET @ok = IIF(@chat NOT LIKE N'%](http%' AND @chat NOT LIKE N'%[_]URL}}%', 1, 0);
EXEC #expect @ok, N'a name cannot add a link or a decision button to a chat alert';

UPDATE adba.outbound_message SET created_utc = DATEADD(DAY, -100, SYSUTCDATETIME()) WHERE exec_status = N'expired';
INSERT INTO adba.metric_sample (metric_key, sql_instance, snapshot_time, sample_value) VALUES (N'ple_seconds', @inst, '2020-01-01', 1);
EXEC adba.usp_housekeeping;
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM adba.outbound_message WHERE exec_status = N'expired')
              AND NOT EXISTS (SELECT 1 FROM adba.metric_sample WHERE snapshot_time = '2020-01-01')
              AND EXISTS (SELECT 1 FROM adba.metric_sample) AND EXISTS (SELECT 1 FROM adba.outbound_message WHERE exec_status = N'sent'), 1, 0);
EXEC #expect @ok, N'housekeeping expires old notifications and samples, and keeps recent ones';
GO

---------------------------------------------------------------- test restores
DECLARE @s VARCHAR (50), @ok BIT, @err INT;
DECLARE @dir NVARCHAR (4000) = CONVERT(NVARCHAR (4000), SERVERPROPERTY('InstanceDefaultBackupPath'));
UPDATE adba.config SET config_value = N'false' WHERE config_key = N'restore_test_enabled';
DELETE FROM adba.restore_test;
CREATE DATABASE aDBA_e2e_restore;
ALTER DATABASE aDBA_e2e_restore SET RECOVERY SIMPLE;
EXEC (N'SELECT TOP (2000) id = IDENTITY (INT, 1, 1), pad = REPLICATE(''x'', 500) INTO aDBA_e2e_restore.dbo.t FROM sys.all_columns a CROSS JOIN sys.all_columns b;');
DECLARE @bak NVARCHAR (4000) = @dir + CASE WHEN LEFT(@dir, 1) = N'/' THEN N'/' ELSE N'\' END + N'aDBA_e2e_o''brien.bak';
BACKUP DATABASE aDBA_e2e_restore TO DISK = @bak WITH INIT;
EXEC adba.usp_test_restore;
SET @ok = IIF(NOT EXISTS (SELECT 1 FROM adba.restore_test), 1, 0);
EXEC #expect @ok, N'the nightly test restore does nothing until it is switched on';

EXEC adba.usp_test_restore @database_name = N'aDBA_e2e_restore';
SET @ok = IIF(DB_ID(N'aDBA_restore_test') IS NULL AND EXISTS (SELECT 1 FROM adba.restore_test
              WHERE database_name = N'aDBA_e2e_restore' AND outcome = N'passed' AND restored_utc IS NOT NULL), 1, 0);
EXEC #expect @ok, N'a good backup restores, passes CHECKDB, and the copy is dropped';

-- Damage one page. BACKUP without CHECKSUM copies it without complaint; the restore works too.
DECLARE @page INT, @file INT;
EXEC sys.sp_executesql N'SELECT TOP (1) @f = allocated_page_file_id, @p = allocated_page_page_id
    FROM sys.dm_db_database_page_allocations(DB_ID(N''aDBA_e2e_restore''), OBJECT_ID(N''aDBA_e2e_restore.dbo.t''), NULL, NULL, ''DETAILED'')
    WHERE page_type_desc = N''DATA_PAGE'' ORDER BY allocated_page_page_id;', N'@f int OUTPUT, @p int OUTPUT', @f = @file OUTPUT, @p = @page OUTPUT;
ALTER DATABASE aDBA_e2e_restore SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
DBCC WRITEPAGE (N'aDBA_e2e_restore', @file, @page, 4000, 4, 0xDEADBEEF, 1) WITH NO_INFOMSGS;
ALTER DATABASE aDBA_e2e_restore SET MULTI_USER;
BACKUP DATABASE aDBA_e2e_restore TO DISK = @bak WITH INIT, NO_CHECKSUM;
UPDATE adba.config SET config_value = N'true', modified_utc = SYSUTCDATETIME() WHERE config_key = N'restore_test_enabled';
EXEC adba.usp_test_restore @database_name = N'aDBA_e2e_restore';
SET @ok = IIF(DB_ID(N'aDBA_restore_test') IS NULL AND (SELECT TOP (1) outcome FROM adba.restore_test
              WHERE database_name = N'aDBA_e2e_restore' ORDER BY restore_test_id DESC) = N'failed', 1, 0);
EXEC #expect @ok, N'a backup of a damaged database fails the test, and the copy is dropped';
EXEC #check 'B4', @s OUTPUT;
SET @ok = IIF(@s = 'CRITICAL', 1, 0); EXEC #expect @ok, N'a failed test restore raises B4';

EXEC master.dbo.xp_delete_file 0, @bak;
EXEC adba.usp_test_restore @database_name = N'aDBA_e2e_restore';
SET @ok = IIF((SELECT TOP (1) detail FROM adba.restore_test ORDER BY restore_test_id DESC) LIKE N'The backup file is no longer there%', 1, 0);
EXEC #expect @ok, N'a missing backup file is reported as such';

-- A database with the copy's name that aDBA did not make is left alone.
CREATE DATABASE aDBA_restore_test;
BEGIN TRY EXEC adba.usp_test_restore @database_name = N'aDBA_e2e_restore'; SET @err = 0; END TRY BEGIN CATCH SET @err = ERROR_NUMBER(); END CATCH;
SET @ok = IIF(@err = 50019 AND DB_ID(N'aDBA_restore_test') IS NOT NULL, 1, 0);
EXEC #expect @ok, N'somebody else''s aDBA_restore_test database is not touched';

-- A run that was cut off leaves a row in state running: the next run cleans up.
INSERT INTO adba.restore_test (sql_instance, database_name, outcome) VALUES (CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')), N'aDBA_e2e_restore', N'running');
UPDATE adba.config SET config_value = N'0' WHERE config_key = N'restore_test_max_minutes';
EXEC adba.usp_test_restore;
SET @ok = IIF(DB_ID(N'aDBA_restore_test') IS NULL AND NOT EXISTS (SELECT 1 FROM adba.restore_test WHERE outcome = N'running'), 1, 0);
EXEC #expect @ok, N'the copy of an interrupted run is removed by the next run';
UPDATE adba.config SET config_value = N'false' WHERE config_key = N'restore_test_enabled';
UPDATE adba.config SET config_value = N'120' WHERE config_key = N'restore_test_max_minutes';

-- A deadlock while a metric is read is tried again; one that keeps happening is logged once.
-- Using a table type inside the transaction that creates it deadlocks a session with itself.
DECLARE @real NVARCHAR (MAX) = OBJECT_DEFINITION(OBJECT_ID(N'adba.usp_metric_value'));
CREATE TABLE dbo.e2e_deadlock (metric_key NVARCHAR (128) NOT NULL);
EXEC (N'ALTER PROCEDURE adba.usp_metric_value @metric_key NVARCHAR (128), @database_name NVARCHAR (128) = N'''', @value FLOAT OUTPUT AS
BEGIN
    INSERT INTO dbo.e2e_deadlock (metric_key) VALUES (@metric_key);
    IF @metric_key = N''lead_blocker_seconds'' OR (@metric_key = N''ple_seconds'' AND (SELECT COUNT(*) FROM dbo.e2e_deadlock WHERE metric_key = @metric_key) = 1)
    BEGIN
        BEGIN TRY
            BEGIN TRANSACTION;
            EXEC (N''CREATE TYPE dbo.e2e_type AS TABLE (i INT);'');
            EXEC (N''DECLARE @t dbo.e2e_type;'');
            COMMIT;
        END TRY
        BEGIN CATCH
            ROLLBACK;
            THROW;
        END CATCH;
    END;
    SET @value = 12345;
END;');
WAITFOR DELAY '00:00:01.100';   -- samples are keyed to the second
EXEC adba.usp_collect_metric_samples @force = 1;
SET @real = STUFF(@real, CHARINDEX(N'CREATE PROCEDURE', @real), 6, N'ALTER');
EXEC (@real);
SET @ok = IIF((SELECT COUNT(*) FROM dbo.e2e_deadlock WHERE metric_key = N'ple_seconds') = 2
              AND EXISTS (SELECT 1 FROM adba.metric_sample WHERE metric_key = N'ple_seconds' AND sample_value = 12345)
              AND NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_app_log WHERE process_message LIKE N'collect_metric_samples: ple_seconds%'), 1, 0);
EXEC #expect @ok, N'a metric that loses a deadlock is read again, and nothing is logged';
SET @ok = IIF((SELECT COUNT(*) FROM dbo.e2e_deadlock WHERE metric_key = N'lead_blocker_seconds') = 3
              AND (SELECT COUNT(*) FROM dbo.sqlwatch_app_log WHERE process_message LIKE N'collect_metric_samples: lead_blocker_seconds%') = 1, 1, 0);
EXEC #expect @ok, N'a metric that deadlocks three times is logged once';
DELETE FROM adba.metric_sample WHERE sample_value = 12345;
DROP TABLE dbo.e2e_deadlock;

EXEC #reset;
PRINT N'ALL END-TO-END CASES PASSED';
GO
DROP FUNCTION dbo.e2e_backups;
GO
