/*
  Seed.Config.sql — idempotent seed of safe, non-secret default config keys.
  Included by Script.PostDeployment.sql via :r. Safe to run repeatedly: the MERGE
  inserts any missing default key and (deliberately) does NOT overwrite an operator's
  edited value on re-publish.

  SECURITY (ADR-010): NO SECRETS HERE. No webhook URLs, SMTP creds, HMAC keys, tokens.
  NO instance-specific environment values (servers, mail server, email addresses) are
  seeded — those are set at install time, not committed defaults. The keys below are
  reconciled from the legacy aDBA-Configuration/aDBAConfig.json (behaviour flags only),
  fixing the casing and type issues in the move to config-as-data.
*/

-- The morning report used to run at a fixed time. Keep the hour somebody chose for it.
INSERT INTO [adba].[config] ([config_key], [config_value], [data_type], [description], [is_secret_ref])
SELECT N'morning_email_hour', CONVERT(NVARCHAR (10), TRY_CONVERT(INT, c.config_value) / 100), N'int', N'Hour (0-23, server time) from which the morning report and the change report are sent (adba.usp_send_due_reports).', 0
FROM [adba].[config] c
WHERE c.config_key = N'job_digest_daily_time' AND TRY_CONVERT(INT, c.config_value) BETWEEN 0 AND 2359
  AND NOT EXISTS (SELECT 1 FROM [adba].[config] n WHERE n.config_key = N'morning_email_hour');
DELETE FROM [adba].[config] WHERE config_key = N'job_digest_daily_time';
GO

MERGE [adba].[config] AS tgt
USING (VALUES
        -- key                              value            data_type  description                                                          is_secret_ref
        (N'node_role',                       N'standalone',   N'string', N'Role of this node: standalone | agent | central (ADR-003).',        0),
        (N'server_label',                    N'',             N'string', N'Name for this server in messages. Empty uses its real name.',        0),
        (N'server_environment',              N'Development',  N'string', N'Logical environment label for this install.',                        0),
        (N'install_sqlwatch',                N'true',         N'bool',   N'Whether the embedded SQLWATCH subset is active (legacy InstallSQLWatch).', 0),
        (N'install_maintenance_solution',    N'true',         N'bool',   N'Install Ola Hallengren maintenance solution (legacy key).',          0),
        (N'schedule_maintenance_jobs',       N'true',         N'bool',   N'Schedule maintenance jobs (legacy ScheduleMaintenanceSolutionJobs).',0),
        (N'maintenance_solution_schedule',   N'WeeklyFull',   N'string', N'Maintenance job schedule (legacy MaintenanceSolutionJobSchedule).',  0),
        (N'maintenance_job_prefix',          N'aDBA - ',      N'string', N'Prefix applied to created Agent jobs (legacy MaintenanceJobPrefix).',0),
        (N'notify_mode',                     N'local',        N'string', N'Notification routing mode: local | central (ARCHITECTURE §6).',      0),
        -- Remediation engine cadence (breach -> dispatch bridge + worker drain). Operator-tunable.
        (N'remediation_reopen_after_minutes',N'60',           N'int',    N'How long a SAFE_AUTO dispatch counts as still-open for idempotency (adba.usp_process_remediations).', 0),
        (N'retry_job_names',                 N'',             N'string', N'Agent jobs that are safe to start again after a failure, separated by ; . aDBA''s own jobs always are. Name only jobs that can run twice without harm.', 0),
        (N'approved_action_max_wait_days',   N'8',            N'int',    N'Days an approved fix may wait for its maintenance window before it is closed unrun (adba.usp_remediation_worker).', 0),
        (N'refused_change_pause_days',       N'7',            N'int',    N'Days before a change that a person denied or cancelled may be proposed again (adba.usp_process_remediations).', 0),
        -- Detect->notify alert bridge (canon §3). Window in which a same-cycle remediation_audit
        -- outcome modulates the alert tier, and the window an unchanged alert self-suppresses.
        (N'alert_modulation_window_minutes', N'15',           N'int',    N'How recent a remediation_audit outcome counts as "this cycle" for canon §3 alert modulation (adba.usp_process_alerts).', 0),
        (N'alert_dedup_window_minutes',      N'240',          N'int',    N'How long an enqueued/sent alert suppresses an UNCHANGED repeat; at most 60 for an Emergency (adba.usp_process_alerts).', 0),
        -- aDBA Agent-job schedule cadences (minutes), consumed by Install-aDBA.ps1 when it
        -- (re)creates the scheduled jobs. Non-secret behaviour defaults; install-time overridable.
        (N'job_collectors_interval_minutes', N'1',            N'int',    N'aDBA - Collectors job cadence (minutes): drive the SQLWATCH logger/Broker collectors.', 0),
        (N'job_processchecks_interval_minutes',N'5',          N'int',    N'aDBA - ProcessChecks job cadence (minutes): evaluate checks + dispatch remediations.', 0),
        (N'job_worker_interval_minutes',     N'1',            N'int',    N'aDBA - RemediationWorker job cadence (minutes): drain the remediation queue.', 0),
        (N'job_baseline_interval_minutes',   N'60',           N'int',    N'aDBA - BaselineRefresh job cadence (minutes): recompute adaptive baselines.', 0),
        -- Notification fabric cadences (ADR-007/008). Non-secret behaviour defaults.
        (N'job_notify_interval_minutes',     N'1',            N'int',    N'aDBA - Notify job cadence (minutes): consume ADBA_NOTIFY + drain the sender.', 0),
        (N'job_escalation_interval_minutes', N'5',            N'int',    N'aDBA - Escalation job cadence (minutes): ack/SLA breach -> escalate/re-page.', 0),
        (N'job_metadata_interval_minutes',   N'60',           N'int',    N'aDBA - MetadataRefresh job cadence (minutes): refresh object lists + per-database checks.', 0),
        (N'job_housekeeping_daily_time',     N'0530',         N'string', N'aDBA - Housekeeping daily run time (HHmm, server-local): expire old data + aDBA backups.', 0),
        -- Central view (ADR-003). The first runs on agent and central servers, the rest on central only.
        (N'job_rollup_interval_minutes',     N'5',            N'int',    N'aDBA - Rollup job cadence (minutes): send this server''s summary to the central server.', 0),
        (N'job_fleetwatch_interval_minutes', N'2',            N'int',    N'aDBA - FleetWatch job cadence (minutes): look for servers that stopped reporting.', 0),
        (N'fleet_stale_after_minutes',       N'15',           N'int',    N'Minutes without a summary before a server counts as stopped. Can be set per server.', 0),
        (N'fleet_checks_stale_minutes',      N'60',           N'int',    N'Minutes a reporting server''s own checks may be idle before that is an alert.', 0),
        (N'fleet_alert_repeat_minutes',      N'240',          N'int',    N'Minutes before a server that is still stopped is alerted again. 0 = once only.', 0),
        (N'rollup_inbox_retention_days',     N'14',           N'int',    N'Days the receipt log of summaries is kept (adba.usp_housekeeping).', 0),
        (N'fleet_score_retention_days',      N'400',          N'int',    N'Days the daily score of each server is kept (adba.usp_housekeeping).', 0),
        -- An alert that could not be sent within this time is closed and reported in one summary.
        (N'notify_max_age_minutes',          N'240',          N'int',    N'Minutes an unsent alert stays current; older ones are closed and sent as one summary per channel.', 0),
        (N'outbound_retention_days',         N'90',           N'int',    N'Days sent and closed notifications are kept (adba.usp_housekeeping).', 0),
        (N'change_retention_days',           N'730',          N'int',    N'Days finished changes are kept (adba.usp_housekeeping). 0 = never delete.', 0),
        (N'metric_sample_retention_days',    N'35',           N'int',    N'Days metric samples are kept; must cover the longest baseline window (28 days).', 0),
        -- run_backup limits (adba.usp_run_backup / adba.usp_backup_cleanup).
        (N'backup_retention_days',           N'7',            N'int',    N'Days aDBA keeps its OWN backups; the newest good full before that is kept too. 0 = never delete.', 0),
        (N'backup_min_free_mb',              N'5120',         N'int',    N'Free space (MB) that must remain on the backup destination after a run_backup.', 0),
        -- Test restores (adba.usp_test_restore). Off until switched on: they need disk space and time.
        (N'restore_test_enabled',            N'false',        N'bool',   N'Restore a copy of each database from its newest full backup, check it, and drop the copy.', 0),
        (N'restore_test_every_days',         N'30',           N'int',    N'Days before a database is due for another test restore. B4 alerts after 60 days without a pass.', 0),
        (N'restore_test_max_minutes',        N'120',          N'int',    N'Minutes after which no further test restore is started in the same run.', 0),
        (N'restore_test_max_gb',             N'200',          N'int',    N'Largest database (GB) to test. Larger ones are listed as a monitoring gap in the report.', 0),
        (N'restore_test_folder',             N'',             N'string', N'Folder on the server for the restored copy. Empty = the default data folder.', 0),
        (N'job_restoretest_daily_time',      N'0230',         N'string', N'aDBA - RestoreTest daily run time (HHmm, server-local).', 0),
        -- Reports by email (adba.usp_send_due_reports) and the outcome of approved changes.
        (N'morning_email_enabled',           N'true',         N'bool',   N'Send the morning report (adba.usp_build_digest).', 0),
        (N'morning_email_hour',              N'7',            N'int',    N'Hour (0-23, server time) from which the morning report and the change report are sent (adba.usp_send_due_reports).', 0),
        (N'change_report_day',               N'1',            N'int',    N'Day of the weekly change report: 1 = Monday to 7 = Sunday, 0 = never (adba.usp_build_change_report).', 0),
        (N'change_result_messages',          N'true',         N'bool',   N'Send a message when a change that a person approved or asked for has run, failed or was dropped (adba.usp_change_notices).', 0),
        -- Magic-link approval endpoint base URL the SENDER embeds in actionable messages.
        -- NON-SECRET (it is the public/LAN address operators click). The HMAC signing key
        -- that protects the token is NOT here — it lives in the sender''s local secret store.
        (N'approval_endpoint_base_url',      N'http://localhost:8615/', N'string', N'Base URL of the aDBA approval endpoint the sender embeds in magic-links (non-secret).', 0),
        (N'notify_token_ttl_minutes',        N'1440',         N'int',    N'Magic-link token time-to-live (minutes) the sender mints (default 24h).', 0)
      ) AS src ([config_key], [config_value], [data_type], [description], [is_secret_ref])
    ON tgt.[config_key] = src.[config_key]
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([config_key], [config_value], [data_type], [description], [is_secret_ref])
    VALUES (src.[config_key], src.[config_value], src.[data_type], src.[description], src.[is_secret_ref]);
GO
