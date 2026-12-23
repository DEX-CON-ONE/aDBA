<#
.SYNOPSIS
    Operator write surface for an installed aDBA instance: config keys, baseline
    pins, notification routes, maintenance windows and the remediation posture.

.DESCRIPTION
    One action per invocation (parameter sets). Needs no PowerShell modules (uses
    scripts/aDBASql.psm1 over System.Data.SqlClient). Windows auth by default; pass
    -SqlCredential for SQL auth. Every write supports -WhatIf / -Confirm.

    Actions:
      * -Key/-Value                 upsert one non-secret adba.config key.
      * -PinMetric -Warn -Crit      pin a baseline metric's thresholds (operator override).
      * -UnpinMetric                remove a pin (back to the adaptive baseline).
      * -Tier -Channel -RouteEnabled  enable/disable one notification route.
      * -Window -WindowEnabled      enable/disable one maintenance window by name.
      * -RemediationMode            move the remediation posture along the safety ladder:
            detect_only          -> aDBA detects and alerts only; SAFE_AUTO actions are
                                    disabled and every triggered fix is audited as 'blocked'.
            approval             -> every fix requires a human approval click before it runs.
            auto_within_windows  -> shipped behaviour: SAFE_AUTO fixes run automatically,
                                    window-gated ones only inside an enabled maintenance window.

    Secret hygiene (ADR-010): keys flagged is_secret_ref = 1 are refused — secrets live
    in the local secret store on the sender host, never in the database.

.PARAMETER SqlInstance
    Target instance. Defaults to $env:ADBA_SQL_INSTANCE; errors (exit 2) when neither is set.

.PARAMETER Database
    Target database. Default 'aDBA'.

.PARAMETER TrustServerCertificate
    Connect even when the server's certificate cannot be verified, for example a self-signed
    one. Connections are always encrypted, and the certificate is checked unless this is given
    or the server is this machine. Prefer installing a trusted certificate on the server.

.PARAMETER SqlCredential
    Optional PSCredential for SQL authentication.

.PARAMETER Key
    adba.config key to upsert (with -Value).

.PARAMETER Value
    Value to write for -Key.

.PARAMETER PinMetric
    baseline_metric metric_key to pin (with -Warn and -Crit).

.PARAMETER Warn
    Pinned warning threshold for -PinMetric.

.PARAMETER Crit
    Pinned critical threshold for -PinMetric.

.PARAMETER UnpinMetric
    baseline_metric metric_key to unpin.

.PARAMETER Tier
    Notification route escalation tier (with -Channel and -RouteEnabled).

.PARAMETER Channel
    Notification route channel (with -Tier and -RouteEnabled).

.PARAMETER RouteEnabled
    Enable ($true) or disable ($false) the (-Tier, -Channel) route.

.PARAMETER Window
    Maintenance window name (with -WindowEnabled). List them:
    ./scripts/Get-aDBAConfig.ps1 -Show windows.

.PARAMETER WindowEnabled
    Enable ($true) or disable ($false) the -Window maintenance window.

.PARAMETER RemediationMode
    Remediation posture: detect_only | approval | auto_within_windows.

.EXAMPLE
    ./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -Key 'job_digest_daily_time' -Value '0630'

.EXAMPLE
    ./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -PinMetric 'os.memory.page_life_expectancy' -Warn 1500 -Crit 600

.EXAMPLE
    ./scripts/Set-aDBAConfig.ps1 -SqlInstance 'host,1433' -SqlCredential (Get-Credential) -RemediationMode auto_within_windows

.EXAMPLE
    ./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -Window 'Default nightly' -WindowEnabled $false -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = 'Key')]
# SqlCredential is consumed inside nested helper functions (Invoke-CfgQuery/Invoke-CfgNonQuery);
# the analyzer's PSReviewUnusedParameter flow analysis does not follow nested-function closures.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'SqlCredential')]
param(
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,

    [string]$Database = 'aDBA',

    [System.Management.Automation.PSCredential]$SqlCredential,

    # Accept a certificate this machine cannot verify (self-signed test servers).
    [switch]$TrustServerCertificate,

    [Parameter(Mandatory = $true, ParameterSetName = 'Key')]
    [string]$Key,

    [Parameter(Mandatory = $true, ParameterSetName = 'Key')]
    [AllowEmptyString()]
    [string]$Value,

    [Parameter(Mandatory = $true, ParameterSetName = 'Pin')]
    [string]$PinMetric,

    [Parameter(Mandatory = $true, ParameterSetName = 'Pin')]
    [double]$Warn,

    [Parameter(Mandatory = $true, ParameterSetName = 'Pin')]
    [double]$Crit,

    [Parameter(Mandatory = $true, ParameterSetName = 'Unpin')]
    [string]$UnpinMetric,

    [Parameter(Mandatory = $true, ParameterSetName = 'Route')]
    [ValidateSet('Emergency', 'Critical', 'Warning', 'Info')]
    [string]$Tier,

    [Parameter(Mandatory = $true, ParameterSetName = 'Route')]
    [ValidateSet('EMAIL', 'TEAMS', 'SLACK', 'DISCORD', 'PAGER', 'ROLLUP')]
    [string]$Channel,

    [Parameter(Mandatory = $true, ParameterSetName = 'Route')]
    [bool]$RouteEnabled,

    [Parameter(Mandatory = $true, ParameterSetName = 'Window')]
    [string]$Window,

    [Parameter(Mandatory = $true, ParameterSetName = 'Window')]
    [bool]$WindowEnabled,

    [Parameter(Mandatory = $true, ParameterSetName = 'Mode')]
    [ValidateSet('detect_only', 'approval', 'auto_within_windows')]
    [string]$RemediationMode
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ([string]::IsNullOrWhiteSpace($SqlInstance)) {
    Write-Host "Pass -SqlInstance or set ADBA_SQL_INSTANCE." -ForegroundColor Red
    Write-Host "Usage: ./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' (-Key k -Value v | -PinMetric m -Warn w -Crit c | -UnpinMetric m | -Tier t -Channel c -RouteEnabled b | -Window n -WindowEnabled b | -RemediationMode m) [-SqlCredential (Get-Credential)]"
    exit 2
}

Import-Module (Join-Path $PSScriptRoot 'aDBASql.psm1') -Force
Set-aDBACertificateTrust -TrustServerCertificate $TrustServerCertificate

function Invoke-CfgQuery {
    param([Parameter(Mandatory = $true)][string]$Query, [hashtable]$SqlParameters)
    return Invoke-aDBASqlQuery -SqlInstance $SqlInstance -SqlCredential $SqlCredential `
        -Database $Database -Query $Query -SqlParameters $SqlParameters
}

function Invoke-CfgNonQuery {
    param([Parameter(Mandatory = $true)][string]$Query, [hashtable]$SqlParameters)
    return Invoke-aDBASqlNonQuery -SqlInstance $SqlInstance -SqlCredential $SqlCredential `
        -Database $Database -Query $Query -SqlParameters $SqlParameters
}

# Upsert one non-secret adba.config key (same MERGE shape as Install-aDBA.ps1).
function Set-ConfigKeyValue {
    param(
        [Parameter(Mandatory = $true)][string]$ConfigKey,
        [AllowEmptyString()][string]$ConfigValue,
        [string]$Description
    )
    Invoke-CfgNonQuery -SqlParameters @{ k = $ConfigKey; v = $ConfigValue; d = $Description } -Query @'
MERGE adba.config AS tgt
USING (SELECT @k AS config_key) AS src
   ON tgt.config_key = src.config_key
WHEN MATCHED THEN UPDATE SET config_value = @v,
        description = COALESCE(@d, tgt.description), modified_utc = SYSUTCDATETIME(), modified_by = SUSER_SNAME()
WHEN NOT MATCHED THEN
   INSERT (config_key, config_value, data_type, description, is_secret_ref)
   VALUES (@k, @v, N'string', @d, 0);
'@ | Out-Null
}

# Mask value echo for names that smell like secret material (belt-and-braces; real
# secret rows are refused outright via is_secret_ref below).
function Get-DisplayValue {
    param([string]$ForKey, [string]$RawValue)
    if ($ForKey -match '(?i)(password|secret|token|key)') { return '***' }
    return $RawValue
}

$target = "$SqlInstance/$Database"

switch ($PSCmdlet.ParameterSetName) {

    'Key' {
        $existing = Invoke-CfgQuery -Query 'SELECT config_value, is_secret_ref FROM adba.config WHERE config_key = @k' -SqlParameters @{ k = $Key }
        if ($existing -and [int]$existing.is_secret_ref -eq 1) {
            throw 'Refusing to write a secret-ref key; secrets live in the local secret store (ADR-010).'
        }
        if (-not $existing) {
            Write-Warning "Creating NEW key '$Key' — the engine only reads documented keys; typo? (List keys: ./scripts/Get-aDBAConfig.ps1 -SqlInstance '$SqlInstance')"
        }
        $display = Get-DisplayValue -ForKey $Key -RawValue $Value
        if ($PSCmdlet.ShouldProcess($target, "Set adba.config['$Key'] = '$display'")) {
            Set-ConfigKeyValue -ConfigKey $Key -ConfigValue $Value
            Write-Host "adba.config['$Key'] = '$display'" -ForegroundColor Green
        }
    }

    'Pin' {
        if ($PSCmdlet.ShouldProcess($target, "Pin baseline metric '$PinMetric' (warn=$Warn crit=$Crit)")) {
            $n = Invoke-CfgNonQuery -SqlParameters @{ k = $PinMetric; w = $Warn; c = $Crit } -Query @'
UPDATE adba.baseline_metric
   SET is_pinned = 1, pinned_warn = @w, pinned_crit = @c,
       modified_utc = SYSUTCDATETIME(), modified_by = SUSER_SNAME()
 WHERE metric_key = @k;
'@
            if ($n -eq 0) { throw "Unknown metric_key '$PinMetric' — list them with: ./scripts/Get-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -Show baselines" }
            Write-Host "Pinned '$PinMetric': warn=$Warn crit=$Crit (the adaptive baseline is ignored while pinned)" -ForegroundColor Green
        }
    }

    'Unpin' {
        if ($PSCmdlet.ShouldProcess($target, "Unpin baseline metric '$UnpinMetric'")) {
            $n = Invoke-CfgNonQuery -SqlParameters @{ k = $UnpinMetric } -Query @'
UPDATE adba.baseline_metric
   SET is_pinned = 0,
       modified_utc = SYSUTCDATETIME(), modified_by = SUSER_SNAME()
 WHERE metric_key = @k;
'@
            if ($n -eq 0) { throw "Unknown metric_key '$UnpinMetric' — list them with: ./scripts/Get-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -Show baselines" }
            Write-Host "Unpinned '$UnpinMetric' (back to the adaptive baseline)" -ForegroundColor Green
        }
    }

    'Route' {
        $state = if ($RouteEnabled) { 'Enable' } else { 'Disable' }
        if ($PSCmdlet.ShouldProcess($target, "$state notification route $Tier -> $Channel")) {
            $n = Invoke-CfgNonQuery -SqlParameters @{ e = [int]$RouteEnabled; t = $Tier; c = $Channel } -Query @'
UPDATE adba.notification_route
   SET enabled = @e
 WHERE escalation_tier = @t AND channel = @c;
'@
            if ($n -eq 0) { throw "No route exists for tier '$Tier' channel '$Channel' — list them with: ./scripts/Get-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -Show routes" }
            Write-Host "Route $Tier -> $Channel is now $(if ($RouteEnabled) { 'ENABLED' } else { 'DISABLED' })" -ForegroundColor Green
        }
    }

    'Window' {
        $state = if ($WindowEnabled) { 'Enable' } else { 'Disable' }
        if ($PSCmdlet.ShouldProcess($target, "$state maintenance window '$Window'")) {
            $n = Invoke-CfgNonQuery -SqlParameters @{ e = [int]$WindowEnabled; n = $Window } -Query @'
UPDATE adba.maintenance_window
   SET enabled = @e,
       modified_utc = SYSUTCDATETIME(), modified_by = SUSER_SNAME()
 WHERE name = @n;
'@
            if ($n -eq 0) { throw "No maintenance window named '$Window' — list them with: ./scripts/Get-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -Show windows" }
            Write-Host "Maintenance window '$Window' is now $(if ($WindowEnabled) { 'ENABLED' } else { 'DISABLED' })" -ForegroundColor Green
            if (-not $WindowEnabled) {
                Write-Host "Note: window-gated SAFE_AUTO actions DEFER while no window is open; they do not skip." -ForegroundColor Yellow
            }
        }
    }

    'Mode' {
        # The canonical shipped SAFE_AUTO set (sql/Scripts/PostDeploy/Seed.RemediationEngine.sql).
        # The posture ladder only ever touches these seven rows, so an operator's custom
        # APPROVAL-tier actions are never promoted/demoted by accident.
        $safeAutoActions = @('update_statistics', 'cycle_errorlog', 'run_backup', 'run_checkdb', 'retry_job', 'clear_single_plan', 'kill_blocker')
        $sqlParams = @{}
        $markers = for ($i = 0; $i -lt $safeAutoActions.Count; $i++) {
            $sqlParams["a$i"] = $safeAutoActions[$i]
            "@a$i"
        }
        $inList = $markers -join ', '

        $modeDescription = 'Global remediation posture: detect_only | approval | auto_within_windows (managed by Install-aDBA.ps1 / Set-aDBAConfig.ps1).'

        switch ($RemediationMode) {
            'detect_only' {
                if ($PSCmdlet.ShouldProcess($target, 'Set remediation posture: detect_only (disable all shipped SAFE_AUTO actions)')) {
                    [void](Invoke-CfgNonQuery -SqlParameters $sqlParams -Query @"
UPDATE adba.action_catalog
   SET enabled = 0, modified_utc = SYSUTCDATETIME(), modified_by = SUSER_SNAME()
 WHERE action_code IN ($inList) AND tier = N'SAFE_AUTO';
"@)
                    Set-ConfigKeyValue -ConfigKey 'remediation_mode' -ConfigValue 'detect_only' -Description $modeDescription
                    Write-Host @"
REMEDIATION POSTURE: detect_only
  aDBA will DETECT and ALERT only. All 7 SAFE_AUTO actions are disabled in
  adba.action_catalog; every triggered fix is recorded as 'blocked' in
  adba.remediation_audit instead of executing. APPROVAL-tier actions still
  open approvals (a human must click; nothing runs on its own).
  Enable auto-fix later:  ./scripts/Set-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -RemediationMode auto_within_windows
"@ -ForegroundColor Green
                }
            }
            'approval' {
                if ($PSCmdlet.ShouldProcess($target, 'Set remediation posture: approval (every fix requires a human click)')) {
                    [void](Invoke-CfgNonQuery -SqlParameters $sqlParams -Query @"
UPDATE adba.action_catalog
   SET enabled = 1, tier = N'APPROVAL', modified_utc = SYSUTCDATETIME(), modified_by = SUSER_SNAME()
 WHERE action_code IN ($inList);
"@)
                    Set-ConfigKeyValue -ConfigKey 'remediation_mode' -ConfigValue 'approval' -Description $modeDescription
                    Write-Host @"
REMEDIATION POSTURE: approval
  Every proposed fix (including the 7 shipped safe actions) opens an approval;
  a human must click before anything runs. Nothing executes on its own.
  Full autopilot later:  ./scripts/Set-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -RemediationMode auto_within_windows
"@ -ForegroundColor Green
                }
            }
            'auto_within_windows' {
                $bd = Invoke-CfgQuery -Query "SELECT config_value FROM adba.config WHERE config_key = N'backup_destination'" -SqlParameters @{}
                if (-not $bd -or [string]::IsNullOrWhiteSpace([string]$bd.config_value)) {
                    Write-Warning "adba.config 'backup_destination' is not set — the run_backup action will fail (error 50013) until you set it: ./scripts/Set-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -Key backup_destination -Value 'X:\Backups'"
                }
                if ($PSCmdlet.ShouldProcess($target, 'Set remediation posture: auto_within_windows (restore shipped SAFE_AUTO behaviour)')) {
                    [void](Invoke-CfgNonQuery -SqlParameters $sqlParams -Query @"
UPDATE adba.action_catalog
   SET enabled = 1, tier = N'SAFE_AUTO', modified_utc = SYSUTCDATETIME(), modified_by = SUSER_SNAME()
 WHERE action_code IN ($inList);
"@)
                    Set-ConfigKeyValue -ConfigKey 'remediation_mode' -ConfigValue 'auto_within_windows' -Description $modeDescription
                    Write-Host @"
REMEDIATION POSTURE: auto_within_windows
  SAFE_AUTO fixes run automatically — window-gated ones (update_statistics,
  cycle_errorlog, run_backup, run_checkdb) only inside an enabled maintenance
  window; retry_job, clear_single_plan and kill_blocker are gated by guards,
  not windows. Back to observe-only:
  ./scripts/Set-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -RemediationMode detect_only
"@ -ForegroundColor Yellow
                }
            }
        }
    }
}
