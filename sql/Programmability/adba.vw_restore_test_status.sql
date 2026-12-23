-- adba.vw_restore_test_status — test restore state per database (check B4 and the report).
--
--   in_scope         1 = test restores are on, backups of this database are due on this server,
--                    and it is not larger than adba.config restore_test_max_gb.
--   last_outcome     newest finished test; NULL = never tested.
--   days_since_pass  days since the last pass. A database never tested counts from the day test
--                    restores were switched on, or from its own creation if that is later.
CREATE VIEW [adba].[vw_restore_test_status]
AS
SELECT d.name, d.database_id, s.size_mb,
       in_scope    = CONVERT(BIT, CASE WHEN c.is_on = 1 AND d.takes_backups = 1 AND d.state_desc = N'ONLINE'
                                        AND s.size_mb <= c.max_mb THEN 1 ELSE 0 END),
       is_too_big  = CONVERT(BIT, CASE WHEN c.is_on = 1 AND d.takes_backups = 1 AND s.size_mb > c.max_mb THEN 1 ELSE 0 END),
       last_outcome    = l.outcome,
       last_tested_utc = l.started_utc,
       last_passed_utc = p.passed_utc,
       days_since_pass = DATEDIFF(DAY, ISNULL(p.passed_utc, CASE WHEN d.create_date > c.on_since THEN d.create_date ELSE c.on_since END),
                                  SYSUTCDATETIME())
FROM adba.vw_user_database d
CROSS JOIN
(
    SELECT is_on    = MAX(CASE WHEN config_key = N'restore_test_enabled' AND config_value IN (N'true', N'1') THEN 1 ELSE 0 END),
           on_since = MAX(CASE WHEN config_key = N'restore_test_enabled' THEN modified_utc END),
           max_mb   = ISNULL(MAX(CASE WHEN config_key = N'restore_test_max_gb' THEN TRY_CONVERT(BIGINT, config_value) END), 200) * 1024
    FROM adba.config
) c
CROSS APPLY (SELECT size_mb = ISNULL(SUM(CONVERT(BIGINT, f.size)) / 128, 0)
             FROM sys.master_files f WHERE f.database_id = d.database_id) s
OUTER APPLY (SELECT TOP (1) t.outcome, t.started_utc FROM adba.restore_test t
             WHERE t.sql_instance = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')) AND t.database_name = d.name
               AND t.outcome <> N'running'
             ORDER BY t.restore_test_id DESC) l
OUTER APPLY (SELECT passed_utc = MAX(t.started_utc) FROM adba.restore_test t
             WHERE t.sql_instance = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')) AND t.database_name = d.name
               AND t.outcome = N'passed') p;
GO
