-- =============================================================================
-- adba.usp_record_availability — notice restarts and failovers.
-- =============================================================================
-- Compares where the instance runs now with the last recorded state and adds a row to
-- adba.availability_event for each change. Check I1 reads those rows.
--
-- A failover cluster instance keeps its server name when it moves, so nothing else in aDBA
-- changes; the computer name is the only sign of the move. A group that is RESOLVING is
-- between roles and is looked at again on the next run.
--
-- The parameters exist for tests; leave them out.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_record_availability]
    @node       NVARCHAR (128) = NULL,
    @start_time DATETIME2 (0)  = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName'));
    SET @node = ISNULL(@node, CONVERT(NVARCHAR (128), SERVERPROPERTY('ComputerNamePhysicalNetBIOS')));
    IF @start_time IS NULL
        SELECT @start_time = CONVERT(DATETIME2 (0), sqlserver_start_time) FROM sys.dm_os_sys_info;

    INSERT INTO adba.availability_event (sql_instance, subject, event_type, from_value, to_value, event_time, recorded_utc)
    SELECT @inst, N'instance',
           CASE WHEN p.event_id IS NULL THEN N'first_seen'
                WHEN p.to_value <> @node THEN N'failover'
                ELSE N'restart' END,
           p.to_value, @node, @start_time, SYSUTCDATETIME()
    FROM (VALUES (1)) one (x)
    OUTER APPLY (SELECT TOP (1) e.event_id, e.to_value, e.event_time FROM adba.availability_event e
                 WHERE e.sql_instance = @inst AND e.subject = N'instance' ORDER BY e.event_id DESC) p
    WHERE p.event_id IS NULL OR p.event_time <> @start_time OR p.to_value <> @node;

    INSERT INTO adba.availability_event (sql_instance, subject, event_type, from_value, to_value, event_time, recorded_utc)
    SELECT @inst, g.subject,
           CASE WHEN p.event_id IS NULL THEN N'first_seen'
                WHEN g.role = N'PRIMARY' THEN N'failover'
                ELSE N'role_change' END,
           p.to_value, g.role, SYSDATETIME(), SYSUTCDATETIME()
    FROM (SELECT DISTINCT subject = CONCAT(N'group:', group_name), role
          FROM adba.vw_replica_database
          WHERE is_local = 1 AND role IN (N'PRIMARY', N'SECONDARY')) g
    OUTER APPLY (SELECT TOP (1) e.event_id, e.to_value FROM adba.availability_event e
                 WHERE e.sql_instance = @inst AND e.subject = g.subject ORDER BY e.event_id DESC) p
    WHERE p.event_id IS NULL OR p.to_value <> g.role;
END;
GO
