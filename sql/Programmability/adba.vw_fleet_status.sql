-- adba.vw_fleet_status — every server on one screen (ADR-003, backlog S30). Read it on the central server:
--   SELECT * FROM adba.vw_fleet_status ORDER BY status_rank, health_score;
--
-- monitoring_status, worst first:
--   stopped           no summary for longer than the server's limit. Its score is old news.
--   checks_stopped    it reports, but its checks have not run for an hour or more.
--   pending_approval  a new server nobody has approved yet.
--   reporting         all is well with the monitoring. Read health_score for the server itself.
-- Worked out from the clock each time it is read, so it stays right if the watch job stops.
CREATE VIEW [adba].[vw_fleet_status]
AS
SELECT i.sql_instance,
       display_name = COALESCE(i.display_name, CONVERT(NVARCHAR (128), i.sql_instance)),
       i.environment,
       m.monitoring_status,
       status_rank = CASE m.monitoring_status WHEN N'stopped' THEN 1 WHEN N'checks_stopped' THEN 2 WHEN N'pending_approval' THEN 3 ELSE 4 END,
       i.last_heartbeat_utc,
       minutes_since_report = DATEDIFF(MINUTE, i.last_heartbeat_utc, c.now_utc),
       c.stale_after_minutes,
       worst_severity = CASE WHEN s.emergency_count > 0 THEN N'Emergency' WHEN s.critical_count > 0 THEN N'Critical'
                             WHEN s.warning_count > 0 THEN N'Warning' WHEN s.info_count > 0 THEN N'Info'
                             WHEN s.sql_instance IS NOT NULL THEN N'OK' END,
       s.health_score, s.health_grade, s.emergency_count, s.critical_count, s.warning_count, s.info_count,
       s.checks_evaluated, s.last_check_utc, s.generated_utc, s.pending_approvals, s.fixes_succeeded_24h, s.fixes_failed_24h,
       s.outbound_pending, s.outbound_oldest_minutes,
       muted_until_utc = CASE WHEN i.muted_until_utc > c.now_utc THEN i.muted_until_utc END,
       i.approvals_url, i.hmac_key_id, i.registered_utc, i.node_role, i.adba_version, i.product_version, i.edition, i.host_name, i.is_clustered
FROM adba.instance i
LEFT JOIN adba.fleet_instance_state s ON s.sql_instance = i.sql_instance
CROSS APPLY (SELECT now_utc = SYSUTCDATETIME(),
                    stale_after_minutes = COALESCE(i.stale_after_minutes,
                        (SELECT NULLIF(TRY_CONVERT(INT, config_value), 0) FROM adba.config WHERE config_key = N'fleet_stale_after_minutes'), 15),
                    checks_after_minutes = COALESCE(
                        (SELECT NULLIF(TRY_CONVERT(INT, config_value), 0) FROM adba.config WHERE config_key = N'fleet_checks_stale_minutes'), 60)) c
CROSS APPLY (SELECT monitoring_status = CASE
                        WHEN i.approved = 0 THEN N'pending_approval'
                        WHEN ISNULL(i.last_heartbeat_utc, i.registered_utc) < DATEADD(MINUTE, -c.stale_after_minutes, c.now_utc) THEN N'stopped'
                        -- Both times are the reporting server's own, so its clock does not matter.
                        WHEN s.sql_instance IS NOT NULL AND (s.last_check_utc IS NULL OR s.last_check_utc < DATEADD(MINUTE, -c.checks_after_minutes, s.generated_utc))
                            THEN N'checks_stopped'
                        ELSE N'reporting' END) m;
GO
