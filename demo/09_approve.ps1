<#
.SYNOPSIS
    aDBA demo step 09 - CRITICAL human path (J2 magic-link approve) + token-rotation proof.

.DESCRIPTION
    Drives the J2 index_rebuild APPROVAL round-trip end to end and PROVES token rotation
    (re-sending a still-pending approval rotates the token; the old link dies, the new
    link works):

      1. Start scripts/Start-aDBAApprovalEndpoint.ps1 -Database aDBA_demo in the
         background (requires the HMAC key; refuses to start otherwise).
      2. Capture LINK_A: the Approve URL from the FIRST approval email in smtp4dev.
      3. While the approval is STILL pending, re-send (07 -SkipProcess) so the sender's
         Resolve-MagicLinks ROTATES the token (unconditionally overwrites
         adba.approval.token_hash + expires_utc). Capture LINK_B.
      4. ASSERT: GET LINK_A -> 403 (old hash no longer matches); GET LINK_B -> 200.
         This is the intended behaviour: one approval row, fresh token each resend,
         prior tokens invalidated.
      5. Approve via LINK_B: the endpoint hashes + calls adba.usp_approval_decide('approve'),
         which re-enqueues an ADBA_REMEDIATE and closes the incident.
      6. Run the worker: ALTER INDEX IX_frag ... REBUILD; execution audit row written.
      7. Re-detect: J2 frag back below crit -> resolution.

    READ-ONLY against production by construction (only ever targets aDBA_demo). Refuses 'aDBA'.
    The endpoint background job is always stopped in the finally block.

.PARAMETER SqlInstance
    Target instance. Defaults to env ADBA_SQL_INSTANCE.

.PARAMETER Database
    Demo database. Default 'aDBA_demo'. Never 'aDBA'.

.PARAMETER Prefix
    Approval endpoint listener prefix. Default 'http://localhost:8615/'.

.PARAMETER Smtp4DevApi
    smtp4dev REST base. Default 'http://localhost:5050'.

.PARAMETER NoStartEndpoint
    Assume the endpoint is already running (do not start/stop a background job).
#>
[CmdletBinding(SupportsShouldProcess = $true)]
# $Smtp4DevApi is consumed by the nested Get-ApproveUrlFromSmtp4Dev helper via closure;
# PSReviewUnusedParameter does not follow nested-function closures, so this is a false positive.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Smtp4DevApi')]
param(
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,
    [string]$Database    = 'aDBA_demo',
    [string]$Prefix      = 'http://localhost:8615/',
    [string]$Smtp4DevApi = 'http://localhost:5050',
    [switch]$NoStartEndpoint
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
$endpoint = Join-Path $repoRoot 'scripts/Start-aDBAApprovalEndpoint.ps1'
$notify07 = Join-Path $PSScriptRoot '07_notify_send.ps1'

function Get-ApproveUrlFromSmtp4Dev {
    # Pull the newest message source and extract the Approve magic-link URL.
    $cap = Get-DemoSmtp4Dev -ApiBase $Smtp4DevApi -Count 5 -IncludeLatestBody
    if (-not $cap.LatestSource) { return $null }
    $m = [regex]::Match([string]$cap.LatestSource, 'https?://[^\s"''<>]*?/decide\?d=approve&(?:amp;)?t=[^\s"''<>]+')
    if ($m.Success) { return ($m.Value -replace '&amp;', '&') }
    return $null
}

function Test-LinkStatus {
    param([string]$Url, [string]$Method = 'Get')
    try {
        $resp = Invoke-WebRequest -Uri $Url -Method $Method -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction Stop
        return [int]$resp.StatusCode
    }
    catch {
        if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode }
        throw
    }
}

Write-Step -Message 'aDBA demo - 09 APPROVE (human path + rotation proof)' -Detail "instance '$SqlInstance' | DB '$Database' | endpoint $Prefix"

$assertions = New-Object System.Collections.Generic.List[string]
$endpointProc = $null
try {
    # 1) endpoint up -------------------------------------------------------------
    if (-not $NoStartEndpoint) {
        Write-Step -Message 'STEP 1 - start approval endpoint (detached process)'
        if ($PSCmdlet.ShouldProcess($Prefix, 'Start-aDBAApprovalEndpoint (detached pwsh)')) {
            # Launch the endpoint in its own pwsh process so this driver can poll it.
            $procArgs = @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $endpoint,
                '-SqlInstance', $SqlInstance, '-Database', $Database, '-Prefix', $Prefix
            )
            $endpointProc = Start-Process -FilePath 'pwsh' -ArgumentList $procArgs -PassThru -WindowStyle Hidden

            # Poll /healthz until the listener answers.
            $healthUrl = ($Prefix.TrimEnd('/')) + '/healthz'
            $ready = $false
            for ($i = 0; $i -lt 20 -and -not $ready; $i++) {
                Start-Sleep -Milliseconds 500
                try {
                    if ((Test-LinkStatus -Url $healthUrl) -eq 200) { $ready = $true }
                }
                catch {
                    Write-Verbose "healthz not ready yet: $($_.Exception.Message)"
                }
            }
            if (-not $ready) { throw "Approval endpoint did not become healthy at $healthUrl (process exited: $($endpointProc.HasExited))." }
            Write-Host "[09] endpoint healthy at $healthUrl (pid $($endpointProc.Id))" -ForegroundColor Green
        }
    }

    # 2) LINK_A ------------------------------------------------------------------
    Write-Step -Message 'STEP 2 - capture LINK_A (first Approve URL from smtp4dev)'
    $linkA = Get-ApproveUrlFromSmtp4Dev
    if (-not $linkA) { throw 'No Approve magic-link found in smtp4dev. Run 07_notify_send.ps1 first (J2 approval email).' }
    Write-Host "[09] LINK_A captured (token hidden in logs)." -ForegroundColor DarkGray

    # 3) re-send to ROTATE the token, capture LINK_B -----------------------------
    Write-Step -Message 'STEP 3 - re-send while pending -> token rotation; capture LINK_B'
    if ($PSCmdlet.ShouldProcess($Database, '07_notify_send.ps1 -SkipProcess (re-send, rotate token)')) {
        & $notify07 -SqlInstance $SqlInstance -Database $Database -SkipProcess
    }
    $linkB = Get-ApproveUrlFromSmtp4Dev
    if (-not $linkB) { throw 'No Approve magic-link found after re-send.' }
    if ($linkB -eq $linkA) { throw 'Token rotation expectation broken: LINK_B equals LINK_A (token did not rotate).' }
    Write-Host "[09] LINK_B captured; differs from LINK_A (token rotated)." -ForegroundColor Green

    # 4) token-rotation assertions ----------------------------------------------------------
    Write-Step -Message 'STEP 4 - assert LINK_A -> 403 (dead), LINK_B -> 200 (live)'
    $statusA = Test-LinkStatus -Url $linkA
    $assertions.Add("LINK_A (old token) HTTP $statusA -> expected 403")
    if ($statusA -ne 403) { throw "Token rotation FAIL: old LINK_A returned $statusA, expected 403 (rotation should have invalidated it)." }
    Write-Host "[09] PASS: LINK_A -> 403 (old token invalidated)." -ForegroundColor Green

    # 5) approve via LINK_B ------------------------------------------------------
    Write-Step -Message 'STEP 5 - approve via LINK_B (endpoint -> usp_approval_decide)'
    # Opening the link only shows what will happen; the button on that page posts the decision.
    $statusB = Test-LinkStatus -Url $linkB -Method Post
    $assertions.Add("LINK_B (new token) HTTP $statusB -> expected 200")
    if ($statusB -ne 200) { throw "Token rotation FAIL: new LINK_B returned $statusB, expected 200 (approve)." }
    Write-Host "[09] PASS: LINK_B -> 200 (approved). Incident should now be closed + ADBA_REMEDIATE enqueued." -ForegroundColor Green

    # 6) worker rebuilds the index ----------------------------------------------
    Write-Step -Message 'STEP 6 - worker executes the approved index_rebuild'
    # SAFETY LAYER 2 (worker failsafe): park every queued remediation that is NOT the
    # approved aDBA_demo J2 action (chk:J2:aDBA_demo) BEFORE the worker can claim it,
    # so the worker can only ever execute the approved demo index_rebuild.
    Invoke-DemoSql -SqlInstance $SqlInstance -Database $Database `
        -InputFile (Join-Path $PSScriptRoot '_worker_guard.sql') `
        -SqlcmdVar @("ExpectedTriggerRef=chk:J2:$Database") | Out-Null
    Invoke-DemoSql -SqlInstance $SqlInstance -Database $Database -Query 'EXEC adba.usp_remediation_worker @max_items = 25;' | Out-Null

    # 7) re-detect ---------------------------------------------------------------
    Write-Step -Message 'STEP 7 - re-detect: J2 fragmentation back below crit (resolution)'
    Invoke-DemoSql -SqlInstance $SqlInstance -Database $Database -Query 'EXEC dbo.usp_sqlwatch_internal_process_checks; EXEC adba.usp_process_alerts;' | Out-Null
}
finally {
    if ($endpointProc -and -not $endpointProc.HasExited) {
        Write-Host "[09] stopping approval endpoint process (pid $($endpointProc.Id))." -ForegroundColor DarkGray
        Stop-Process -Id $endpointProc.Id -Force -ErrorAction SilentlyContinue
    }
}

Write-Step -Message '09 RESULT - token-rotation assertions'
$assertions | ForEach-Object { Write-Host "  $_" -ForegroundColor Cyan }
Write-Host '[09] human path complete: approval consumed, incident closed, IX_frag rebuilt. See 10_evidence.ps1.' -ForegroundColor Green
