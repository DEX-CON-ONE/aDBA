<#
.SYNOPSIS
    aDBA demo step 10 - READ-ONLY evidence collector for the walkthrough.

.DESCRIPTION
    Runs a fixed set of READ-ONLY queries against aDBA_demo and:
      * prints each as a labelled table for the live walkthrough;
      * dumps a single demo/out/evidence-<utc>.json artifact (gitignored) so the run
        is captured for the record.

    Evidence matrix (mirrors the design doc):
      * Self-heal (J1): remediation_audit deferred -> windowed success dispatch ->
        worker success execution, with before/after snapshots; pre/post modification_counter.
      * Auto-remediated Info notice: outbound_message Info row.
      * Human path (J2): incident open->closed; approval pending->consumed (token_hash
        rotated); index_rebuild audit before/after.
      * Delivery: outbound_message EMAIL+DISCORD rows + exec_status; smtp4dev /api/messages.
      * token rotation: assertion lines are emitted by 09_approve.ps1 (captured into the run log).

    Connects to aDBA_demo only; runs NO mutations. Refuses 'aDBA'.

.PARAMETER SqlInstance
    Target instance. Defaults to env ADBA_SQL_INSTANCE.

.PARAMETER Database
    Demo database. Default 'aDBA_demo'. Never 'aDBA'.

.PARAMETER Smtp4DevApi
    smtp4dev REST base. Default 'http://localhost:5050'.

.PARAMETER OutDir
    Directory for the evidence artifact. Default demo/out.
#>
[CmdletBinding()]
param(
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,
    [string]$Database    = 'aDBA_demo',
    [string]$Smtp4DevApi = 'http://localhost:5050',
    [string]$OutDir
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '_guard.ps1')
. (Join-Path $PSScriptRoot '_lib.ps1')

$Database = Assert-aDBADemoTarget -Database $Database
if ([string]::IsNullOrWhiteSpace($SqlInstance)) {
    throw 'SqlInstance is required (pass -SqlInstance or set ADBA_SQL_INSTANCE).'
}
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $PSScriptRoot 'out'
}
if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}

Write-Step -Message 'aDBA demo - 10 EVIDENCE (read-only)' -Detail "instance '$SqlInstance' | DB '$Database'"

# Each item: a label + a SELECT. Printed as a table; also captured as JSON via FOR JSON.
$queries = [ordered]@{
    'remediation_audit (J1+J2, recent)' = @"
SELECT TOP (40) audit_id, action_code, tier, trigger_ref, outcome, window_id, approval_id,
       LEFT(ISNULL(before_snapshot,''),120) AS before_snapshot,
       LEFT(ISNULL(after_snapshot,''),120)  AS after_snapshot,
       actor, started_utc, completed_utc
FROM adba.remediation_audit
ORDER BY audit_id DESC
"@
    'incident (open->closed)' = @"
SELECT TOP (20) incident_id, severity, status, summary, opened_utc, closed_utc
FROM adba.incident
ORDER BY incident_id DESC
"@
    'approval (pending->consumed, token rotated)' = @"
SELECT TOP (20) approval_id, incident_id, action_code, status,
       CASE WHEN token_hash IS NULL THEN 'NULL' ELSE CONVERT(varchar(8), token_hash, 1) + '...' END AS token_hash_prefix,
       single_use, requested_utc, decided_utc, expires_utc, approver
FROM adba.approval
ORDER BY approval_id DESC
"@
    'outbound_message (EMAIL+DISCORD+Info)' = @"
SELECT TOP (40) outbound_id, channel, severity, escalation_tier, incident_id, approval_id,
       LEFT(subject,100) AS subject, exec_status, retry_count,
       acknowledged_utc, created_utc, sent_utc
FROM adba.outbound_message
ORDER BY outbound_id DESC
"@
    'J1 modification_counter (post-fix should be low)' = @"
SELECT ISNULL(MAX(sp.modification_counter), -1) AS max_mods
FROM sys.stats s
CROSS APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
WHERE s.object_id = OBJECT_ID(N'dbo.aDBA_demo_stats')
"@
    'J2 fragmentation (post-rebuild should be low)' = @"
SELECT ISNULL(MAX(ips.avg_fragmentation_in_percent), -1) AS max_frag_pct,
       ISNULL(MAX(ips.page_count), -1) AS max_pages
FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.aDBA_demo_frag'), NULL, NULL, 'LIMITED') ips
WHERE ips.index_id > 0
"@
}

$evidence = [ordered]@{
    captured_utc = (Get-Date).ToUniversalTime().ToString('o')
    sql_instance = $SqlInstance
    database     = $Database
    sections     = [ordered]@{}
}

foreach ($label in $queries.Keys) {
    Write-Step -Message "EVIDENCE - $label"
    $sql = $queries[$label]

    # Human-readable table to console.
    Invoke-DemoSql -SqlInstance $SqlInstance -Database $Database -Query "SET NOCOUNT ON; $sql;" | Out-Null

    # Machine-readable capture via FOR JSON (parsed back so the artifact is real JSON).
    $jsonRaw = Invoke-DemoSql -SqlInstance $SqlInstance -Database $Database `
        -Query "SET NOCOUNT ON; $sql FOR JSON PATH, INCLUDE_NULL_VALUES;"
    $jsonText = ($jsonRaw -split "`r?`n" | Where-Object { $_.Trim() -ne '' }) -join ''
    try {
        $evidence.sections[$label] = if ($jsonText) { $jsonText | ConvertFrom-Json } else { @() }
    }
    catch {
        $evidence.sections[$label] = @{ raw = $jsonText; parse_error = $_.Exception.Message }
    }
}

# smtp4dev capture (delivery evidence).
Write-Step -Message 'EVIDENCE - smtp4dev /api/messages capture'
try {
    $cap = Get-DemoSmtp4Dev -ApiBase $Smtp4DevApi -Count 10
    $evidence.smtp4dev = [ordered]@{
        api      = $cap.ApiBase
        count    = $cap.Count
        messages = @($cap.Messages | ForEach-Object {
            [ordered]@{
                id      = $_.id
                from    = ($_.from)
                to      = ($_.to)
                subject = ($_.subject)
                received = ($_.receivedDate)
            }
        })
    }
    Write-Host "[10] smtp4dev: $($cap.Count) captured message(s)." -ForegroundColor Green
}
catch {
    $evidence.smtp4dev = @{ error = $_.Exception.Message }
    Write-Host "[10] smtp4dev capture failed: $($_.Exception.Message)" -ForegroundColor Yellow
}

$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
$outFile = Join-Path $OutDir "evidence-$stamp.json"
$evidence | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $outFile -Encoding UTF8

Write-Host "[10] evidence artifact written: $outFile (gitignored)." -ForegroundColor Green
