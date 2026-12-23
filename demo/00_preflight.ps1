<#
.SYNOPSIS
    aDBA demo step 00 - READ-ONLY go/no-go preflight.

.DESCRIPTION
    Verifies the demo host toolchain and capture stack BEFORE anything is deployed
    or run. Connects to NOTHING and changes NOTHING (source-only safe). Checks:
      * sqlcmd.exe, dotnet, gh resolvable.
      * smtp4dev REST API reachable (default http://localhost:5050).
      * The real local secret store (scripts/notify.secrets.json) exists and carries
        a Discord webhook + an HMAC signing key (values are NOT printed).
    Prints a go/no-go table and exits non-zero if any hard check fails.

    Refuses if -Database is the live 'aDBA'.

.PARAMETER Database
    Demo database name (default 'aDBA_demo'). Never 'aDBA'.

.PARAMETER Smtp4DevApi
    smtp4dev base URL. Default http://localhost:5050.
#>
[CmdletBinding()]
param(
    [string]$Database    = 'aDBA_demo',
    [string]$Smtp4DevApi = 'http://localhost:5050'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '_guard.ps1')
. (Join-Path $PSScriptRoot '_lib.ps1')

$null = Assert-aDBADemoTarget -Database $Database

Write-Step -Message 'aDBA demo - 00 PREFLIGHT (read-only)' -Detail "target DB '$Database' | this step connects to NOTHING"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$results  = New-Object System.Collections.Generic.List[object]

function Add-Check {
    param([string]$Name, [bool]$Ok, [string]$Detail)
    $results.Add([pscustomobject]@{ Check = $Name; Status = ($Ok ? 'OK' : 'FAIL'); Detail = $Detail })
}

# --- toolchain --------------------------------------------------------------
try {
    $sqlcmd = Get-DemoSqlcmdPath
    Add-Check 'sqlcmd.exe' $true $sqlcmd
}
catch {
    Add-Check 'sqlcmd.exe' $false $_.Exception.Message
}

$dotnet = Get-Command 'dotnet' -ErrorAction SilentlyContinue
Add-Check 'dotnet' ([bool]$dotnet) ($dotnet ? $dotnet.Source : 'not on PATH (only needed to build the DACPAC)')

$gh = Get-Command 'gh' -ErrorAction SilentlyContinue
Add-Check 'gh' ([bool]$gh) ($gh ? $gh.Source : 'not on PATH (only needed for PR ops, not the run)')

# --- smtp4dev capture API ---------------------------------------------------
try {
    $cap = Get-DemoSmtp4Dev -ApiBase $Smtp4DevApi -Count 1
    Add-Check 'smtp4dev REST' $true "$($cap.ApiBase) reachable ($($cap.Count) recent message(s))"
}
catch {
    Add-Check 'smtp4dev REST' $false "$Smtp4DevApi unreachable: $($_.Exception.Message)"
}

# --- secret store (presence only; values NEVER printed) ---------------------
$secretsPath = Join-Path $repoRoot 'scripts/notify.secrets.json'
$discordOk = $false
$hmacOk    = $false
if (Test-Path -LiteralPath $secretsPath) {
    try {
        $secrets = Get-Content -LiteralPath $secretsPath -Raw | ConvertFrom-Json
        $discordOk = -not [string]::IsNullOrWhiteSpace($secrets.webhooks.discord)
        $hmacOk    = -not [string]::IsNullOrWhiteSpace($secrets.hmac.signingKey)
        Add-Check 'notify.secrets.json' $true "$secretsPath (gitignored)"
        Add-Check 'Discord webhook present' $discordOk ($discordOk ? '(value hidden)' : 'webhooks.discord is blank')
        Add-Check 'HMAC signing key present' $hmacOk ($hmacOk ? '(value hidden)' : 'hmac.signingKey is blank')
    }
    catch {
        Add-Check 'notify.secrets.json' $false "present but unreadable JSON: $($_.Exception.Message)"
    }
}
else {
    Add-Check 'notify.secrets.json' $false "$secretsPath missing (copy demo/notify.secrets.json.example and fill it)"
}

# --- report -----------------------------------------------------------------
$results | Format-Table -AutoSize | Out-String | Write-Host

$hardFail = @($results | Where-Object {
    $_.Status -eq 'FAIL' -and $_.Check -in @('sqlcmd.exe', 'smtp4dev REST', 'notify.secrets.json', 'Discord webhook present', 'HMAC signing key present')
})

if ($hardFail.Count -gt 0) {
    Write-Host "PREFLIGHT: NO-GO - $($hardFail.Count) hard check(s) failed (see table)." -ForegroundColor Red
    exit 1
}

Write-Host 'PREFLIGHT: GO - toolchain, smtp4dev capture and notify secrets are present.' -ForegroundColor Green
exit 0
