-- =============================================================================
-- adba.vw_setting — the settings a person may change in the app, with their limits.
-- =============================================================================
-- One row per adba.config key that is safe to change from a browser. adba.usp_set_config
-- refuses every other key, and any value outside these limits, so this view is both the
-- Settings page and the rule.
--
-- Left out on purpose:
--   backup_destination, restore_test_folder   where backups and copies are written
--   approval_endpoint_base_url                where emailed links point
--                                             (change these with scripts/Set-aDBAConfig.ps1)
--   job_*                                     read only when Install-aDBA.ps1 creates the jobs
--   remediation_mode                          adba.usp_set_remediation_mode also moves the actions
-- =============================================================================
CREATE VIEW [adba].[vw_setting]
AS
SELECT s.sort_order, s.section, s.setting_key, s.label, s.help, s.value_type, s.min_value, s.max_value, s.unit,
       s.central_only, c.config_value, c.modified_utc, c.modified_by
FROM (VALUES
    (10, N'Approvals and changes', N'approved_action_max_wait_days', N'Drop an approved change that has not run after', N'It normally waits only for the next maintenance window.', N'int', 1, 28, N'days', 0),
    (11, N'Approvals and changes', N'refused_change_pause_days', N'Do not ask again after a change is denied', N'aDBA keeps reporting the problem, but does not propose the same fix again until then.', N'int', 0, 90, N'days', 0),
    (12, N'Approvals and changes', N'remediation_reopen_after_minutes', N'Try the same automatic fix again after', N'Only when the problem is still there.', N'int', 5, 1440, N'minutes', 0),
    (20, N'Backups', N'backup_retention_days', N'Keep aDBA''s own backups for', N'Older ones are deleted for good. The newest good full backup before that is always kept. 0 never deletes.', N'int', 0, 365, N'days', 0),
    (21, N'Backups', N'backup_min_free_mb', N'Leave this much disk free', N'A backup that would go below it is refused. So is growing a file, where a tenth of the disk is enough on a small one.', N'int', 0, 10485760, N'MB', 0),
    (22, N'Backups', N'restore_test_enabled', N'Test restores', N'Restores a copy of each database, checks it and removes the copy. Needs disk space and time.', N'bool', 0, 1, N'', 0),
    (23, N'Backups', N'restore_test_every_days', N'Test each database again after', N'', N'int', 1, 365, N'days', 0),
    (24, N'Backups', N'restore_test_max_minutes', N'Start no new test restore after', N'Counted from the start of the nightly run.', N'int', 10, 1440, N'minutes', 0),
    (25, N'Backups', N'restore_test_max_gb', N'Largest database to test', N'Larger ones are listed as not covered.', N'int', 1, 65536, N'GB', 0),
    (30, N'Alerts', N'alert_dedup_window_minutes', N'Repeat an unchanged alert after', N'An emergency is repeated at least every hour.', N'int', 5, 1440, N'minutes', 0),
    (31, N'Alerts', N'notify_max_age_minutes', N'Bundle alerts that could not be sent within', N'They are sent as one summary instead of a flood of old messages.', N'int', 15, 10080, N'minutes', 0),
    (32, N'Alerts', N'morning_email_enabled', N'Morning report by email', N'Decisions that wait for you, open problems, what aDBA did and what it does not cover.', N'bool', 0, 1, N'', 0),
    (33, N'Alerts', N'morning_email_hour', N'Send reports from', N'Server time, 0 to 23. The change report goes out at the same hour.', N'int', 0, 23, N'o''clock', 0),
    (34, N'Alerts', N'change_report_day', N'Day of the weekly change report', N'1 is Monday and 7 is Sunday. 0 never sends it. Nothing is sent for a week without changes.', N'int', 0, 7, N'', 0),
    (35, N'Alerts', N'change_result_messages', N'Tell me how an approved change turned out', N'A message when a change that a person approved or asked for has run, failed or was dropped.', N'bool', 0, 1, N'', 0),
    (40, N'History kept', N'metric_sample_retention_days', N'Measurements', N'The normal range of each measurement is learned from the last 28 days.', N'int', 28, 400, N'days', 0),
    (41, N'History kept', N'outbound_retention_days', N'Sent alerts', N'', N'int', 7, 3650, N'days', 0),
    (42, N'History kept', N'change_retention_days', N'Finished changes', N'0 keeps them for good. The record of what ran, in adba.remediation_audit, is always kept.', N'int', 0, 3650, N'days', 0),
    (50, N'Central view', N'fleet_stale_after_minutes', N'Alert when a server has not reported for', N'', N'int', 5, 1440, N'minutes', 1),
    (51, N'Central view', N'fleet_checks_stale_minutes', N'Alert when a server''s checks have been idle for', N'', N'int', 10, 1440, N'minutes', 1),
    (52, N'Central view', N'fleet_alert_repeat_minutes', N'Repeat that alert after', N'0 sends it once only.', N'int', 0, 10080, N'minutes', 1)
) s (sort_order, section, setting_key, label, help, value_type, min_value, max_value, unit, central_only)
LEFT JOIN adba.config c ON c.config_key = s.setting_key;
GO
