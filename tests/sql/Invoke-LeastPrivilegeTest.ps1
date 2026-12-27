<#
.SYNOPSIS
    Checks that aDBA's limited login and database roles can do their job, and nothing more.

.DESCRIPTION
    Test servers only. Needs a newly published aDBA database and a sysadmin login. Creates the job
    login and three role members with random passwords, and drops them all at the end.

      * Every scheduled detection procedure runs as the job login without an error, and each
        check gives a result wherever it does for an administrator. aDBA records a check that
        lacks a permission as CHECK ERROR and carries on, so only this comparison shows it.
      * No role can write the action catalogue, the configuration or the action queue, or run
        the worker, and only adba_approver can decide a request.

    Exits 1 when any check fails.
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'SaPassword', Justification = 'Throwaway test server.')]
param(
    [Parameter(Mandatory = $true)][string]$ServerName,
    [Parameter(Mandatory = $true)][string]$SaPassword,
    [Parameter(Mandatory = $true)][string]$DatabaseName
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$scripts = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'scripts'
Import-Module (Join-Path $scripts 'aDBASql.psm1') -Force
Import-Module (Join-Path $scripts 'aDBAServiceLogin.psm1') -Force

$admin = [pscredential]::new('sa', [System.Net.NetworkCredential]::new('', $SaPassword).SecurePassword)
$jobLogin = 'aDBA_jobs_test'
$roleLogins = @{ adba_reader = 'aDBA_test_reader'; adba_sender = 'aDBA_test_sender'; adba_approver = 'aDBA_test_approver'; adba_operator = 'aDBA_test_operator' }
$secret = 'aA1!' + [guid]::NewGuid().ToString('N')
$failures = 0

function Assert-That {
    param([bool]$Condition, [string]$Message)
    if ($Condition) { Write-Host "  [pass] $Message" }
    else { $script:failures++; Write-Host "  [FAIL] $Message" }
}

function Invoke-As {
    param([pscredential]$Credential = $admin, [string]$Query, [string]$Db = $DatabaseName)
    Invoke-aDBASqlQuery -SqlInstance $ServerName -SqlCredential $Credential -Database $Db -Query $Query -QueryTimeoutSeconds 180
}

function Assert-Permission {
    param([string]$Role, [string]$Query, [bool]$Allowed)
    $who = [pscredential]::new($roleLogins[$Role], [System.Net.NetworkCredential]::new('', $secret).SecurePassword)
    $denied = $false
    # Roll back, so a statement that is allowed leaves nothing behind.
    try { Invoke-As -Credential $who -Query "SET NOCOUNT ON; BEGIN TRANSACTION; $Query; IF @@TRANCOUNT > 0 ROLLBACK;" | Out-Null }
    catch {
        if ($_.Exception.ToString() -notmatch 'permission was denied') { throw }
        $denied = $true
    }
    Assert-That ($denied -ne $Allowed) "$Role $(if ($Allowed) { 'can' } else { 'cannot' }): $Query"
}

function Get-CheckError {
    # Runs one full detection cycle and returns the checks that could not be evaluated.
    param([string]$RunAs)
    $cycle = @'
EXEC adba.usp_metadata_refresh; EXEC dbo.usp_sqlwatch_logger_performance; EXEC dbo.usp_sqlwatch_logger_requests_and_sessions;
EXEC dbo.usp_sqlwatch_logger_disk_utilisation; EXEC adba.usp_record_availability; EXEC adba.usp_collect_metric_samples; EXEC dbo.usp_sqlwatch_internal_process_checks;
EXEC adba.usp_process_remediations; EXEC adba.usp_process_alerts; EXEC adba.usp_baseline_refresh; EXEC adba.usp_close_stale_notifications;
EXEC adba.usp_process_notifications; EXEC adba.usp_escalation_tick; EXEC adba.usp_build_digest; EXEC adba.usp_build_change_report; EXEC adba.usp_send_due_reports;
'@
    Invoke-As -Query @"
SET NOCOUNT ON;
DELETE FROM dbo.sqlwatch_app_log; DELETE FROM dbo.sqlwatch_stage_ring_buffer;
UPDATE dbo.sqlwatch_meta_check SET last_check_date = NULL, last_check_status = NULL;
EXEC (N'$cycle')$(if ($RunAs) { " AS LOGIN = N'$RunAs'" });
"@ | Out-Null
    Invoke-As -Query @'
SELECT name = check_name FROM dbo.sqlwatch_meta_check WHERE last_check_status = 'CHECK ERROR'
UNION ALL
SELECT CONCAT(process_name, ': ', LEFT(process_message, 300)) FROM dbo.sqlwatch_app_log WHERE process_message_type = 'ERROR'
'@ | ForEach-Object { $_.name }
}

$dropLogins = {
    [System.Data.SqlClient.SqlConnection]::ClearAllPools()   # a pooled connection keeps its login in use
    foreach ($login in @($jobLogin) + @($roleLogins.Values)) {
        foreach ($db in $DatabaseName, 'msdb') { Invoke-As -Db $db -Query "DROP USER IF EXISTS [$login];" | Out-Null }
        Invoke-As -Db 'master' -Query "IF SUSER_ID(N'$login') IS NOT NULL DROP LOGIN [$login];" | Out-Null
    }
}

& $dropLogins
try {
    Set-aDBAServiceLogin -SqlInstance $ServerName -SqlCredential $admin -Database $DatabaseName -LoginName $jobLogin
    Set-aDBAServiceLogin -SqlInstance $ServerName -SqlCredential $admin -Database $DatabaseName -LoginName $jobLogin   # safe to repeat
    foreach ($role in $roleLogins.Keys) {
        $login = $roleLogins[$role]
        Invoke-As -Db 'master' -Query "CREATE LOGIN [$login] WITH PASSWORD = N'$secret';" | Out-Null
        Invoke-As -Query "CREATE USER [$login] FOR LOGIN [$login]; ALTER ROLE [$role] ADD MEMBER [$login];" | Out-Null
    }

    Write-Host 'The job login'
    $login = Invoke-As -Query "SELECT is_disabled, admin = IS_SRVROLEMEMBER('sysadmin', name) FROM sys.server_principals WHERE name = N'$jobLogin'"
    Assert-That ($login.is_disabled -and $login.admin -eq 0) 'is disabled and is not a sysadmin'
    # The login goes first, so it also takes the paths that only a new install takes.
    $asLogin = @(Get-CheckError -RunAs $jobLogin)
    $asAdmin = @(Get-CheckError)
    $extra = @($asLogin | Where-Object { $_ -notin $asAdmin })
    Assert-That ($extra.Count -eq 0) "runs every detection procedure and check that an administrator can $($extra -join '; ')"
    $evaluated = (Invoke-As -Query "SELECT n = COUNT(*) FROM dbo.sqlwatch_meta_check WHERE last_check_status IN ('OK', 'WARNING', 'CRITICAL')").n
    Assert-That ($evaluated -gt 25) "$evaluated checks gave a result"

    # The central view's jobs do nothing on a standalone server, so give it each role in turn.
    foreach ($case in @(
            @{ Role = 'agent'; Run = 'EXEC adba.usp_rollup_emit'; Proof = "SELECT n = COUNT(*) FROM adba.outbound_message WHERE channel = N'ROLLUP'" },
            @{ Role = 'central'; Run = 'EXEC adba.usp_rollup_emit; EXEC adba.usp_fleet_watch'; Proof = "SELECT n = COUNT(*) FROM adba.vw_fleet_status WHERE last_heartbeat_utc IS NOT NULL" })) {
        Invoke-As -Query "UPDATE adba.config SET config_value = N'$($case.Role)' WHERE config_key = N'node_role'; EXEC (N'$($case.Run)') AS LOGIN = N'$jobLogin';" | Out-Null
        Assert-That ((Invoke-As -Query $case.Proof).n -eq 1) "runs the central view's jobs with the role '$($case.Role)'"
    }
    Invoke-As -Query "UPDATE adba.config SET config_value = N'standalone' WHERE config_key = N'node_role';" | Out-Null

    foreach ($attempt in @(
            "UPDATE adba.action_catalog SET enabled = enabled", "UPDATE adba.config SET config_value = config_value",
            "INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec) VALUES (@@SERVERNAME, 'ADBA_REMEDIATE', '{}')",
            "UPDATE adba.approval SET status = N'approved'", "EXEC adba.usp_remediation_worker", "EXEC adba.usp_housekeeping", "EXEC adba.usp_test_restore",
            "EXEC adba.usp_change_open N'run_backup', @@SERVERNAME, N'SAFE_AUTO', 0", "DELETE FROM adba.catalog_audit", "UPDATE adba.change_request SET state = N'closed'")) {
        $denied = $false
        $quoted = $attempt.Replace("'", "''")
        try { Invoke-As -Query "SET NOCOUNT ON; BEGIN TRANSACTION; EXEC (N'$quoted') AS LOGIN = N'$jobLogin'; ROLLBACK;" | Out-Null }
        catch { $denied = $_.Exception.ToString() -match 'permission was denied' }
        Assert-That $denied "cannot: $attempt"
        foreach ($role in $roleLogins.Keys) { Assert-Permission -Role $role -Allowed $false -Query $attempt }
    }

    Write-Host 'The roles'
    $decide = "DECLARE @r NVARCHAR(24), @a BIGINT; EXEC adba.usp_approval_decide @token_hash = 0x00, @decision = N'deny', @approver = N'test', @result = @r OUTPUT, @approval_id = @a OUTPUT"
    Assert-Permission -Role 'adba_approver' -Allowed $true -Query $decide
    Assert-Permission -Role 'adba_reader' -Allowed $false -Query $decide
    Assert-Permission -Role 'adba_sender' -Allowed $false -Query $decide
    Assert-Permission -Role 'adba_operator' -Allowed $false -Query $decide
    # What the Settings page does belongs to one role only; raising and cancelling to another.
    foreach ($setting in "EXEC adba.usp_set_config N'backup_retention_days', N'8'", "EXEC adba.usp_set_remediation_mode N'approval'", "EXEC adba.usp_quiet_start") {
        foreach ($role in $roleLogins.Keys) { Assert-Permission -Role $role -Allowed ($role -eq 'adba_operator') -Query $setting }
    }
    $cancel = "EXEC adba.usp_change_cancel @change_id = -1"
    foreach ($role in $roleLogins.Keys) { Assert-Permission -Role $role -Allowed ($role -eq 'adba_approver') -Query $cancel }
    $storeHash = "UPDATE adba.approval SET token_hash = 0x00, expires_utc = SYSUTCDATETIME() WHERE approval_id = -1 AND status = N'pending'"
    Assert-Permission -Role 'adba_approver' -Allowed $true -Query $storeHash
    Assert-Permission -Role 'adba_sender' -Allowed $true -Query $storeHash
    Assert-Permission -Role 'adba_reader' -Allowed $false -Query $storeHash
    Assert-Permission -Role 'adba_sender' -Allowed $true -Query "UPDATE adba.outbound_message SET exec_status = exec_status; EXEC adba.usp_notify_sender_heartbeat; EXEC adba.usp_close_stale_notifications"

    $reader = [pscredential]::new($roleLogins['adba_reader'], [System.Net.NetworkCredential]::new('', $secret).SecurePassword)
    # The report asks which availability group replica owns each database.
    Invoke-As -Db 'master' -Query "GRANT VIEW SERVER STATE TO [$($roleLogins['adba_reader'])];" | Out-Null
    $report = Join-Path ([IO.Path]::GetTempPath()) "adba-reader-$([guid]::NewGuid().ToString('N')).html"
    try {
        & (Join-Path $scripts 'Export-aDBAReport.ps1') -SqlInstance $ServerName -Database $DatabaseName -SqlCredential $reader -OutputPath $report | Out-Null
        Assert-That ((Get-Item -LiteralPath $report).Length -gt 1000) 'adba_reader can produce the health report'
    }
    finally { if (Test-Path -LiteralPath $report) { Remove-Item -LiteralPath $report } }
}
finally { & $dropLogins }

if ($failures) { Write-Host "$failures least-privilege check(s) FAILED"; exit 1 }
Write-Host 'All least-privilege checks passed.'
exit 0
