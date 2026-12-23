<#
.SYNOPSIS
    aDBA demo step 07 - process notifications and fan EMAIL (smtp4dev) + DISCORD.

.DESCRIPTION
    Runs the notification consumer then the product sender, pointed at aDBA_demo:

      1. EXEC adba.usp_process_notifications @max_items = 100
         - fans queued ADBA_NOTIFY items into per-channel adba.outbound_message rows
           (J2 approval_request -> EMAIL+DISCORD; J1 Info auto-remediated notice).
      2. scripts/Send-aDBANotifications.ps1 -Database aDBA_demo
         - drains outbound_message, MINTS the J2 HMAC magic-link (writes SHA2_256(token)
           to adba.approval.token_hash, substitutes APPROVE/DENY/ACK URLs), and posts the
           email to smtp4dev (SMTP localhost:2525) + the embed to Discord.

    Called TWICE in the deterministic order (see RUNBOOK):
      * first, after 05, to deliver the J2 approval email so the human has a link;
      * again, after 06, to deliver the J1 Info notice AND re-send the still-pending J2
        approval - which ROTATES its token and arms 09's rotation proof.

    Channels whose secret is absent (Teams/Slack/Pager) are skipped, never fatal.
    Refuses 'aDBA'.

.PARAMETER SqlInstance
    Target instance. Defaults to env ADBA_SQL_INSTANCE.

.PARAMETER Database
    Demo database. Default 'aDBA_demo'. Never 'aDBA'.

.PARAMETER SkipProcess
    Skip the usp_process_notifications step (only re-run the sender). Used by the
    second invocation when you only want to re-send/rotate already-fanned rows.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,
    [string]$Database    = 'aDBA_demo',
    [switch]$SkipProcess
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '_guard.ps1')
. (Join-Path $PSScriptRoot '_lib.ps1')

$Database = Assert-aDBADemoTarget -Database $Database
if ([string]::IsNullOrWhiteSpace($SqlInstance)) {
    throw 'SqlInstance is required (pass -SqlInstance or set ADBA_SQL_INSTANCE).'
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$senderScript = Join-Path $repoRoot 'scripts/Send-aDBANotifications.ps1'
if (-not (Test-Path -LiteralPath $senderScript)) {
    throw "Send-aDBANotifications.ps1 not found at '$senderScript'."
}

Write-Step -Message 'aDBA demo - 07 NOTIFY (process + send EMAIL+DISCORD)' -Detail "instance '$SqlInstance' | DB '$Database'"

if (-not $SkipProcess) {
    Write-Step -Message 'STEP 1/2 - usp_process_notifications (fan ADBA_NOTIFY -> outbound_message)'
    if ($PSCmdlet.ShouldProcess($Database, 'usp_process_notifications @max_items=100')) {
        Invoke-DemoSql -SqlInstance $SqlInstance -Database $Database -Query 'EXEC adba.usp_process_notifications @max_items = 100;' | Out-Null
    }
}
else {
    Write-Host '[07] -SkipProcess set: re-sending only (drives token rotation on the pending J2).' -ForegroundColor DarkGray
}

Write-Step -Message 'STEP 2/2 - Send-aDBANotifications.ps1 (post to smtp4dev + Discord)'
if ($PSCmdlet.ShouldProcess($Database, 'Send-aDBANotifications.ps1')) {
    & $senderScript -SqlInstance $SqlInstance -Database $Database
    if ($LASTEXITCODE -ne 0) {
        throw "Send-aDBANotifications.ps1 exited $LASTEXITCODE."
    }
}

Write-Host '[07] notify pass complete. Check smtp4dev http://localhost:5050 for the approval email + magic link.' -ForegroundColor Green
