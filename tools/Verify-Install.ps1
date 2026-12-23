<#
.SYNOPSIS
    Post-install verification for aDBA: asserts the schema objects, the operability
    procs and all ten 'aDBA - ' Agent jobs are present on a target instance.

.DESCRIPTION
    Read-only. Needs no PowerShell modules (uses scripts/aDBASql.psm1 over
    System.Data.SqlClient). Connects to -SqlInstance / -Database and checks:
      * the adba schema + core operability procedures exist
        (usp_remediation_dispatch, usp_remediation_worker, usp_process_remediations,
         usp_baseline_refresh, usp_guard_evaluate);
      * adba.config carries the auto-probed platform facts and the remediation_mode posture;
      * all ten idempotent aDBA Agent jobs exist (when SQL Agent is present).

    Prints a per-check PASS/FAIL line plus a summary table.
    Exit codes: 0 = everything present; 1 = one or more checks failed; 2 = no instance given.

.PARAMETER SqlInstance
    Target instance. Defaults to $env:ADBA_VERIFY_INSTANCE; errors (exit 2) when neither is set.

.PARAMETER Database
    Target database. Default 'aDBA'.

.PARAMETER TrustServerCertificate
    Connect even when the server's certificate cannot be verified, for example a self-signed
    one. Connections are always encrypted, and the certificate is checked unless this is given
    or the server is this machine. Prefer installing a trusted certificate on the server.

.PARAMETER SqlCredential
    Optional PSCredential for SQL authentication. Omit for integrated security.

.EXAMPLE
    ./tools/Verify-Install.ps1 -SqlInstance 'HOST\INSTANCE'

.EXAMPLE
    ./tools/Verify-Install.ps1 -SqlInstance 'host,1433' -SqlCredential (Get-Credential)
#>
[CmdletBinding()]
param(
    [string]$SqlInstance = $env:ADBA_VERIFY_INSTANCE,
    [string]$Database = 'aDBA',
    [System.Management.Automation.PSCredential]$SqlCredential,
    # Accept a certificate this machine cannot verify (self-signed test servers).
    [switch]$TrustServerCertificate
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ([string]::IsNullOrWhiteSpace($SqlInstance)) {
    Write-Host "Pass -SqlInstance or set ADBA_VERIFY_INSTANCE." -ForegroundColor Red
    Write-Host "Usage: ./tools/Verify-Install.ps1 -SqlInstance 'HOST\INSTANCE' [-Database aDBA] [-SqlCredential (Get-Credential)]"
    exit 2
}

Import-Module (Join-Path $PSScriptRoot '..\scripts\aDBASql.psm1') -Force
Set-aDBACertificateTrust -TrustServerCertificate $TrustServerCertificate

$results = New-Object System.Collections.Generic.List[object]
function Assert-Condition {
    param([string]$Name, [bool]$Ok, [string]$Area = 'Schema')
    if ($Ok) {
        Write-Host ("  [PASS] {0}" -f $Name) -ForegroundColor Green
    } else {
        Write-Host ("  [FAIL] {0}" -f $Name) -ForegroundColor Red
    }
    $script:results.Add([pscustomobject]@{
        Area   = $Area
        Check  = $Name
        Result = $(if ($Ok) { 'PASS' } else { 'FAIL' })
    })
}

# Query helper bound to the target connection.
function Invoke-VerifyQuery {
    param([Parameter(Mandatory = $true)][string]$Query, [hashtable]$SqlParameters, [string]$TargetDb = $Database)
    return Invoke-aDBASqlQuery -SqlInstance $SqlInstance -SqlCredential $SqlCredential `
        -Database $TargetDb -Query $Query -SqlParameters $SqlParameters
}

Write-Host "Verifying aDBA installation on $SqlInstance / $Database`n"

$conn = Test-aDBAConnection -SqlInstance $SqlInstance -SqlCredential $SqlCredential
if (-not $conn.Ok) {
    $advice = switch ($conn.ErrorKind) {
        'auth'    { 'Authentication failed — for SQL auth pass -SqlCredential (Get-Credential); for Windows auth run as a login with access to the aDBA database.' }
        'network' { 'Cannot reach the instance — check the instance name, that SQL Browser is running for named instances, and firewall/port.' }
        'certificate' { "The server's certificate could not be verified. Install a trusted certificate on the server, or for a test server add -TrustServerCertificate." }
        default   { 'Connection failed.' }
    }
    Write-Host "  [FAIL] Connect to $SqlInstance : $($conn.Error)" -ForegroundColor Red
    Write-Host "  $advice" -ForegroundColor Yellow
    exit 1
}

# --- Schema + operability objects ---------------------------------------------
$objQuery = @'
SELECT name = s.name + N'.' + o.name
FROM sys.objects o
JOIN sys.schemas s ON s.schema_id = o.schema_id
WHERE o.type IN ('P','FN','IF','TF','U','V')
'@
$objects = @(Invoke-VerifyQuery -Query $objQuery | ForEach-Object { $_.name })

$required = @(
    'adba.config',
    'adba.action_catalog',
    'adba.check_meta',
    'adba.remediation_audit',
    'adba.usp_remediation_dispatch',
    'adba.usp_remediation_worker',
    'adba.usp_process_remediations',
    'adba.usp_guard_evaluate',
    'adba.usp_baseline_refresh',
    'adba.usp_run_backup',
    'adba.usp_backup_cleanup',
    'adba.usp_metadata_refresh',
    'adba.usp_housekeeping'
)
Write-Host "Schema + operability objects:"
foreach ($r in $required) {
    Assert-Condition -Name $r -Ok ($objects -contains $r) -Area 'Schema'
}

# --- Auto-probed config facts + posture ----------------------------------------
Write-Host "`nAuto-probed config:"
$cfg = @(Invoke-VerifyQuery -Query "SELECT config_key, config_value FROM adba.config WHERE config_key IN (N'platform',N'agent_present',N'scheduler',N'remediation_mode',N'maintenance_job_prefix',N'node_role')")
$cfgMap = @{}
foreach ($row in $cfg) { $cfgMap[$row.config_key] = $row.config_value }
Assert-Condition -Name "adba.config has platform" -Ok ($cfgMap.ContainsKey('platform')) -Area 'Config'
if ($cfgMap.ContainsKey('platform')) { Write-Host ("    platform = {0}; scheduler = {1}" -f $cfgMap['platform'], $cfgMap['scheduler']) }
Assert-Condition -Name "adba.config has remediation_mode (posture)" -Ok ($cfgMap.ContainsKey('remediation_mode')) -Area 'Config'
if ($cfgMap.ContainsKey('remediation_mode')) {
    Write-Host ("    remediation_mode = {0}" -f $cfgMap['remediation_mode'])
}

# --- aDBA Agent jobs (only when Agent is present) -----------------------------
Write-Host "`naDBA Agent jobs:"
$prefix = if ($cfgMap.ContainsKey('maintenance_job_prefix') -and $cfgMap['maintenance_job_prefix']) {
    [string]$cfgMap['maintenance_job_prefix']
} else { 'aDBA - ' }

$agentPresent = ($cfgMap['scheduler'] -eq 'sqlagent')
if (-not $agentPresent) {
    Write-Host "  (SQL Agent not present / external scheduler — job assertions skipped)" -ForegroundColor Yellow
} else {
    $jobs = @(Invoke-VerifyQuery -TargetDb 'msdb' -Query "SELECT name FROM dbo.sysjobs WHERE name LIKE @p + N'%'" -SqlParameters @{ p = $prefix } |
        ForEach-Object { $_.name })
    foreach ($suffix in @('Collectors', 'ProcessChecks', 'RemediationWorker', 'BaselineRefresh', 'Notify', 'Escalation', 'Digest', 'MetadataRefresh', 'Housekeeping', 'RestoreTest') +
        $(switch ($cfgMap['node_role']) { 'agent' { 'Rollup' } 'central' { 'Rollup', 'FleetWatch' } })) {
        $jobName = "$prefix$suffix"
        Assert-Condition -Name $jobName -Ok ($jobs -contains $jobName) -Area 'Jobs'
    }
}

# --- Summary --------------------------------------------------------------------
$failCount = @($results | Where-Object { $_.Result -eq 'FAIL' }).Count
$passCount = @($results | Where-Object { $_.Result -eq 'PASS' }).Count

Write-Host ""
$results | Format-Table Area, Check, Result -AutoSize | Out-String | Write-Host
Write-Host ("{0} passed, {1} failed" -f $passCount, $failCount)

if ($failCount -gt 0) {
    Write-Host "Verification FAILED: $failCount missing object(s). Re-run ./Install-aDBA.ps1 (it is idempotent) or see QUICKSTART.md troubleshooting." -ForegroundColor Red
    exit 1
}
Write-Host "Verification complete: all required aDBA objects and jobs present." -ForegroundColor Green
exit 0
