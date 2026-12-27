-- =============================================================================
-- aDBA database roles (ADR-010). Nobody is a member until you add someone; a sysadmin or the
-- database owner needs none of them.
--
--   adba_service   the scheduled detection jobs (Install-aDBA.ps1 -LeastPrivilege).
--   adba_reader    the health report and dashboards. The report also needs VIEW SERVER STATE,
--                  to read which availability group replica owns each database.
--   adba_sender    scripts/Send-aDBANotifications.ps1.
--   adba_approver  the app (scripts/Start-aDBAApp.ps1): decide, raise and cancel changes.
--   adba_operator  the app's Settings page: change settings, windows, alert routes, the mode,
--                  quiet periods and accepted risks, each through its own procedure. Without
--                  it the Settings page is read-only.
--   adba_rollup_receiver  scripts/Start-aDBARollupReceiver.ps1, on a central server.
--
-- None of them can write adba.action_catalog, adba.config or the action queue, run
-- adba.usp_remediation_worker, or mark a request approved except through
-- adba.usp_approval_decide, which only adba_approver can run.
--
-- The worker has no role. It runs the catalogue's own SQL (backups, index rebuilds, CHECKDB),
-- so its job keeps an administrator as owner.
--
-- adba_operator can decide what aDBA does on its own, within the allowlist in ADR-005, and can hold
-- alerts back. Treat it like the approver role: give it to the app, or to people you would trust
-- with those settings. Where backups are written stays outside it.
-- =============================================================================
CREATE ROLE [adba_service] AUTHORIZATION [dbo];
GO
CREATE ROLE [adba_reader] AUTHORIZATION [dbo];
GO
CREATE ROLE [adba_sender] AUTHORIZATION [dbo];
GO
CREATE ROLE [adba_approver] AUTHORIZATION [dbo];
GO
CREATE ROLE [adba_operator] AUTHORIZATION [dbo];
GO
CREATE ROLE [adba_rollup_receiver] AUTHORIZATION [dbo];
GO

-- adba_service: the entry points of the detection jobs. Writes happen inside them, through
-- ownership chaining. Reads are granted because several procedures use dynamic SQL.
GRANT SELECT ON SCHEMA::[adba] TO [adba_service];
GO
GRANT SELECT ON SCHEMA::[dbo] TO [adba_service];
GO
GRANT EXECUTE ON [dbo].[usp_sqlwatch_logger_performance] TO [adba_service];
GO
GRANT EXECUTE ON [dbo].[usp_sqlwatch_logger_requests_and_sessions] TO [adba_service];
GO
GRANT EXECUTE ON [dbo].[usp_sqlwatch_logger_disk_utilisation] TO [adba_service];
GO
GRANT EXECUTE ON [dbo].[usp_sqlwatch_internal_process_checks] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_record_availability] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_metric_check] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_network_encryption] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_crash_dumps] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_collect_metric_samples] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_process_remediations] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_process_alerts] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_baseline_refresh] TO [adba_service];
GO
GRANT INSERT, UPDATE, DELETE ON [adba].[metric_baseline] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_close_stale_notifications] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_process_notifications] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_escalation_tick] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_build_digest] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_build_change_report] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_send_due_reports] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_metadata_refresh] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_rollup_emit] TO [adba_service];
GO
GRANT EXECUTE ON [adba].[usp_fleet_watch] TO [adba_service];
GO

-- adba_reader
GRANT SELECT ON SCHEMA::[adba] TO [adba_reader];
GO
GRANT SELECT ON SCHEMA::[dbo] TO [adba_reader];
GO
GRANT EXECUTE ON [adba].[usp_health_report] TO [adba_reader];
GO

-- adba_sender: takes messages off the outbound list and stores the hash of each link it mints.
GRANT SELECT ON SCHEMA::[adba] TO [adba_sender];
GO
GRANT UPDATE ON [adba].[outbound_message] TO [adba_sender];
GO
GRANT UPDATE ON [adba].[approval] ([token_hash], [expires_utc]) TO [adba_sender];
GO
GRANT EXECUTE ON [adba].[usp_close_stale_notifications] TO [adba_sender];
GO
GRANT EXECUTE ON [adba].[usp_notify_sender_heartbeat] TO [adba_sender];
GO

-- adba_approver
GRANT SELECT ON SCHEMA::[adba] TO [adba_approver];
GO
GRANT SELECT ON [dbo].[sqlwatch_meta_action_queue] TO [adba_approver];
GO
GRANT UPDATE ON [adba].[approval] ([token_hash], [expires_utc]) TO [adba_approver];
GO
GRANT EXECUTE ON [adba].[usp_approval_decide] TO [adba_approver];
GO
GRANT EXECUTE ON [adba].[usp_change_raise] TO [adba_approver];
GO
GRANT EXECUTE ON [adba].[usp_change_cancel] TO [adba_approver];
GO

-- adba_operator
GRANT SELECT ON SCHEMA::[adba] TO [adba_operator];
GO
GRANT EXECUTE ON [adba].[usp_set_remediation_mode] TO [adba_operator];
GO
GRANT EXECUTE ON [adba].[usp_set_action] TO [adba_operator];
GO
GRANT EXECUTE ON [adba].[usp_set_config] TO [adba_operator];
GO
GRANT EXECUTE ON [adba].[usp_set_check] TO [adba_operator];
GO
GRANT EXECUTE ON [adba].[usp_set_allowed_programs] TO [adba_operator];
GO
GRANT EXECUTE ON [adba].[usp_window_save] TO [adba_operator];
GO
GRANT EXECUTE ON [adba].[usp_set_route] TO [adba_operator];
GO
GRANT EXECUTE ON [adba].[usp_quiet_start] TO [adba_operator];
GO
GRANT EXECUTE ON [adba].[usp_quiet_stop] TO [adba_operator];
GO
GRANT EXECUTE ON [adba].[usp_risk_accept] TO [adba_operator];
GO
GRANT EXECUTE ON [adba].[usp_risk_revoke] TO [adba_operator];
GO

-- adba_rollup_receiver: hands over a summary and says that it is running. It can read no table.
GRANT EXECUTE ON [adba].[usp_rollup_receive] TO [adba_rollup_receiver];
GO
GRANT EXECUTE ON [adba].[usp_rollup_receiver_heartbeat] TO [adba_rollup_receiver];
GO
