-- adba.vw_user_database — the user databases aDBA checks and repairs, one row each.
--
--   is_secondary   1 = this server holds an availability group SECONDARY copy. It is read-only
--                  or not readable at all, so space, statistics, index and CHECKDB work belongs
--                  to the primary.
--   takes_backups  1 = backups of this database are due on THIS server. In an availability group
--                  that is the preferred backup replica only: msdb history is per server, so the
--                  other replicas would each report "never backed up" and take needless backups.
--
-- Snapshots and aDBA's own restore-test copy are left out.
CREATE VIEW [adba].[vw_user_database]
AS
SELECT d.name, d.database_id, d.create_date, d.state_desc, d.recovery_model_desc,
       is_secondary  = CONVERT(BIT, CASE WHEN sys.fn_hadr_is_primary_replica(d.name) = 0 THEN 1 ELSE 0 END),
       takes_backups = CONVERT(BIT, CASE WHEN CONVERT(INT, SERVERPROPERTY('EngineEdition')) = 8
                                           OR sys.fn_hadr_backup_is_preferred_replica(d.name) = 1 THEN 1 ELSE 0 END)
FROM sys.databases d
WHERE d.database_id > 4
  AND d.source_database_id IS NULL
  AND d.name <> N'aDBA_restore_test';
GO
