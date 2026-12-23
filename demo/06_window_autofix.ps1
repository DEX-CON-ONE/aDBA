<#
.SYNOPSIS
    aDBA demo step 06 - the self-healing centerpiece (J1 window-gated auto-fix).

.DESCRIPTION
    Demonstrates the full SAFE_AUTO self-healing loop for J1 update_statistics, with
    the maintenance window scoped OPEN only around the auto-fix tick:

      1. OPEN a narrow today-only window (08_window_open.sql).
      2. detect + remediate tick (process_checks -> process_remediations): with the
         window now open and no guards on J1, the dispatch ENQUEUES an ADBA_REMEDIATE.
      3. worker (usp_remediation_worker): dequeues J1, runs UPDATE STATISTICS, writes
         the execution remediation_audit row with before/after snapshots.
      4. SECOND tick (process_checks -> process_alerts): J1 now reads modification_counter
         ~0 (fixed) AND process_alerts sees this cycle's success audit -> modulates to the
         Info 'auto-remediated' notice.
      5. CLOSE the window (08_window_close.sql) - instance back to all-windows-closed.

    Prints before/after MAX(modification_counter) (~50000 -> ~0).

    Every OPEN is paired with a CLOSE in a finally block so a mid-run failure never
    leaves a window open. Refuses 'aDBA'.

.PARAMETER SqlInstance
    Target instance (e.g. 'HOST\INSTANCE'). Defaults to env ADBA_SQL_INSTANCE.

.PARAMETER Database
    Demo database. Default 'aDBA_demo'. Never 'aDBA'.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,
    [string]$Database    = 'aDBA_demo'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '_guard.ps1')
. (Join-Path $PSScriptRoot '_lib.ps1')

$Database = Assert-aDBADemoTarget -Database $Database
if ([string]::IsNullOrWhiteSpace($SqlInstance)) {
    throw 'SqlInstance is required (pass -SqlInstance or set ADBA_SQL_INSTANCE).'
}

$here    = $PSScriptRoot
$openSql  = Join-Path $here '08_window_open.sql'
$closeSql = Join-Path $here '08_window_close.sql'

function Invoke-File   { param([string]$Path) Invoke-DemoSql -SqlInstance $SqlInstance -Database $Database -InputFile $Path }
function Invoke-Inline { param([string]$Sql)  Invoke-DemoSql -SqlInstance $SqlInstance -Database $Database -Query $Sql }

$maxModsQuery = @'
SET NOCOUNT ON;
SELECT ISNULL(MAX(sp.modification_counter), -1) AS max_mods
FROM sys.stats s
CROSS APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
WHERE s.object_id = OBJECT_ID(N'dbo.aDBA_demo_stats');
'@

Write-Step -Message 'aDBA demo - 06 WINDOW AUTO-FIX (J1 self-heal)' -Detail "instance '$SqlInstance' | DB '$Database'"

if (-not $PSCmdlet.ShouldProcess($Database, 'open window, J1 auto-fix tick, worker, close window')) {
    return
}

Write-Host '[06] BEFORE auto-fix - MAX(modification_counter):' -ForegroundColor Yellow
Invoke-Inline -Sql $maxModsQuery | Out-Null

$windowOpened = $false
try {
    Write-Step -Message 'STEP 1/5 - open scoped maintenance window'
    Invoke-File -Path $openSql | Out-Null
    $windowOpened = $true

    Write-Step -Message 'STEP 2/5 - detect + remediate tick (J1 enqueues; window open)'
    # SAFETY LAYER 1 (re-assert): hard-scope the engine to aDBA_demo BEFORE this
    # window-open detect/remediate tick, so no production DB can be detected and
    # dispatched while the window is open. Idempotent; persists from 02 but re-run for
    # defence in depth.
    Invoke-File -Path (Join-Path $here '_scope_engine.sql') | Out-Null
    Invoke-Inline -Sql 'EXEC dbo.usp_sqlwatch_internal_process_checks; EXEC adba.usp_process_remediations;' | Out-Null

    Write-Step -Message 'STEP 3/5 - remediation worker (J1 runs UPDATE STATISTICS)'
    # SAFETY LAYER 2 (worker failsafe): park every queued remediation that is NOT the
    # aDBA_demo J1 action (chk:J1:aDBA_demo) BEFORE the worker can claim it, so the
    # worker can only ever execute the demo action.
    Invoke-DemoSql -SqlInstance $SqlInstance -Database $Database `
        -InputFile (Join-Path $here '_worker_guard.sql') `
        -SqlcmdVar @("ExpectedTriggerRef=chk:J1:$Database") | Out-Null
    Invoke-Inline -Sql 'EXEC adba.usp_remediation_worker @max_items = 25;' | Out-Null

    Write-Step -Message 'STEP 4/5 - second tick: re-check + alert (Info auto-remediated notice)'
    Invoke-Inline -Sql 'EXEC dbo.usp_sqlwatch_internal_process_checks; EXEC adba.usp_process_alerts;' | Out-Null
}
finally {
    Write-Step -Message 'STEP 5/5 - close the maintenance window (always runs)'
    try {
        Invoke-File -Path $closeSql | Out-Null
    }
    catch {
        Write-Host "[06] WARNING: window close failed: $($_.Exception.Message). Run demo\08_window_close.sql manually." -ForegroundColor Red
    }
    if ($windowOpened) { Write-Host '[06] window closed - instance back to all-windows-closed.' -ForegroundColor DarkGray }
}

Write-Host '[06] AFTER auto-fix - MAX(modification_counter) (expect ~0):' -ForegroundColor Green
Invoke-Inline -Sql $maxModsQuery | Out-Null

Write-Host '[06] self-heal complete. See remediation_audit (deferred -> success dispatch -> worker success) in 10_evidence.ps1.' -ForegroundColor Green
