-- adba.vw_database_protection — how well each user database is protected, one row each: last
-- backups and last clean integrity check. Reads msdb backup history, which is per server.
CREATE VIEW [adba].[vw_database_protection]
AS
SELECT d.name, d.state_desc, d.recovery_model_desc, d.is_secondary, d.takes_backups,
       size_mb          = (SELECT CONVERT(BIGINT, SUM(CONVERT(BIGINT, f.size)) / 128) FROM sys.master_files f WHERE f.database_id = d.database_id),
       last_full_backup = b.last_full, last_log_backup = b.last_log,
       last_good_checkdb = NULLIF(CONVERT(DATETIME, DATABASEPROPERTYEX(d.name, 'LastGoodCheckDbTime')), '19000101')
FROM adba.vw_user_database d
OUTER APPLY (SELECT last_full = MAX(CASE WHEN bs.type = 'D' THEN bs.backup_finish_date END),
                    last_log = MAX(CASE WHEN bs.type = 'L' THEN bs.backup_finish_date END)
             FROM msdb.dbo.backupset bs WHERE bs.database_name = d.name) b;
GO
