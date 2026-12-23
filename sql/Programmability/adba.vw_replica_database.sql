-- adba.vw_replica_database — availability group databases and how well each copy keeps up.
--
-- One row per replica and database. The primary sees every replica; a secondary sees only
-- itself. A replica whose databases are not visible still has one row, so a lost connection
-- always shows.
CREATE VIEW [adba].[vw_replica_database]
AS
SELECT group_name    = CONVERT(NVARCHAR (128), ag.name),
       replica_name  = CONVERT(NVARCHAR (256), ar.replica_server_name),
       database_name = CONVERT(NVARCHAR (128), ISNULL(adc.database_name, DB_NAME(ds.database_id))),
       is_local      = rs.is_local,
       role          = CONVERT(NVARCHAR (60), rs.role_desc),
       is_connected  = CONVERT(BIT, CASE WHEN rs.connected_state = 0 THEN 0 ELSE 1 END),
       is_suspended  = CONVERT(BIT, ISNULL(ds.is_suspended, 0)),
       -- 0 = not healthy, 1 = partly healthy, 2 = healthy
       health        = CONVERT(INT, ISNULL(ds.synchronization_health, rs.synchronization_health)),
       lag_seconds   = CONVERT(BIGINT, ds.secondary_lag_seconds)
FROM sys.availability_groups ag
JOIN sys.availability_replicas ar
  ON ar.group_id = ag.group_id
JOIN sys.dm_hadr_availability_replica_states rs
  ON rs.group_id = ar.group_id AND rs.replica_id = ar.replica_id
LEFT JOIN sys.dm_hadr_database_replica_states ds
  ON ds.group_id = ar.group_id AND ds.replica_id = ar.replica_id
LEFT JOIN sys.availability_databases_cluster adc
  ON adc.group_id = ds.group_id AND adc.group_database_id = ds.group_database_id;
GO
