-- adba.vw_cluster_member — servers and witnesses of the Windows cluster under this instance.
--
-- Empty on a stand-alone server. A failover cluster instance lists its possible owners in
-- sys.dm_os_cluster_nodes; an availability group lists every cluster member, witness included,
-- in sys.dm_hadr_cluster_members. A server in both is listed once, by its cluster-member state.
CREATE VIEW [adba].[vw_cluster_member]
AS
SELECT member_name = CONVERT(NVARCHAR (128), m.member_name),
       state       = CONVERT(NVARCHAR (60), m.member_state_desc),
       is_up       = CONVERT(BIT, CASE WHEN m.member_state = 1 THEN 1 ELSE 0 END)
FROM sys.dm_hadr_cluster_members m
UNION ALL
SELECT CONVERT(NVARCHAR (128), n.NodeName),
       CONVERT(NVARCHAR (60), n.status_description),
       CONVERT(BIT, CASE WHEN n.status IN (0, 3) THEN 1 ELSE 0 END)   -- 0 = up, 3 = joining
FROM sys.dm_os_cluster_nodes n
WHERE NOT EXISTS (SELECT 1 FROM sys.dm_hadr_cluster_members m WHERE m.member_name = n.NodeName);
GO
