<#
.SYNOPSIS
    What the app and the health report read from the aDBA database, and how the app changes it.

.DESCRIPTION
    Reads are plain SELECTs. Every change goes through one stored procedure from a fixed list
    (Invoke-aDBAAppProcedure), which checks the values and records who made it. Values always
    travel as typed parameters. This module holds no connection and shows nothing.
#>

Set-StrictMode -Version Latest

# Per-day state of every enabled check for the last 14 days, plus when each last passed.
# Read-only, and separate from the proc so the page also works against an aDBA database
# whose installed usp_health_report predates it.
$script:HistoryQuery = @'
SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
WITH span AS
(
    SELECT check_id, first_seen_utc = MIN(snapshot_time),
           last_ok_utc = MAX(CASE WHEN check_status = 'OK' THEN snapshot_time END)
    FROM dbo.sqlwatch_logger_check WHERE sql_instance = @inst GROUP BY check_id
),
recent AS
(
    SELECT check_id, check_status, day_utc = CONVERT(DATE, snapshot_time),
           rn = ROW_NUMBER() OVER (PARTITION BY check_id, CONVERT(DATE, snapshot_time) ORDER BY snapshot_time DESC),
           worst = MAX(CASE check_status WHEN 'CRITICAL' THEN 3 WHEN 'WARNING' THEN 2 WHEN 'OK' THEN 1 ELSE 0 END)
                   OVER (PARTITION BY check_id, CONVERT(DATE, snapshot_time))
    FROM dbo.sqlwatch_logger_check
    WHERE sql_instance = @inst AND snapshot_time >= DATEADD(DAY, -13, CONVERT(DATE, SYSUTCDATETIME()))
)
SELECT r.check_id, m.canon_ref, m.domain, m.severity, cfg.check_name, r.day_utc,
       last_status = r.check_status,
       worst_status = CASE r.worst WHEN 3 THEN 'CRITICAL' WHEN 2 THEN 'WARNING' WHEN 1 THEN 'OK' ELSE 'UNKNOWN' END,
       s.last_ok_utc, s.first_seen_utc
FROM recent r
JOIN dbo.sqlwatch_config_check cfg ON cfg.check_id = r.check_id AND cfg.check_enabled = 1
JOIN span s ON s.check_id = r.check_id
CROSS APPLY
(
    SELECT TOP (1) cm.canon_ref, cm.domain, cm.severity
    FROM adba.check_meta cm
    WHERE cm.enabled = 1
      AND (cm.check_id = r.check_id OR (cfg.check_template_id IS NOT NULL AND cm.check_template_id = cfg.check_template_id))
    ORDER BY CASE WHEN cm.check_id = r.check_id THEN 0 ELSE 1 END
) m
WHERE r.rn = 1
ORDER BY m.canon_ref, r.check_id, r.day_utc;
'@


# What aDBA did in the last week, or plans, about each check, and what people asked for. A fix that
# waits for its window has no change request yet, only 'deferred' rows in the audit. After a failed
# backup or integrity check, adba.usp_process_remediations leaves that database alone for a while.
$script:CheckChangesQuery = @'
SET NOCOUNT ON;
WITH c AS
(
    SELECT cr.change_id, cr.action_code, cr.state, cr.trigger_ref, cr.closed_utc, cr.closed_by, cr.closed_note, seen_utc = cr.modified_utc,
           manual_ref = CASE WHEN cr.trigger_ref NOT LIKE N'manual:%' THEN NULL
                             WHEN cr.action_code = N'run_backup' THEN CASE WHEN JSON_VALUE(cr.params, N'$.backup_type') = N'log' THEN N'B2' ELSE N'B1' END
                             WHEN cr.action_code = N'run_checkdb' THEN N'C1' WHEN cr.action_code = N'update_statistics' THEN N'J1'
                             WHEN cr.action_code = N'index_rebuild' THEN N'J2' WHEN cr.action_code = N'grow_file' THEN N'D1' END,
           retry_utc = CASE WHEN cr.state = N'failed' AND cr.trigger_ref LIKE N'chk:%' THEN
                            CASE cr.action_code WHEN N'run_checkdb' THEN DATEADD(HOUR, 20, cr.closed_utc)
                                                WHEN N'run_backup' THEN DATEADD(MINUTE, ISNULL(TRY_CONVERT(INT, (SELECT config_value FROM adba.config
                                                     WHERE config_key = N'remediation_reopen_after_minutes')), 60), cr.closed_utc) END END,
           must_wait = CONVERT(BIT, NULL)
    FROM adba.change_request cr
    WHERE (cr.trigger_ref LIKE N'chk:%' OR cr.trigger_ref LIKE N'manual:%') AND (cr.closed_utc IS NULL OR cr.closed_utc > DATEADD(DAY, -7, SYSUTCDATETIME()))
    UNION ALL
    SELECT NULL, p.action_code, N'planned', p.trigger_ref, NULL, NULL, NULL, p.last_utc, NULL, NULL, w.must_wait FROM
    (
        SELECT ra.action_code, ra.trigger_ref, last_utc = MAX(ra.started_utc)
        FROM adba.remediation_audit ra
        WHERE ra.outcome = N'deferred' AND ra.trigger_ref LIKE N'chk:%' AND ra.started_utc > DATEADD(DAY, -1, SYSUTCDATETIME())
        GROUP BY ra.action_code, ra.trigger_ref
    ) p
    CROSS APPLY adba.ufn_approved_action_wait(
        (SELECT action_code = p.action_code FOR JSON PATH, WITHOUT_ARRAY_WRAPPER), @@SERVERNAME, CONVERT(DATETIME2(0), SYSDATETIME())) w
    WHERE NOT EXISTS (SELECT 1 FROM adba.change_request x
                      WHERE x.action_code = p.action_code AND x.trigger_ref = p.trigger_ref AND (x.closed_utc IS NULL OR x.requested_utc >= p.last_utc))
)
SELECT c.*, canon_ref = COALESCE(c.manual_ref, LEFT(r.ref, CHARINDEX(N':', r.ref + N':') - 1))
FROM c CROSS APPLY (SELECT ref = SUBSTRING(c.trigger_ref, 5, 256)) r
ORDER BY CASE WHEN c.closed_utc IS NULL THEN 0 ELSE 1 END, c.seen_utc DESC;
'@

# Ages are worked out on the server, because msdb and DBCC keep its local time.
$script:ProtectionQuery = @'
SELECT name, state_desc, recovery_model_desc, is_secondary, takes_backups, size_mb,
       full_age_min    = DATEDIFF(MINUTE, last_full_backup, GETDATE()),
       log_age_min     = DATEDIFF(MINUTE, last_log_backup, GETDATE()),
       checkdb_age_min = DATEDIFF(MINUTE, last_good_checkdb, GETDATE())
FROM adba.vw_database_protection
ORDER BY name;
'@

# The jobs behind the "Agent job failures" finding, by the same rule as that check (G1).
$script:FailedJobsQuery = @'
SELECT j.name, t.failed_at
FROM msdb.dbo.sysjobhistory h
JOIN msdb.dbo.sysjobs j ON j.job_id = h.job_id
CROSS APPLY (SELECT failed_at = CONVERT(DATETIME, CONVERT(CHAR(8), h.run_date), 112)
                    + CONVERT(DATETIME, STUFF(STUFF(RIGHT(CONCAT('00000', h.run_time), 6), 5, 0, ':'), 3, 0, ':'))) t
WHERE h.step_id = 0 AND h.run_status = 0
  AND NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobhistory later
                  WHERE later.job_id = h.job_id AND later.step_id = 0 AND later.instance_id > h.instance_id)
  AND t.failed_at > DATEADD(HOUR, -24, GETDATE())
ORDER BY h.instance_id DESC;
'@

function Get-QueryTable {
    param([System.Data.SqlClient.SqlConnection]$Connection, [string]$Query, [hashtable]$Params, [int]$TimeoutSeconds = 60)
    $cmd = $Connection.CreateCommand()
    $cmd.CommandText = $Query
    $cmd.CommandTimeout = $TimeoutSeconds
    if ($Params) { foreach ($k in $Params.Keys) { [void]$cmd.Parameters.AddWithValue("@$k", $Params[$k]) } }
    $table = [System.Data.DataTable]::new()
    [void][System.Data.SqlClient.SqlDataAdapter]::new($cmd).Fill($table)
    return , $table
}

function Get-aDBAHealthData {
    <#
    .SYNOPSIS
        Everything the health page shows: Report (usp_health_report), History, Changes, Protection and FailedJobs.
    .DESCRIPTION
        All but the first are extras. One that cannot be read, because the database is older or the
        login may not see it, is $null and named in Warnings, and the page leaves it out.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Data.SqlClient.SqlConnection]$Connection,
        [int]$RemediationLookbackHours = 24
    )
    $cmd = $Connection.CreateCommand()
    $cmd.CommandText = 'EXEC adba.usp_health_report @RemediationLookbackHours = @lookback;'
    $cmd.CommandTimeout = 60
    [void]$cmd.Parameters.AddWithValue('@lookback', $RemediationLookbackHours)
    $report = [System.Data.DataSet]::new()
    [void][System.Data.SqlClient.SqlDataAdapter]::new($cmd).Fill($report)
    if ($report.Tables.Count -lt 6) {
        throw ("adba.usp_health_report returned {0} result set(s), expected at least 6. Is the installed DACPAC up to date?" -f $report.Tables.Count)
    }
    $extra = @{ History = $null; Changes = $null; Protection = $null; FailedJobs = $null }
    $warnings = [System.Collections.Generic.List[string]]::new()
    foreach ($part in @(@('History', $script:HistoryQuery), @('Changes', $script:CheckChangesQuery), @('Protection', $script:ProtectionQuery), @('FailedJobs', $script:FailedJobsQuery))) {
        try { $extra[$part[0]] = Get-QueryTable -Connection $Connection -Query $part[1] }
        catch { $warnings.Add("$($part[0]) is unavailable, so the page leaves it out: $($_.Exception.Message)") }
    }
    return [pscustomobject]@{ Report = $report; History = $extra.History; Changes = $extra.Changes; Protection = $extra.Protection; FailedJobs = $extra.FailedJobs; Warnings = $warnings }
}

# --- The app's pages --------------------------------------------------------------------

# Everything on the queue that has not finished, whichever version of aDBA put it there.
$script:ScheduledQuery = @'
SELECT change_id   = TRY_CONVERT(BIGINT, JSON_VALUE(q.action_exec, N'$.change_id')),
       action_code = JSON_VALUE(q.action_exec, N'$.action_code'),
       trigger_ref = JSON_VALUE(q.action_exec, N'$.trigger_ref'),
       cr.target_ref, cr.requested_by, a.approver, is_running = CASE WHEN q.exec_status IS NULL THEN 0 ELSE 1 END,
       w.must_wait, next_window_utc = w.next_open_utc
FROM dbo.sqlwatch_meta_action_queue q
CROSS APPLY adba.ufn_approved_action_wait(q.action_exec, q.sql_instance, CONVERT(DATETIME2(0), SYSDATETIME())) w
LEFT JOIN adba.change_request cr ON cr.change_id = TRY_CONVERT(BIGINT, JSON_VALUE(q.action_exec, N'$.change_id'))
LEFT JOIN adba.approval a ON a.approval_id = TRY_CONVERT(BIGINT, JSON_VALUE(q.action_exec, N'$.approval_id'))
WHERE q.action_exec_type = N'ADBA_REMEDIATE' AND (q.exec_status IS NULL OR q.exec_status = N'PROCESSING')
ORDER BY is_running DESC, q.queue_item_id;
'@

$script:PlannedQuery = @'
SELECT p.action_code, p.trigger_ref, p.last_utc, w.must_wait, next_window_utc = w.next_open_utc
FROM
(
    SELECT ra.action_code, ra.trigger_ref, last_utc = MAX(ra.started_utc)
    FROM adba.remediation_audit ra
    WHERE ra.outcome = N'deferred' AND ra.started_utc > DATEADD(DAY, -1, SYSUTCDATETIME())
    GROUP BY ra.action_code, ra.trigger_ref
) p
CROSS APPLY adba.ufn_approved_action_wait(
    (SELECT action_code = p.action_code FOR JSON PATH, WITHOUT_ARRAY_WRAPPER), @@SERVERNAME, CONVERT(DATETIME2(0), SYSDATETIME())) w
WHERE NOT EXISTS (SELECT 1 FROM adba.change_request x
                  WHERE x.action_code = p.action_code AND x.trigger_ref = p.trigger_ref AND (x.closed_utc IS NULL OR x.requested_utc >= p.last_utc))
ORDER BY p.last_utc DESC;
'@

$script:ClosedQuery = @'
SELECT TOP (100) cr.change_id, cr.action_code, cr.target_ref, cr.trigger_ref, cr.state, cr.requested_by, cr.closed_by, cr.closed_note, cr.closed_utc,
       approver = a.approver
FROM adba.change_request cr
LEFT JOIN adba.approval a ON a.approval_id = cr.approval_id
WHERE cr.closed_utc IS NOT NULL
ORDER BY cr.closed_utc DESC;
'@

$script:ChangeQuery = @'
SELECT cr.*, approval_status = a.status, a.approver, a.decided_utc, i.severity,
       check_name = (SELECT TOP (1) vc.check_name FROM adba.vw_check_catalog vc
                     WHERE cr.trigger_ref LIKE N'chk:' + vc.canon_ref + N':%' OR cr.trigger_ref = N'chk:' + vc.canon_ref),
       detects    = (SELECT TOP (1) vc.detects FROM adba.vw_check_catalog vc
                     WHERE cr.trigger_ref LIKE N'chk:' + vc.canon_ref + N':%' OR cr.trigger_ref = N'chk:' + vc.canon_ref),
       w.must_wait, next_window_utc = w.next_open_utc,
       can_cancel = CONVERT(BIT, CASE WHEN cr.state = N'scheduled' THEN 1 ELSE 0 END)
FROM adba.change_request cr
LEFT JOIN adba.approval a ON a.approval_id = cr.approval_id
LEFT JOIN adba.incident i ON i.incident_id = cr.incident_id
CROSS APPLY adba.ufn_approved_action_wait(
    (SELECT action_code = cr.action_code, params = JSON_QUERY(cr.params) FOR JSON PATH, WITHOUT_ARRAY_WRAPPER),
    cr.sql_instance, CONVERT(DATETIME2(0), SYSDATETIME())) w
WHERE cr.change_id = @id;
'@

$script:ChangeTimelineQuery = @'
SELECT outcome, actor, started_utc, completed_utc, error_text, guard_results, before_snapshot, after_snapshot
FROM adba.remediation_audit WHERE change_id = @id ORDER BY audit_id;
'@

# One ledger from three: what ran, who decided, who changed a setting. The rows a publish writes
# about its own catalogue are left out.
$script:ActivityQuery = @'
SELECT TOP (500) x.* FROM
(
    SELECT at_utc = ra.started_utc, kind = N'fix', subject = ra.action_code, target = ra.trigger_ref, ra.change_id,
           result = CASE WHEN ra.outcome = N'success' AND ra.completed_utc IS NULL THEN N'queued'
                         WHEN ra.outcome = N'success' AND sk.reason IS NOT NULL THEN N'not_needed'
                         WHEN ra.outcome = N'blocked' AND ra.completed_utc IS NOT NULL THEN N'cancelled'
                         WHEN ra.outcome = N'blocked' THEN N'asked' ELSE ra.outcome END,
           actor = ra.actor, detail = CASE WHEN ra.outcome = N'failed' OR (ra.outcome <> N'deferred' AND ra.completed_utc IS NOT NULL) THEN COALESCE(ra.error_text, sk.reason) END,
           old_value = CONVERT(NVARCHAR (MAX), NULL), new_value = CONVERT(NVARCHAR (MAX), NULL)
    FROM adba.remediation_audit ra
    CROSS APPLY (SELECT reason = CASE WHEN ISJSON(ra.after_snapshot) = 1 THEN JSON_VALUE(ra.after_snapshot, N'$.skipped') END) sk
    WHERE ra.started_utc >= DATEADD(DAY, -@days, SYSUTCDATETIME())
    UNION ALL
    SELECT a.decided_utc, N'decision', a.action_code, cr.trigger_ref, cr.change_id,
           CASE WHEN a.status = N'rejected' THEN N'denied' ELSE N'approved' END, a.approver, CASE WHEN a.status = N'rejected' THEN cr.closed_note END, NULL, NULL
    FROM adba.approval a
    LEFT JOIN adba.change_request cr ON cr.approval_id = a.approval_id
    WHERE a.decided_utc >= DATEADD(DAY, -@days, SYSUTCDATETIME()) AND a.status IN (N'consumed', N'approved', N'rejected')
    UNION ALL
    SELECT ca.changed_utc, N'setting', ca.object_kind, COALESCE(s.label, vc.check_name, ca.action_code), NULL,
           ca.column_name, ca.actor, NULL, ca.old_value, ca.new_value
    FROM adba.catalog_audit ca
    LEFT JOIN adba.vw_setting s ON ca.object_kind = N'config' AND s.setting_key = ca.action_code
    LEFT JOIN adba.vw_check_catalog vc ON ca.object_kind = N'check' AND vc.canon_ref = ca.action_code
    WHERE ca.changed_utc >= DATEADD(DAY, -@days, SYSUTCDATETIME())
      AND NOT (ca.actor = N'aDBA publish' AND ca.column_name IN (N'service_impact', N'validation_requirement', N'change_class', N'auto_allowed'))
) x
WHERE @kind = N'all' OR x.kind = @kind OR (@kind = N'fix' AND x.kind = N'decision')
ORDER BY x.at_utc DESC;
'@

$script:SettingsQueries = [ordered]@{
    Server   = @'
SELECT mode = (SELECT config_value FROM adba.config WHERE config_key = N'remediation_mode'),
       backup_folder = (SELECT config_value FROM adba.config WHERE config_key = N'backup_destination'),
       link_address = (SELECT config_value FROM adba.config WHERE config_key = N'approval_endpoint_base_url'),
       retry_jobs = (SELECT config_value FROM adba.config WHERE config_key = N'retry_job_names'),
       node_role = (SELECT config_value FROM adba.config WHERE config_key = N'node_role'),
       can_change = ISNULL(HAS_PERMS_BY_NAME(N'adba.usp_set_config', N'OBJECT', N'EXECUTE'), 0),
       server_time = SYSDATETIME(), login_name = ORIGINAL_LOGIN(), is_open = wr.is_open, next_window_utc = wr.next_open_utc,
       quiet_name = (SELECT q.name FROM adba.maintenance_window q WHERE q.window_id = wr.quiet_window_id),
       quiet_once = (SELECT COUNT(*) FROM adba.maintenance_window q WHERE q.window_id = wr.quiet_window_id AND q.active_to_date IS NOT NULL)
FROM adba.ufn_window_resolve(CONVERT(DATETIME2(0), SYSDATETIME()), NULL, N'instance') wr;
'@
    Actions  = 'SELECT action_code, display_name, tier, enabled, requires_window, auto_allowed FROM adba.action_catalog WHERE available_mi = 1 OR CONVERT(INT, SERVERPROPERTY(N''EngineEdition'')) <> 8 ORDER BY auto_allowed DESC, action_code;'
    # Quiet periods from the quiet button leave a dated row each; the past ones are history.
    Windows  = @'
SELECT window_id, name, window_type, days_of_week, start_time, end_time, active_from_date, active_to_date, enabled, modified_by, modified_utc
FROM adba.maintenance_window
WHERE active_to_date IS NULL OR (active_to_date >= DATEADD(DAY, -1, CONVERT(DATE, SYSDATETIME())) AND (enabled = 1 OR window_type <> N'quiet'))
ORDER BY window_type DESC, name;
'@
    Checks   = 'SELECT canon_ref, domain, check_name, detects, severity, escalation_tier, check_enabled FROM adba.vw_check_catalog WHERE meta_enabled = 1 ORDER BY domain, canon_ref;'
    Routes   = 'SELECT escalation_tier, channel, enabled FROM adba.notification_route ORDER BY channel, escalation_tier;'
    Values   = 'SELECT sort_order, section, setting_key, label, help, value_type, min_value, max_value, unit, central_only, config_value, modified_utc, modified_by FROM adba.vw_setting ORDER BY sort_order;'
    Programs = 'SELECT p.[value] FROM adba.guard_definition g CROSS APPLY OPENJSON(g.config_json, N''$.allowed_apps'') p WHERE g.guard_name = N''app_allowlist'' ORDER BY p.[value];'
    Risks    = @'
SELECT ar.acceptance_id, ar.check_name, ar.canon_ref, ar.reason, ar.accepted_by, ar.accepted_utc, ar.expires_utc
FROM adba.vw_accepted_risk ar ORDER BY ar.expires_utc;
'@
}

function Invoke-WithConnection {
    param([string]$ConnectionString, [scriptblock]$Script)
    $conn = [System.Data.SqlClient.SqlConnection]::new($ConnectionString)
    try {
        $conn.Open()
        return , (& $Script $conn)
    }
    finally { $conn.Dispose() }
}

function Get-aDBAAppHealth {
    <# Get-aDBAHealthData on its own connection. #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ConnectionString)
    return Invoke-WithConnection -ConnectionString $ConnectionString -Script { param($c) Get-aDBAHealthData -Connection $c }
}

function Get-aDBAAppChanges {
    <# The Changes page besides pending requests: Scheduled, Planned and Closed. #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ConnectionString)
    return Invoke-WithConnection -ConnectionString $ConnectionString -Script {
        param($c)
        [pscustomobject]@{
            Scheduled = Get-QueryTable -Connection $c -Query $script:ScheduledQuery
            Planned   = Get-QueryTable -Connection $c -Query $script:PlannedQuery
            Closed    = Get-QueryTable -Connection $c -Query $script:ClosedQuery
        }
    }
}

function Get-aDBAAppChange {
    <# One change and its timeline. Change is $null when there is none with that id. #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'ChangeId', Justification = 'Used inside the script block.')]
    param([Parameter(Mandatory = $true)][string]$ConnectionString, [Parameter(Mandatory = $true)][long]$ChangeId)
    return Invoke-WithConnection -ConnectionString $ConnectionString -Script {
        param($c)
        $rows = Get-QueryTable -Connection $c -Query $script:ChangeQuery -Params @{ id = $ChangeId }
        [pscustomobject]@{
            Change   = $(if ($rows.Rows.Count -gt 0) { $rows.Rows[0] })
            Timeline = Get-QueryTable -Connection $c -Query $script:ChangeTimelineQuery -Params @{ id = $ChangeId }
        }
    }
}

function Get-aDBAAppDatabase {
    <# Names of the databases a change can be raised for. #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ConnectionString)
    return Invoke-WithConnection -ConnectionString $ConnectionString -Script {
        param($c)
        Get-QueryTable -Connection $c -Query 'SELECT name FROM adba.vw_user_database WHERE state_desc = N''ONLINE'' ORDER BY name;'
    }
}

function Get-aDBAAppActivity {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Days', Justification = 'Used inside the script block.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Kind', Justification = 'Used inside the script block.')]
    param([Parameter(Mandatory = $true)][string]$ConnectionString, [int]$Days = 7, [ValidateSet('all', 'fix', 'setting')][string]$Kind = 'all')
    return Invoke-WithConnection -ConnectionString $ConnectionString -Script {
        param($c)
        Get-QueryTable -Connection $c -Query $script:ActivityQuery -Params @{ days = $Days; kind = $Kind }
    }
}

function Get-aDBAAppSettings {
    <# Every table on the Settings page, by name. #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ConnectionString)
    return Invoke-WithConnection -ConnectionString $ConnectionString -Script {
        param($c)
        $all = @{}
        foreach ($name in $script:SettingsQueries.Keys) { $all[$name] = Get-QueryTable -Connection $c -Query $script:SettingsQueries[$name] }
        $all
    }
}

function Get-aDBAAppCheck {
    <# The check behind a finding, for the accept-risk page; no rows when there is none. #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'CheckId', Justification = 'Used inside the script block.')]
    param([Parameter(Mandatory = $true)][string]$ConnectionString, [Parameter(Mandatory = $true)][long]$CheckId)
    return Invoke-WithConnection -ConnectionString $ConnectionString -Script {
        param($c)
        Get-QueryTable -Connection $c -Params @{ id = $CheckId } -Query @'
SELECT TOP (1) cfg.check_id, cfg.check_name, m.canon_ref, m.detects, m.severity
FROM dbo.sqlwatch_config_check cfg
JOIN adba.check_meta m ON m.check_id = cfg.check_id OR (cfg.check_template_id IS NOT NULL AND m.check_template_id = cfg.check_template_id)
WHERE cfg.check_id = @id;
'@
    }
}

# The only procedures the app may call here, with their parameters. Approvals are decided in
# Start-aDBAApp.ps1, because they need the token.
$script:Procedures = @{
    usp_change_raise         = @{ action_code = 'NVarChar:64'; reason = 'NVarChar:1000'; database_name = 'NVarChar:128'; schema_name = 'NVarChar:128'
                                  object_name = 'NVarChar:128'; index_name = 'NVarChar:128'; file_name = 'NVarChar:128'; new_size_mb = 'Int'; backup_type = 'NVarChar:10'; run_now = 'Bit' }
    usp_change_cancel        = @{ change_id = 'BigInt'; reason = 'NVarChar:1000' }
    usp_set_remediation_mode = @{ mode = 'NVarChar:30' }
    usp_set_action           = @{ action_code = 'NVarChar:64'; setting = 'NVarChar:16' }
    usp_set_config           = @{ setting_key = 'NVarChar:128'; value = 'NVarChar:400' }
    usp_set_check            = @{ canon_ref = 'VarChar:8'; enabled = 'Bit' }
    usp_set_route            = @{ escalation_tier = 'NVarChar:16'; channel = 'NVarChar:16'; enabled = 'Bit' }
    usp_set_allowed_programs = @{ programs = 'NVarChar:-1' }
    usp_window_save          = @{ window_id = 'Int'; name = 'NVarChar:128'; window_type = 'NVarChar:16'; days_of_week = 'TinyInt'; start_time = 'Time'
                                  end_time = 'Time'; active_from_date = 'Date'; active_to_date = 'Date'; enabled = 'Bit' }
    usp_quiet_start          = @{ minutes = 'Int'; reason = 'NVarChar:60' }
    usp_quiet_stop           = @{}
    usp_risk_accept          = @{ check_id = 'BigInt'; reason = 'NVarChar:1000'; days = 'Int' }
    usp_risk_revoke          = @{ acceptance_id = 'BigInt' }
}
$script:Outputs = @{ usp_change_raise = @('change_id', 'BigInt', 0); usp_change_cancel = @('result', 'NVarChar', 16) }

function Invoke-aDBAAppProcedure {
    <#
    .SYNOPSIS
        Runs one of the app's procedures as a named person.
    .DESCRIPTION
        Returns Ok, Message and Output. The procedures refuse bad input with error 50100, whose
        text is written for the person at the screen; it comes back as Message. Anything else
        is thrown, because its text may say more about the server than a page should.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ConnectionString,
        [Parameter(Mandatory = $true)][string]$Procedure,
        [hashtable]$Values = @{},
        [Parameter(Mandatory = $true)][string]$Actor
    )
    if (-not $script:Procedures.ContainsKey($Procedure)) { throw "The app does not run '$Procedure'." }
    $spec = $script:Procedures[$Procedure]
    $conn = [System.Data.SqlClient.SqlConnection]::new($ConnectionString)
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = "adba.$Procedure"
        $cmd.CommandType = [System.Data.CommandType]::StoredProcedure
        $who = 'actor'; if ($Procedure -eq 'usp_change_raise') { $who = 'requested_by' }
        $cmd.Parameters.Add("@$who", [System.Data.SqlDbType]::NVarChar, 128).Value = $Actor
        foreach ($name in $Values.Keys) {
            if (-not $spec.ContainsKey($name)) { throw "adba.$Procedure has no parameter '$name'." }
            $type, $size = $spec[$name] -split ':'
            $p = $cmd.Parameters.Add("@$name", [System.Data.SqlDbType]$type)
            if ($size) { $p.Size = [int]$size }
            $p.Value = $(if ($null -eq $Values[$name]) { [System.DBNull]::Value } else { $Values[$name] })
        }
        $out = $null
        if ($script:Outputs.ContainsKey($Procedure)) {
            $o = $script:Outputs[$Procedure]
            $out = $cmd.Parameters.Add("@$($o[0])", [System.Data.SqlDbType]$o[1], $o[2])
            $out.Direction = [System.Data.ParameterDirection]::Output
        }
        try { [void]$cmd.ExecuteNonQuery() }
        catch {
            $sqlError = $_.Exception
            while ($sqlError -and $sqlError -isnot [System.Data.SqlClient.SqlException]) { $sqlError = $sqlError.InnerException }
            if ($sqlError -and $sqlError.Number -eq 50100) { return [pscustomobject]@{ Ok = $false; Message = $sqlError.Errors[0].Message; Output = $null } }
            throw
        }
        return [pscustomobject]@{ Ok = $true; Message = ''; Output = $(if ($out) { $out.Value }) }
    }
    finally { $conn.Dispose() }
}

Export-ModuleMember -Function Get-aDBAHealthData, Get-aDBAAppHealth, Get-aDBAAppChanges, Get-aDBAAppChange, Get-aDBAAppDatabase,
    Get-aDBAAppActivity, Get-aDBAAppSettings, Get-aDBAAppCheck, Invoke-aDBAAppProcedure
