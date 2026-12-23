<#
.SYNOPSIS
    Read-only view of an installed aDBA instance's configuration surface.

.DESCRIPTION
    Lists adba.config keys (every key is self-describing — descriptions come straight
    from the database), baseline metrics and pins, notification routes, maintenance
    windows and the remediation action catalog. Needs no PowerShell modules (uses
    scripts/aDBASql.psm1 over System.Data.SqlClient). Windows auth by default; pass
    -SqlCredential for SQL auth.

    Secret hygiene: values of rows flagged is_secret_ref = 1 are never emitted
    (shown as '<secret-ref hidden>'); secrets live in the local secret store, never
    the database (ADR-010).

.PARAMETER SqlInstance
    Target instance. Defaults to $env:ADBA_SQL_INSTANCE; errors when neither is set.

.PARAMETER Database
    Target database. Default 'aDBA'.

.PARAMETER TrustServerCertificate
    Connect even when the server's certificate cannot be verified, for example a self-signed
    one. Connections are always encrypted, and the certificate is checked unless this is given
    or the server is this machine. Prefer installing a trusted certificate on the server.

.PARAMETER SqlCredential
    Optional PSCredential for SQL authentication.

.PARAMETER Show
    Which section to show: config (default) | baselines | routes | windows | actions | all.

.PARAMETER Key
    Exact config_key filter (config section only).

.PARAMETER Like
    Wildcard config_key filter, e.g. 'job_*' (config section only; '*' maps to SQL '%').

.EXAMPLE
    ./scripts/Get-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE'

.EXAMPLE
    ./scripts/Get-aDBAConfig.ps1 -SqlInstance 'host,1433' -SqlCredential (Get-Credential) -Show actions

.EXAMPLE
    ./scripts/Get-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -Like 'job_*'
#>
[CmdletBinding()]
# These parameters are consumed inside nested helper functions (Invoke-ConfigQuery,
# Get-ConfigSection); the analyzer's PSReviewUnusedParameter flow analysis does not
# follow nested-function closures, so the suppressions below are correct.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Database')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'SqlCredential')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Key')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Like')]
param(
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,

    [string]$Database = 'aDBA',

    [System.Management.Automation.PSCredential]$SqlCredential,

    # Accept a certificate this machine cannot verify (self-signed test servers).
    [switch]$TrustServerCertificate,

    [ValidateSet('config', 'baselines', 'routes', 'windows', 'actions', 'all')]
    [string]$Show = 'config',

    [string]$Key,

    [string]$Like
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ([string]::IsNullOrWhiteSpace($SqlInstance)) {
    Write-Host "Pass -SqlInstance or set ADBA_SQL_INSTANCE." -ForegroundColor Red
    Write-Host "Usage: ./scripts/Get-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' [-Show config|baselines|routes|windows|actions|all] [-SqlCredential (Get-Credential)]"
    exit 2
}

Import-Module (Join-Path $PSScriptRoot 'aDBASql.psm1') -Force
Set-aDBACertificateTrust -TrustServerCertificate $TrustServerCertificate

function Invoke-ConfigQuery {
    param([Parameter(Mandatory = $true)][string]$Query, [hashtable]$SqlParameters)
    return Invoke-aDBASqlQuery -SqlInstance $SqlInstance -SqlCredential $SqlCredential `
        -Database $Database -Query $Query -SqlParameters $SqlParameters
}

function Get-ConfigSection {
    # is_secret_ref values are masked server-side: defence in depth (ADR-010).
    $sql = @'
SELECT config_key,
       config_value = CASE WHEN is_secret_ref = 1 THEN N'<secret-ref hidden>' ELSE config_value END,
       data_type, description, modified_utc, modified_by
FROM adba.config
'@
    $sqlParams = @{}
    if ($Key) {
        $sql += ' WHERE config_key = @k'
        $sqlParams['k'] = $Key
    } elseif ($Like) {
        $sql += ' WHERE config_key LIKE @p'
        $sqlParams['p'] = ($Like -replace '\*', '%')
    }
    $sql += ' ORDER BY config_key'
    if ($sqlParams.Count -gt 0) { return Invoke-ConfigQuery -Query $sql -SqlParameters $sqlParams }
    return Invoke-ConfigQuery -Query $sql
}

function Get-BaselineSection {
    return Invoke-ConfigQuery -Query @'
SELECT metric_key, enabled, is_pinned, pinned_warn, pinned_crit, static_floor, static_ceiling,
       threshold_method, direction, default_sensitivity, baseline_window_days, unit
FROM adba.baseline_metric
ORDER BY metric_key
'@
}

function Get-RouteSection {
    return Invoke-ConfigQuery -Query @'
SELECT escalation_tier, channel, enabled, ack_required, ack_sla_minutes, throttle_minutes, refire_minutes
FROM adba.notification_route
ORDER BY CASE escalation_tier WHEN N'Emergency' THEN 1 WHEN N'Critical' THEN 2 WHEN N'Warning' THEN 3 ELSE 4 END, channel
'@
}

function Get-WindowSection {
    $rows = Invoke-ConfigQuery -Query @'
SELECT window_id, name, enabled, days_of_week, start_time, end_time, timezone
FROM adba.maintenance_window
ORDER BY window_id
'@
    $dayNames = @('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat')
    foreach ($row in @($rows)) {
        $mask = [int]$row.days_of_week
        $days = for ($i = 0; $i -lt 7; $i++) { if ($mask -band (1 -shl $i)) { $dayNames[$i] } }
        Add-Member -InputObject $row -NotePropertyName 'days' -NotePropertyValue ($days -join ',')
        $row
    }
}

function Get-ActionSection {
    return Invoke-ConfigQuery -Query @'
SELECT action_code, display_name, tier, enabled, requires_window, guard_set
FROM adba.action_catalog
ORDER BY tier, action_code
'@
}

function Write-PostureSummary {
    $row = Invoke-ConfigQuery -Query "SELECT config_value FROM adba.config WHERE config_key = N'remediation_mode'"
    $mode = if ($row -and $null -ne $row.config_value) { [string]$row.config_value } else { '(not set — auto_within_windows)' }
    Write-Host "Remediation posture (adba.config remediation_mode): $mode" -ForegroundColor Cyan
    Write-Host "Change it: ./scripts/Set-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -RemediationMode detect_only|approval|auto_within_windows"
}

if ($Show -eq 'all') {
    foreach ($section in @('config', 'baselines', 'routes', 'windows', 'actions')) {
        Write-Host "`n=== $section ===" -ForegroundColor Cyan
        $rows = switch ($section) {
            'config'    { Get-ConfigSection }
            'baselines' { Get-BaselineSection }
            'routes'    { Get-RouteSection }
            'windows'   { Get-WindowSection }
            'actions'   { Get-ActionSection }
        }
        if ($rows) { $rows | Format-Table -AutoSize | Out-String -Width 300 | Write-Host }
        else { Write-Host '  (no rows)' }
        if ($section -eq 'actions') { Write-PostureSummary }
    }
    exit 0
}

switch ($Show) {
    'config'    { Get-ConfigSection }
    'baselines' { Get-BaselineSection }
    'routes'    { Get-RouteSection }
    'windows'   { Get-WindowSection }
    'actions'   { Get-ActionSection; Write-PostureSummary }
}
