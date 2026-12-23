<#
.SYNOPSIS
    Adds, approves, mutes and removes servers on the central aDBA server (ADR-003).

.DESCRIPTION
    Run it on the machine that runs Start-aDBARollupReceiver.ps1, because it writes the key file
    that the receiver reads. Without an action it lists the servers.

    Adding a server takes three steps:
      1. here:          -NewKey prod-01      makes a key and prints what to put on the server
      2. on the server: paste that into scripts/notify.secrets.json
      3. here:          -Approve PROD-01     once it appears in the list

.PARAMETER NewKey
    Name for a new key, one per server. Letters, digits, dot, dash and underscore.
    With -Force, replaces the key of that name; the server keeps its history.

.PARAMETER CentralUrl
    The address servers will post to, for the text that -NewKey prints.

.PARAMETER Approve
    Server to approve. Check that its key is the one you made for it.

.PARAMETER Mute
    Server to mute for planned work, for -Hours hours. It stays on the page. -Hours 0 ends it early.

.PARAMETER Edit
    Server to change: -DisplayName, -ApprovalsUrl, -StaleAfterMinutes. '' or 0 clears a value.

.PARAMETER Remove
    Server to remove, with its key, latest summary and score history.

.PARAMETER TrustServerCertificate
    Accept a SQL Server certificate that this machine cannot verify (self-signed test servers).

.EXAMPLE
    ./scripts/Set-aDBAFleetServer.ps1 -SqlInstance CENTRAL01 -NewKey prod-01 -CentralUrl https://central01.example.com/rollup

.EXAMPLE
    ./scripts/Set-aDBAFleetServer.ps1 -SqlInstance CENTRAL01 -Mute PROD-01 -Hours 4
#>
[CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = 'List')]
param(
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,
    [string]$Database = 'aDBA',
    [System.Management.Automation.PSCredential]$SqlCredential,
    [switch]$TrustServerCertificate,
    [string]$KeyFile = (Join-Path $PSScriptRoot 'rollup.keys.json'),

    [Parameter(Mandatory, ParameterSetName = 'NewKey')][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')][string]$NewKey,
    [Parameter(ParameterSetName = 'NewKey')][string]$CentralUrl = 'https://CENTRAL-SERVER/rollup',
    [Parameter(ParameterSetName = 'NewKey')][switch]$Force,

    [Parameter(Mandatory, ParameterSetName = 'Approve')][string]$Approve,

    [Parameter(Mandatory, ParameterSetName = 'Mute')][string]$Mute,
    [Parameter(Mandatory, ParameterSetName = 'Mute')][ValidateRange(0, 720)][double]$Hours,

    [Parameter(Mandatory, ParameterSetName = 'Edit')][string]$Edit,
    [Parameter(ParameterSetName = 'Edit')][string]$DisplayName,
    [Parameter(ParameterSetName = 'Edit')][ValidatePattern('^(https?://.+)?$')][string]$ApprovalsUrl,
    [Parameter(ParameterSetName = 'Edit')][ValidateRange(0, 10080)][int]$StaleAfterMinutes,

    [Parameter(Mandatory, ParameterSetName = 'Remove')][string]$Remove
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'aDBASql.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBARollup.psm1') -Force
Set-aDBACertificateTrust -TrustServerCertificate $TrustServerCertificate

if ($PSCmdlet.ParameterSetName -eq 'NewKey') {
    if ($NewKey -eq 'local') { throw "'local' is reserved for the central server itself. Choose another name." }
    $keys = Read-aDBARollupKeyFile -Path $KeyFile
    if ($keys.ContainsKey($NewKey) -and -not $Force) { throw "A key named '$NewKey' already exists. Use -Force to replace it; the server stops reporting until it has the new one." }
    if (-not $PSCmdlet.ShouldProcess($KeyFile, "Create key '$NewKey'")) { return }
    $keys[$NewKey] = New-aDBARollupKey
    Write-aDBARollupKeyFile -Path $KeyFile -Keys $keys
    Write-Host "Key '$NewKey' created. It is shown once. On the server, add this to scripts/notify.secrets.json:" -ForegroundColor Green
    Write-Output ('"rollup": ' + (ConvertTo-Json ([ordered]@{ url = $CentralUrl; keyId = $NewKey; key = $keys[$NewKey] })))
    return
}

if ([string]::IsNullOrWhiteSpace($SqlInstance)) { throw 'Pass -SqlInstance (the central server) or set ADBA_SQL_INSTANCE.' }
$sql = @{ SqlInstance = $SqlInstance; Database = $Database }
if ($SqlCredential) { $sql.SqlCredential = $SqlCredential }

function Get-Server {
    [CmdletBinding()]
    param([string]$Name)
    $row = Invoke-aDBASqlQuery @sql -Query 'SELECT sql_instance, approved, hmac_key_id FROM adba.instance WHERE sql_instance = @n' -SqlParameters @{ n = $Name }
    if (-not $row) { throw "There is no server named '$Name' here. Run this script without an action to list them." }
    return $row
}

switch ($PSCmdlet.ParameterSetName) {
    'List' {
        Invoke-aDBASqlQuery @sql -Query @'
SELECT server = sql_instance, name = display_name, status = monitoring_status, minutes_since_report, score = health_score,
       worst_severity, [key] = hmac_key_id, host_name, muted_until_utc
FROM adba.vw_fleet_status ORDER BY status_rank, health_score, sql_instance
'@
    }
    'Approve' {
        $server = Get-Server -Name $Approve
        if ($server.approved) { Write-Host "$($server.sql_instance) is already approved."; return }
        if ($PSCmdlet.ShouldProcess($server.sql_instance, "Approve (key '$($server.hmac_key_id)')")) {
            [void](Invoke-aDBASqlNonQuery @sql -SqlParameters @{ n = $server.sql_instance } -Query 'UPDATE adba.instance SET approved = 1, approved_utc = SYSUTCDATETIME(), approved_by = SUSER_SNAME() WHERE sql_instance = @n')
            Write-Host "$($server.sql_instance) approved (key '$($server.hmac_key_id)'). It appears with its next summary."
        }
    }
    'Mute' {
        $server = Get-Server -Name $Mute
        if ($PSCmdlet.ShouldProcess($server.sql_instance, "Mute for $Hours hour(s)")) {
            [void](Invoke-aDBASqlNonQuery @sql -SqlParameters @{ n = $server.sql_instance; m = [int]($Hours * 60) } -Query 'UPDATE adba.instance SET muted_until_utc = CASE WHEN @m > 0 THEN DATEADD(MINUTE, @m, SYSUTCDATETIME()) END WHERE sql_instance = @n')
            Write-Host $(if ($Hours -gt 0) { "$($server.sql_instance) is muted for $Hours hour(s)." } else { "$($server.sql_instance) is no longer muted." })
        }
    }
    'Edit' {
        $server = Get-Server -Name $Edit
        $set = @(); $values = @{ n = $server.sql_instance }
        if ($PSBoundParameters.ContainsKey('DisplayName')) { $set += "display_name = NULLIF(@d, N'')"; $values.d = $DisplayName }
        if ($PSBoundParameters.ContainsKey('ApprovalsUrl')) { $set += "approvals_url = NULLIF(@u, N'')"; $values.u = $ApprovalsUrl }
        if ($PSBoundParameters.ContainsKey('StaleAfterMinutes')) { $set += 'stale_after_minutes = NULLIF(@s, 0)'; $values.s = $StaleAfterMinutes }
        if ($set.Count -eq 0) { throw 'Nothing to change: pass -DisplayName, -ApprovalsUrl or -StaleAfterMinutes.' }
        if ($PSCmdlet.ShouldProcess($server.sql_instance, 'Change settings')) {
            [void](Invoke-aDBASqlNonQuery @sql -SqlParameters $values -Query "UPDATE adba.instance SET $($set -join ', ') WHERE sql_instance = @n")
            Write-Host "$($server.sql_instance) updated."
        }
    }
    'Remove' {
        $server = Get-Server -Name $Remove
        $local = $server.hmac_key_id -eq 'local'
        # Its own old name, after the central server was renamed, can go.
        if ($local -and $server.sql_instance -eq (Invoke-aDBASqlQuery @sql -Query "SELECT n = CONVERT(varchar(32), SERVERPROPERTY('ServerName'))").n) {
            throw 'This is the central server itself. It adds itself back with its next summary.'
        }
        if ($PSCmdlet.ShouldProcess($server.sql_instance, 'Remove from the central server, with its key and history')) {
            # The key goes first: otherwise the server's next summary would register it again.
            $keys = Read-aDBARollupKeyFile -Path $KeyFile
            if ($local) { Write-Verbose 'The central server has no key.' }
            elseif ($keys.ContainsKey($server.hmac_key_id)) { $keys.Remove($server.hmac_key_id); Write-aDBARollupKeyFile -Path $KeyFile -Keys $keys }
            else { Write-Warning "Key '$($server.hmac_key_id)' is not in $KeyFile. If the receiver uses another key file, remove it there too, or the server will register again." }
            [void](Invoke-aDBASqlNonQuery @sql -SqlParameters @{ n = $server.sql_instance } -Query @'
SET XACT_ABORT ON;
BEGIN TRANSACTION;
UPDATE adba.incident SET status = N'closed', closed_utc = SYSUTCDATETIME()
WHERE status = N'open' AND incident_id = (SELECT alert_incident_id FROM adba.instance WHERE sql_instance = @n);
DELETE FROM adba.fleet_instance_state WHERE sql_instance = @n;
DELETE FROM adba.fleet_score_day WHERE sql_instance = @n;
DELETE FROM adba.instance WHERE sql_instance = @n;
COMMIT;
'@)
            Write-Host "$($server.sql_instance) removed."
        }
    }
}
