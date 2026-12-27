<#
aDBAReportHtml.psm1

Shared HTML rendering for the two static dashboards:
  * Export-aDBAReport.ps1       one instance  -> ConvertTo-HealthReportHtml
  * Export-aDBAFleetReport.ps1  many instances -> ConvertTo-FleetReportHtml
The app (aDBAAppPages.psm1) uses the same page frame, styles and words.

Pure functions: no SQL, no file access, no network. Every page is ONE self-contained
file with inline CSS and inline SVG, zero JavaScript and zero external assets, so it can be
opened from disk, emailed or served by any static file server. Every value that comes
from SQL or configuration is HTML-encoded before it reaches the page.

Kept ASCII-only on purpose: Windows PowerShell 5.1 misreads a BOM-less UTF-8 file, so
symbols are written as HTML entities.
#>

Set-StrictMode -Version Latest

$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture

$script:DomainNames = @{
    A = 'Availability'; B = 'Backups'; C = 'Integrity'; D = 'Space'; E = 'Performance'
    F = 'Concurrency'; G = 'Agent jobs'; H = 'Configuration'; I = 'Replicas'; J = 'Indexes and statistics'
    K = 'Security'; L = 'Modern features'; M = 'Patching'; N = 'Mirroring'
}

# An alert that has waited this long means the sender is not running, not that it is busy.
$script:DeliveryStalledMinutes = 60

$script:Css = @'
:root { color-scheme: light dark;
  --page:#f5f7f9; --panel:#ffffff; --line:#dfe5ea; --ink:#111a24; --muted:#566474; --faint:#eef2f5;
  --link:#0b7a38; --brand:#16a34a; --ok:#0aac23; --ok-soft:#8fd3a0; --warning:#fbb315; --critical:#dc3c3d; --emergency:#8b3fc7; --info:#7a8795;
  --critical-soft:#fdf0f0; --warning-soft:#fff8e8; }
@media (prefers-color-scheme: dark) { :root {
  --page:#0b1220; --panel:#121b2b; --line:#26334a; --ink:#e9eef5; --muted:#9fadbf; --faint:#1a2538;
  --link:#4ade80; --brand:#22c55e; --ok-soft:#2c7a45; --critical:#ec5a5b; --emergency:#b57be6; --info:#8d9bad;
  --critical-soft:#2a1a25; --warning-soft:#272318; } }
* { box-sizing:border-box; }
body { margin:0; background:var(--page); color:var(--ink); font:15px/1.5 Inter,"Segoe UI",system-ui,-apple-system,Arial,sans-serif; }
a { color:var(--link); text-underline-offset:3px; }
a:focus-visible, summary:focus-visible { outline:2px solid var(--brand); outline-offset:3px; border-radius:4px; }
.top { background:#0b1220; color:#e9eef5; border-bottom:1px solid #26334a; }
.top-in { max-width:1160px; margin:0 auto; padding:14px 24px; display:flex; gap:6px 20px; align-items:center; justify-content:space-between; flex-wrap:wrap; }
.brand { font-weight:700; font-size:17px; } .brand b { color:#22c55e; } .brand span { font-weight:400; font-size:13px; color:#9fadbf; margin-left:8px; }
.top .when { font-size:13px; color:#9fadbf; }
.wrap { max-width:1160px; margin:0 auto; padding:28px 24px 56px; }
.back { font-size:14px; }
h1 { font-size:28px; line-height:1.2; margin:4px 0 6px; letter-spacing:-.01em; overflow-wrap:anywhere; }
h2 { font-size:18px; margin:36px 0 12px; } h3 { font-size:16px; margin:0; }
.lede { margin:0; color:var(--muted); max-width:70ch; }
.panel { background:var(--panel); border:1px solid var(--line); border-radius:10px; padding:20px 22px; }
.hero { display:grid; grid-template-columns:auto 1fr minmax(280px,380px); gap:28px; align-items:center; }
.ring { display:block; } .ring .track { stroke:var(--faint); } .ring text { fill:var(--ink); font-weight:700; }
.ring .g { fill:var(--muted); font-weight:500; }
.trend { width:100%; height:auto; display:block; } .trend text { fill:var(--muted); font-size:11px; }
.trend .last { fill:var(--ink); font-weight:700; font-size:12px; } .trend .base { stroke:var(--line); }
.trend .ln { fill:none; stroke:var(--brand); stroke-width:2; stroke-linejoin:round; stroke-linecap:round; }
.trend .pt { fill:var(--brand); stroke:var(--panel); stroke-width:2; } .trend .hit { fill:transparent; }
.cap { font-size:13px; color:var(--muted); margin:0 0 6px; }
.notice { display:flex; gap:12px; border:1px solid var(--critical); background:var(--critical-soft); border-radius:10px; padding:14px 18px; margin:0 0 14px; }
.notice.warn { border-color:var(--warning); background:var(--warning-soft); }
.notice p { margin:2px 0 0; color:var(--muted); font-size:14px; } .notice strong { font-size:15px; }
.sev { display:inline-flex; align-items:center; gap:6px; font-size:13px; font-weight:600; white-space:nowrap; }
.mk { flex:none; width:12px; height:12px; display:inline-block; background:var(--info); border-radius:50%; }
.mk-Critical { background:var(--critical); border-radius:2px; transform:rotate(45deg) scale(.86); }
.mk-Emergency { background:var(--emergency); border-radius:2px; }
.mk-Warning { background:var(--warning); border-radius:0; clip-path:polygon(50% 0,100% 100%,0 100%); }
.mk-Wait { background:transparent; border:2px dashed var(--info); }
.mk-OK { background:var(--ok); } .mk-Down { background:transparent; border:3px solid var(--critical); }
.list { padding:0; } .item { display:grid; grid-template-columns:104px 1fr auto; gap:4px 18px; padding:16px 22px; border-top:1px solid var(--line); }
.item:first-child { border-top:0; } .item p { margin:2px 0 0; color:var(--muted); font-size:14px; } .item .val { color:var(--ink); }
.item p.next { color:var(--ink); margin-top:6px; } .item .age { text-align:right; font-size:13px; color:var(--muted); white-space:nowrap; } .item .age b { display:block; color:var(--ink); font-size:15px; }
.ref { color:var(--muted); font-weight:400; font-size:13px; margin-left:6px; }
.empty { margin:0; color:var(--muted); }
.scroll { overflow-x:auto; }
table { border-collapse:collapse; width:100%; font-size:14px; } th { text-align:left; font-weight:600; font-size:13px; color:var(--muted); }
th, td { padding:9px 12px 9px 0; border-bottom:1px solid var(--line); vertical-align:top; } tr:last-child td { border-bottom:0; }
.num { text-align:right; font-variant-numeric:tabular-nums; } td.nw { white-space:nowrap; }
.grid { font-size:13px; min-width:680px; } .grid td, .grid th { padding:3px 2px; border:0; vertical-align:middle; }
.grid th.d { text-align:center; font-weight:400; font-size:11px; } .grid .dom td { padding-top:14px; font-weight:600; }
.grid td.n { padding-right:14px; } .grid td.c { width:34px; height:24px; text-align:center; }
.b { display:inline-block; vertical-align:middle; width:22px; height:6px; border-radius:2px; background:var(--ok-soft); }
.b-WARNING { height:12px; background:var(--warning); } .b-CRITICAL { height:18px; background:var(--critical); } .b-none { height:2px; background:var(--line); }
.key { display:flex; flex-wrap:wrap; gap:6px 20px; font-size:13px; color:var(--muted); margin:0 0 8px; } .key .b { margin-right:6px; }
details { margin-top:14px; } summary { cursor:pointer; color:var(--link); font-size:14px; }
.facts { display:grid; grid-template-columns:repeat(auto-fit,minmax(200px,1fr)); gap:18px 28px; margin:0; }
.facts dt { font-size:13px; color:var(--muted); } .facts dd { margin:0; font-size:22px; font-weight:700; } .facts dd small { display:block; font-size:13px; font-weight:400; color:var(--muted); }
.srv { display:grid; grid-template-columns:92px minmax(220px,1.3fr) minmax(200px,1fr) 240px; gap:8px 26px; align-items:center; padding:20px 22px; border-top:1px solid var(--line); }
.srv:first-child { border-top:0; } .srv h3 { font-size:17px; overflow-wrap:anywhere; } .srv p { margin:3px 0 0; font-size:14px; color:var(--muted); }
.srv ul { margin:0; padding:0; list-style:none; font-size:14px; } .srv li { display:flex; gap:8px; align-items:baseline; } .srv li .mk { width:10px; height:10px; }
.srv.down .ring { opacity:.5; }
.foot { margin-top:36px; font-size:13px; color:var(--muted); }
.nav { background:#0b1220; border-bottom:1px solid #26334a; } .nav-in { max-width:1160px; margin:0 auto; padding:0 24px; display:flex; flex-wrap:wrap; gap:0 6px; align-items:center; }
.nav a { color:#c5d0dd; text-decoration:none; padding:10px 12px; border-bottom:3px solid transparent; font-size:15px; } .nav a:hover { color:#fff; }
.nav a[aria-current] { color:#fff; border-color:#22c55e; font-weight:600; } .nav .n { background:#fbb315; color:#111a24; border-radius:10px; padding:1px 8px; font-size:12px; font-weight:700; margin-left:4px; }
.nav .who { margin-left:auto; display:flex; gap:12px; align-items:center; font-size:13px; color:#9fadbf; padding:6px 0; }
.done { list-style:none; margin:6px 0 0; padding:0; font-size:14px; }
@media (max-width:860px) { .hero { grid-template-columns:auto 1fr; } .hero .t { grid-column:1/-1; } .srv { grid-template-columns:80px 1fr; } .srv > :nth-child(n+3) { grid-column:1/-1; } }
@media (max-width:560px) { .wrap { padding:20px 14px 40px; } .hero { grid-template-columns:1fr; } .item { grid-template-columns:1fr; } .item .age { text-align:left; } .item .age b { display:inline; } }
@media print { .top { background:none; color:#000; } .panel { break-inside:avoid; } }
'@

function Get-ReportHtmlText {
    [CmdletBinding()]
    param([object]$Value)
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return '' }
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function Get-ReportField {
    <# Column value, or $null when the column is absent or DBNull (older aDBA versions). #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.Data.DataRow]$Row, [Parameter(Mandatory = $true)][string]$Name)
    if (-not $Row.Table.Columns.Contains($Name)) { return $null }
    $v = $Row[$Name]
    if ($v -is [System.DBNull]) { return $null }
    return $v
}

function Format-ReportTime {
    [CmdletBinding()]
    param([object]$Value)
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return 'never' }
    return ([datetime]$Value).ToString('d MMM yyyy HH:mm', $script:Invariant)
}

function Format-ReportNumber {
    [CmdletBinding()]
    param([object]$Value)
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return '0' }
    return ([long]$Value).ToString('N0', $script:Invariant)
}

function Format-ReportAge {
    <# Minutes as the largest unit a person would say: "42 minutes", "5 hours", "90 days". #>
    [CmdletBinding()]
    param([object]$Minutes)
    if ($null -eq $Minutes -or $Minutes -is [System.DBNull]) { return '' }
    $m = [math]::Max(0, [double]$Minutes)
    if ($m -lt 60) { $n = [int][math]::Floor($m); $unit = 'minute' }
    elseif ($m -lt 2880) { $n = [int][math]::Floor($m / 60); $unit = 'hour' }
    else { $n = [int][math]::Floor($m / 1440); $unit = 'day' }
    if ($n -ne 1) { $unit += 's' }
    return ('{0:N0} {1}' -f $n, $unit)
}

function Get-ReportCheckTitle {
    <# 'aDBA B2 Log backup age (hours, FULL recovery)' -> 'Log backup age' #>
    [CmdletBinding()]
    param([object]$CheckName, [object]$CanonRef)
    $t = [string]$CheckName
    $t = $t -replace ('^aDBA\s+' + [regex]::Escape([string]$CanonRef) + '\s+'), ''
    $t = ($t -replace '\s*\([^)]*\)\s*$', '').Trim()
    if (-not $t) { return [string]$CanonRef }
    return $t
}

function Get-ReportCheckReading {
    <#
    .SYNOPSIS
        Says what a check's raw number means. Empty when the number is an internal
        breach score with no plain reading, so the page never shows a bare "0.5".
    #>
    [CmdletBinding()]
    param([object]$CanonRef, [object]$Value)
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return '' }
    $v = [double]$Value
    $n = $v.ToString('0.#', $script:Invariant)
    switch ([string]$CanonRef) {
        'B1' { if ($v -ge 9999) { return 'At least one database has no full backup on record.' }; return "Oldest full backup is $n hours old." }
        'B2' { if ($v -ge 9999) { return 'At least one database has no log backup on record.' }; return "Oldest log backup is $n hours old." }
        'A3' { return "SQL Server wrote $n crash dumps in the last 7 days." }
        'C1' { if ($v -ge 9999) { return 'At least one database has no successful integrity check on record.' }; return "Last clean integrity check was $n days ago." }
        'C2' { return "$n damaged pages recorded." }
        'D2' { return 'Free space on at least one volume is below its limit.' }
        'D4' { return "Old crash dumps are using $n GB that can be freed." }
        'G1' { return "$n jobs failed the last time they ran." }
        'H1' { return "$n settings differ from best practice." }
        default { return '' }
    }
}

# First thing a DBA would do for each check. Advice only: nothing here is executed.
$script:NextSteps = @{
    A1 = 'Check that the SQL Server service is up and read the error log for login failures.'
    A2 = 'List databases that are not ONLINE in sys.databases, then read the error log before changing anything.'
    A3 = 'Read the error log around each dump time, install the latest cumulative update, and send the newest dump to Microsoft support if it happens again.'
    B1 = 'Find the database with no recent full backup in msdb.dbo.backupset and check its backup job.'
    B2 = 'Check the log backup job for each database in full recovery. If point-in-time restore is not needed, simple recovery may be the right setting.'
    B3 = 'Take a fresh backup with CHECKSUM and test a restore. Do not rely on the damaged one.'
    C1 = 'Schedule DBCC CHECKDB in the next quiet period.'
    C2 = 'Do not run a repair. Confirm you have a good backup, then run DBCC CHECKDB and plan a restore.'
    D1 = 'Check free space and autogrowth for the file, then grow it in a planned step.'
    D2 = 'See what is using the volume, starting with old backups and crash dumps, then free space or extend it.'
    D3 = 'Find the sessions using the most tempdb and check for long-running transactions.'
    D4 = 'Approve the clean-up request to delete old dumps. The newest two are kept for diagnosis.'
    E1 = 'Compare the top waits with last week and look for a recent change.'
    E2 = 'Open Query Store and compare the plans of the regressed query.'
    E3 = 'Check max server memory and look for queries with large memory grants.'
    F1 = 'Find the session at the head of the blocking chain and contact its owner before ending it.'
    F2 = 'Read the deadlock graph in the system_health session and share it with the application team.'
    G1 = 'Open the job history in SQL Server Agent and read the message on the failed step.'
    G2 = 'Compare the running time with previous runs and check whether the job is blocked.'
    H1 = 'Approve the change request to set MAXDOP, cost threshold, auto-shrink, auto-close and page verify, or set your own values.'
    K1 = 'Plan the certificate renewal before it expires.'
    K2 = 'Decide whether to force encryption. Test client connections first.'
    K3 = 'Request a certificate from your certificate authority.'
    K4 = 'Disable the sa login if nothing uses it, and move to Windows authentication where you can.'
    M1 = 'Read the notes for the latest cumulative update and plan a patching window.'
}

# What each fix is called, what it does and whether it can be undone, for a person deciding about it.
# action_catalog.is_reversible says only that the engine records the state before a fix.
$script:Actions = @{
    clear_single_plan = @('Clear one cached query plan', 'Removes one plan from memory, so SQL Server builds a new one the next time that query runs.', 'There is nothing to undo.')
    cycle_errorlog    = @('Start a new SQL Server error log', 'Closes the current error log file and starts a new one. The old file is kept.', 'There is nothing to undo.')
    fix_config_drift  = @('Set the server and database options to best practice', 'Sets MAXDOP and the cost threshold on the server, and turns off auto-shrink and auto-close and sets page verify on databases, where they differ. Changing MAXDOP empties the plan cache, so queries can be slower for a few minutes.', 'It can be undone by hand: every old value is recorded first.')
    grow_file         = @('Grow a database file', 'Makes a data or log file larger in one planned step, so it does not have to grow while people are working.', 'A file can be shrunk again, but that is slow and a separate decision.')
    index_rebuild     = @('Rebuild an index', 'Rebuilds or reorganises one fragmented index. A rebuild can block people who use the table while it runs.', 'There is nothing to undo: the data does not change, and the index definition is recorded first.')
    kill_blocker      = @('End a blocking session', 'Disconnects the session that others are waiting for. Its unfinished work is undone, and its user may see an error.', 'It cannot be undone: the unfinished work of that session is lost.')
    remove_crash_dumps = @('Delete old crash dumps', 'Deletes SQL Server crash dump files that are more than 7 days old and keeps the newest two for diagnosis.', 'It cannot be undone: the files are deleted.')
    repair_corruption = @('Deal with corruption', 'aDBA never repairs damaged data by itself, because a repair can lose data. A person has to confirm a good backup and plan a restore.', '')
    retry_job         = @('Run a failed job again', 'Starts a failed SQL Server Agent maintenance job once more.', 'It cannot be undone once the job has started.')
    run_backup        = @('Back up a database', 'Takes a full or log backup to the configured backup folder.', 'There is nothing to undo: it only adds a backup file.')
    run_checkdb       = @('Check a database for corruption', 'Runs DBCC CHECKDB. It only reads, and uses disk and CPU while it runs.', 'There is nothing to undo.')
    update_statistics = @('Update statistics', 'Refreshes the information SQL Server uses to plan queries on one table.', 'There is nothing to undo: the data does not change.')
}

# What a person can ask aDBA to do about a finding, from the health page.
$script:AskFor = @{
    B1 = @('run_backup&amp;backup_type=full', 'Request a backup'); B2 = @('run_backup&amp;backup_type=log', 'Request a log backup'); C1 = @('run_checkdb', 'Request an integrity check')
}

function Get-ReportActionTitle {
    [CmdletBinding()]
    param([object]$ActionCode)
    if ($script:Actions.ContainsKey([string]$ActionCode)) { return $script:Actions[[string]$ActionCode][0] }
    return [string]$ActionCode
}

function Get-ReportActionText {
    [CmdletBinding()]
    param([object]$ActionCode)
    if ($script:Actions.ContainsKey([string]$ActionCode)) { return $script:Actions[[string]$ActionCode][1] }
    return ''
}

function Get-ReportActionUndo {
    [CmdletBinding()]
    param([object]$ActionCode)
    if ($script:Actions.ContainsKey([string]$ActionCode)) { return $script:Actions[[string]$ActionCode][2] }
    return ''
}

function Get-ReportTargetText {
    <# 'chk:J1:Sales.dbo.Orders' -> 'Sales.dbo.Orders'; empty when the check names no target. #>
    [CmdletBinding()]
    param([object]$TriggerRef)
    return ([string]$TriggerRef -replace '^(chk:[^:]*:?|manual:[^:]*:)', '')
}

function Get-ReportCancelWord {
    <# aDBA closes a change as cancelled for reasons of its own too, and starts the note with which. #>
    [CmdletBinding()]
    param([object]$Note)
    if ([string]$Note -match '^(Not needed|Withdrawn): ') { return $Matches[1] }
    return 'Cancelled'
}

function Get-ReportChangeLine {
    <# One line on what aDBA did or plans about a finding, from a Get-aDBAHealthData change row. #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.Data.DataRow]$Row, [datetime]$Now, [string]$LinkBase)
    $ended = Get-ReportField -Row $Row -Name 'closed_utc'
    $ago = ''
    if ($null -ne $ended) { $ago = ' ' + (Format-ReportAge -Minutes ($Now - [datetime]$ended).TotalMinutes) + ' ago' }
    $note = Get-ReportHtmlText -Value (Get-ReportField -Row $Row -Name 'closed_note')
    $by = ([string](Get-ReportField -Row $Row -Name 'closed_by')) -replace '^approver:', ''
    $word = ''; $after = ''
    switch ([string]$Row['state']) {
        'awaiting_approval' { $word = 'Waiting for a decision' }
        'planned' {
            $word = 'Planned'; $after = ', in the next maintenance window'
            if ("$(Get-ReportField -Row $Row -Name 'must_wait')" -in 'False', '0') { $after = ', within a few minutes' }
        }
        'scheduled' { $word = 'Scheduled'; $after = '.' }
        'implementing' { $word = 'Running now' }
        'implemented' { $word = 'Done' + $ago }
        'failed' { $word = 'Failed' + $ago; if ($note) { $after = '. ' + $note }
            $retry = Get-ReportField -Row $Row -Name 'retry_utc'
            if ($null -ne $retry -and [datetime]$retry -gt $Now) { $after = $after.TrimEnd('.') + '. aDBA leaves this database alone until ' + (Format-ReportTime -Value $retry) + ' UTC, and then tries again if it is still needed' }
        }
        'rejected' { $word = 'Denied' + $ago; if ($by) { $after = ' by ' + (Get-ReportHtmlText -Value $by) } }
        'cancelled' { $word = (Get-ReportCancelWord -Note $note) + $ago; $note = $note -replace '^(Not needed|Withdrawn): ', ''; if ($note) { $after = '. ' + $note } }
        default { $word = [string]$Row['state'] }
    }
    $what = Get-ReportHtmlText -Value (Get-ReportActionTitle -ActionCode $Row['action_code'])
    $id = Get-ReportField -Row $Row -Name 'change_id'
    if ($LinkBase -and $null -ne $id) { $what = '<a href="' + $LinkBase + [long]$id + '">' + $what + '</a>' }
    $target = Get-ReportTargetText -TriggerRef $Row['trigger_ref']
    if ($target) { $what += ', ' + (Get-ReportHtmlText -Value $target) }
    return '<li><b>' + $word + ':</b> ' + $what + $after.TrimEnd('.') + '.</li>'
}

function Get-ReportOverdueText {
    <# Names the databases behind an overdue backup or integrity check, worst first. #>
    [CmdletBinding()]
    param([string]$CanonRef, [System.Data.DataTable]$Protection)
    $spec = @{ B1 = @('full_age_min', 1500); B2 = @('log_age_min', 120); C1 = @('checkdb_age_min', 10080) }
    if ($null -eq $Protection -or -not $spec.ContainsKey($CanonRef)) { return '' }
    $column = $spec[$CanonRef][0]
    $late = @(foreach ($r in $Protection.Rows) {
        if ([string]$r['state_desc'] -ne 'ONLINE' -or ($CanonRef -ne 'C1' -and -not [bool]$r['takes_backups'])) { continue }
        if ($CanonRef -eq 'B2' -and [string]$r['recovery_model_desc'] -ne 'FULL') { continue }
        $age = Get-ReportField -Row $r -Name $column
        if ($null -eq $age -or [long]$age -gt $spec[$CanonRef][1]) {
            [pscustomobject]@{ Name = [string]$r['name']; Age = $(if ($null -eq $age) { [long]::MaxValue } else { [long]$age }) }
        }
    })
    if ($late.Count -eq 0) { return '' }
    $text = (@($late | Sort-Object -Property @{ Expression = 'Age'; Descending = $true }, Name | Select-Object -First 5 | ForEach-Object {
        $_.Name + $(if ($_.Age -eq [long]::MaxValue) { ' (never)' } else { ' (' + (Format-ReportAge -Minutes $_.Age) + ' ago)' }) }) -join ', ')
    if ($late.Count -gt 5) { $text += " and $($late.Count - 5) more" }
    return $text
}

function Get-ReportProtectionHtml {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.Data.DataTable]$Protection)
    $enc = { param($v) Get-ReportHtmlText -Value $v }
    $age = { param($v) if ($null -eq $v) { '<b>never</b>' } else { (Format-ReportAge -Minutes $v) + ' ago' } }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append('<h2>Databases (' + $Protection.Rows.Count + ')</h2><div class="panel scroll"><table><thead><tr><th>Database</th><th>Recovery</th><th class="num">Size</th><th>Last full backup</th><th>Last log backup</th><th>Last clean integrity check</th></tr></thead><tbody>')
    foreach ($r in $Protection.Rows) {
        $size = Get-ReportField -Row $r -Name 'size_mb'
        $sizeText = ''; if ($null -ne $size) { $sizeText = (Format-ReportNumber -Value $size) + ' MB' }
        $name = '<b>' + (& $enc $r['name']) + '</b>'
        if ([string]$r['state_desc'] -ne 'ONLINE') { $name += ' <span class="ref">' + (& $enc ([string]$r['state_desc']).ToLowerInvariant().Replace('_', ' ')) + '</span>' }
        elseif ([bool]$r['is_secondary']) { $name += ' <span class="ref">secondary copy</span>' }
        $full = & $age (Get-ReportField -Row $r -Name 'full_age_min'); $log = & $age (Get-ReportField -Row $r -Name 'log_age_min')
        if ([string]$r['recovery_model_desc'] -eq 'SIMPLE') { $log = 'not needed' }
        [void]$sb.Append('<tr><td>' + $name + '</td><td>' + (& $enc ([string]$r['recovery_model_desc']).ToLowerInvariant().Replace('_', ' ')) + '</td><td class="num nw">' + $sizeText +
            '</td><td>' + $full + '</td><td>' + $log + '</td><td>' + (& $age (Get-ReportField -Row $r -Name 'checkdb_age_min')) + '</td></tr>')
    }
    [void]$sb.Append('</tbody></table></div>')
    return $sb.ToString()
}

function Get-ReportScore {
    <# Same deductions as adba.usp_health_report result set 1. #>
    [CmdletBinding()]
    param([int]$Emergency, [int]$Critical, [int]$Warning, [int]$Info)
    $deduct = [math]::Min(30, $Emergency * 30) + [math]::Min(40, $Critical * 12) + [math]::Min(25, $Warning * 4) + [math]::Min(5, $Info)
    return [int][math]::Max(0, 100 - $deduct)
}

function Get-ReportScoreHistory {
    <#
    .SYNOPSIS
        Daily health score from the check-history table (one row per check per day).
        A check that did not run on a day keeps its previous state; the final day is
        replaced by the score the proc itself reported, so the two never disagree.
    #>
    [CmdletBinding()]
    param([System.Data.DataTable]$History, [int]$CurrentScore)
    if ($null -eq $History -or $History.Rows.Count -eq 0) { return @() }
    $byDay = @{}
    foreach ($r in $History.Rows) {
        $k = ([datetime]$r['day_utc']).ToString('yyyy-MM-dd', $script:Invariant)
        if (-not $byDay.ContainsKey($k)) { $byDay[$k] = [System.Collections.Generic.List[object]]::new() }
        $byDay[$k].Add($r)
    }
    $state = @{}
    $points = @(foreach ($k in ($byDay.Keys | Sort-Object)) {
        foreach ($r in $byDay[$k]) { $state[[string]$r['check_id']] = @([string]$r['severity'], [string]$r['last_status']) }
        $n = @{ Emergency = 0; Critical = 0; Warning = 0; Info = 0 }
        foreach ($s in $state.Values) { if ($s[1] -in 'WARNING', 'CRITICAL' -and $n.ContainsKey($s[0])) { $n[$s[0]]++ } }
        [pscustomobject]@{ Day = $k; Score = (Get-ReportScore -Emergency $n.Emergency -Critical $n.Critical -Warning $n.Warning -Info $n.Info) }
    })
    $points[-1].Score = $CurrentScore
    return $points
}

function Get-ReportSeverityHtml {
    [CmdletBinding()]
    param([string]$Severity)
    if ($Severity -notin 'Emergency', 'Critical', 'Warning', 'Info') { $Severity = 'Info' }
    return '<span class="sev"><span class="mk mk-' + $Severity + '" aria-hidden="true"></span>' + $Severity + '</span>'
}

function Get-ReportRingHtml {
    <# Score dial. The number and grade are always printed, so colour is never the only cue. #>
    [CmdletBinding()]
    param([object]$Score, [string]$Grade, [int]$Size = 132, [switch]$Stale)
    $known = $null -ne $Score
    $colour = 'var(--info)'
    if ($Stale) { $colour = 'var(--info)' }
    elseif ($Grade -in 'A', 'B') { $colour = 'var(--ok)' }
    elseif ($Grade -eq 'C') { $colour = 'var(--warning)' }
    elseif ($Grade -in 'D', 'F') { $colour = 'var(--critical)' }
    $len = 2 * [math]::PI * 52
    $on = 0
    if ($known) { $on = $len * [math]::Min(100, [math]::Max(0, [int]$Score)) / 100 }
    $dash = [string]::Format($script:Invariant, '{0:0.0} {1:0.0}', $on, $len)
    $label = 'No score yet'; $num = '&ndash;'; $sub = 'no data'
    if ($known) { $label = "Health score $Score out of 100, grade $Grade"; $num = [string][int]$Score; $sub = 'grade ' + (Get-ReportHtmlText -Value $Grade) }
    return '<svg class="ring" width="' + $Size + '" height="' + $Size + '" viewBox="0 0 120 120" role="img" aria-label="' + (Get-ReportHtmlText -Value $label) + '">' +
        '<circle class="track" cx="60" cy="60" r="52" fill="none" stroke-width="9"/>' +
        '<circle cx="60" cy="60" r="52" fill="none" stroke="' + $colour + '" stroke-width="9" stroke-dasharray="' + $dash + '" transform="rotate(-90 60 60)"/>' +
        '<text x="60" y="68" text-anchor="middle" font-size="36">' + $num + '</text>' +
        '<text class="g" x="60" y="87" text-anchor="middle" font-size="14">' + $sub + '</text></svg>'
}

function Get-ReportTrendHtml {
    <# Single-series daily score line on a fixed 0-100 scale; hover a day for its score. #>
    [CmdletBinding()]
    param([object[]]$Points, [int]$Height = 110)
    $pts = @($Points | Where-Object { $null -ne $_ })
    if ($pts.Count -lt 2) { return '' }
    $w = 360; $left = 26; $right = 34; $top = 8; $bottom = 20
    $plotW = $w - $left - $right; $plotH = $Height - $top - $bottom
    $step = $plotW / ($pts.Count - 1)
    $fmt = { param($v) ([double]$v).ToString('0.0', $script:Invariant) }
    $day = { param($d) [datetime]::ParseExact([string]$d, 'yyyy-MM-dd', $script:Invariant).ToString('d MMM', $script:Invariant) }
    $xy = [System.Collections.Generic.List[string]]::new(); $hits = [System.Text.StringBuilder]::new()
    $x = 0.0; $y = 0.0
    for ($i = 0; $i -lt $pts.Count; $i++) {
        $x = $left + $i * $step; $y = $top + $plotH * (1 - [double]$pts[$i].Score / 100)
        $xy.Add((& $fmt $x) + ',' + (& $fmt $y))
        [void]$hits.Append('<rect class="hit" x="' + (& $fmt ($x - $step / 2)) + '" y="0" width="' + (& $fmt $step) + '" height="' + $Height + '"><title>' + (& $day $pts[$i].Day) + ': ' + [int]$pts[$i].Score + '</title></rect>')
    }
    $base = $top + $plotH
    $label = "Daily health score, $(& $day $pts[0].Day) to $(& $day $pts[-1].Day): from $([int]$pts[0].Score) to $([int]$pts[-1].Score)"
    return '<svg class="trend" viewBox="0 0 ' + $w + ' ' + $Height + '" role="img" aria-label="' + $label + '">' +
        '<line class="base" x1="' + $left + '" x2="' + ($w - $right) + '" y1="' + $top + '" y2="' + $top + '"/><line class="base" x1="' + $left + '" x2="' + ($w - $right) + '" y1="' + $base + '" y2="' + $base + '"/>' +
        '<text x="' + ($left - 6) + '" y="' + ($top + 4) + '" text-anchor="end">100</text><text x="' + ($left - 6) + '" y="' + ($base + 4) + '" text-anchor="end">0</text>' +
        '<polyline class="ln" points="' + ($xy -join ' ') + '"/><circle class="pt" cx="' + (& $fmt $x) + '" cy="' + (& $fmt $y) + '" r="5"/>' +
        '<text class="last" x="' + (& $fmt ($x + 9)) + '" y="' + (& $fmt ($y + 4)) + '">' + [int]$pts[-1].Score + '</text>' +
        '<text x="' + $left + '" y="' + ($Height - 4) + '">' + (& $day $pts[0].Day) + '</text><text x="' + ($w - $right) + '" y="' + ($Height - 4) + '" text-anchor="end">' + (& $day $pts[-1].Day) + '</text>' +
        $hits.ToString() + '</svg>'
}

function Get-ReportPageStart {
    <# Everything up to the page's own content. NavHtml and ExtraCss are trusted, ready-made markup. #>
    [CmdletBinding()]
    param([string]$Title, [string]$Strapline, [string]$When, [int]$RefreshSeconds = 0, [string]$NavHtml, [string]$ExtraCss)
    $refresh = ''; $updated = ''
    if ($When) { $updated = '<div class="when">Updated ' + (Get-ReportHtmlText -Value $When) + ' UTC</div>' }
    if ($RefreshSeconds -gt 0) { $refresh = '<meta http-equiv="refresh" content="' + $RefreshSeconds + '">' }
    return '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">' + $refresh +
        '<title>' + (Get-ReportHtmlText -Value $Title) + '</title><style>' + $script:Css + $ExtraCss + '</style></head><body>' +
        '<header class="top"><div class="top-in"><div class="brand">a<b>DBA</b><span>' + (Get-ReportHtmlText -Value $Strapline) + '</span></div>' +
        $updated + '</div></header>' + $NavHtml + '<main class="wrap">'
}

function Get-ReportCheckGridHtml {
    <# One row per check, one column per day, showing the worst state seen that day. #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.Data.DataTable]$History, [switch]$HideRef)
    $days = @($History.Rows | ForEach-Object { ([datetime]$_['day_utc']).Date } | Sort-Object -Unique)
    $checks = [ordered]@{}
    foreach ($r in $History.Rows) {
        $id = [string]$r['check_id']
        if (-not $checks.Contains($id)) {
            $checks[$id] = [pscustomobject]@{ Ref = [string]$r['canon_ref']; Domain = [string]$r['domain']; Title = (Get-ReportCheckTitle -CheckName $r['check_name'] -CanonRef $r['canon_ref']); Days = @{} }
        }
        $checks[$id].Days[([datetime]$r['day_utc']).Date] = [string]$r['worst_status']
    }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append('<div class="key"><span><span class="b"></span>OK</span><span><span class="b b-WARNING"></span>Warning level</span><span><span class="b b-CRITICAL"></span>Critical level</span><span><span class="b b-none"></span>Did not run</span></div>')
    [void]$sb.Append('<div class="scroll"><table class="grid"><thead><tr><th>Check</th>')
    foreach ($d in $days) { [void]$sb.Append('<th class="d" scope="col">' + $d.ToString('d MMM', $script:Invariant) + '</th>') }
    [void]$sb.Append('</tr></thead><tbody>')
    $domain = ''
    foreach ($c in ($checks.Values | Sort-Object -Property Domain, Ref, Title)) {
        if ($c.Domain -ne $domain) {
            $domain = $c.Domain; $name = $domain
            if ($script:DomainNames.ContainsKey($domain)) { $name = $script:DomainNames[$domain] }
            [void]$sb.Append('<tr class="dom"><td colspan="' + ($days.Count + 1) + '">' + (Get-ReportHtmlText -Value $name) + '</td></tr>')
        }
        [void]$sb.Append('<tr><td class="n">' + (Get-ReportHtmlText -Value $c.Title) + $(if (-not $HideRef) { '<span class="ref">' + (Get-ReportHtmlText -Value $c.Ref) + '</span>' }) + '</td>')
        foreach ($d in $days) {
            $cls = 'b b-none'; $text = 'did not run'
            if ($c.Days.ContainsKey($d)) {
                $st = $c.Days[$d]; $text = $st
                if ($st -in 'WARNING', 'CRITICAL') { $cls = "b b-$st" } elseif ($st -eq 'OK') { $cls = 'b' }
            }
            $tip = Get-ReportHtmlText -Value ('{0}: {1}' -f $d.ToString('d MMM', $script:Invariant), $text)
            [void]$sb.Append('<td class="c"><span class="' + $cls + '" role="img" title="' + $tip + '" aria-label="' + $tip + '"></span></td>')
        }
        [void]$sb.Append('</tr>')
    }
    [void]$sb.Append('</tbody></table></div>')
    return $sb.ToString()
}

function ConvertTo-HealthReportHtml {
    <#
    .SYNOPSIS
        Renders adba.usp_health_report's result sets (six, or seven on newer versions), plus the optional per-day
        check history, as one page. Without the history the page simply omits the
        trend, the check grid and the "open for" ages.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Data.DataSet]$Data,
        [System.Data.DataTable]$History,
        [Parameter(Mandatory = $true)][string]$SqlInstance,
        [Parameter(Mandatory = $true)][hashtable]$Brand,
        [string]$ApprovalsUrl,
        [string]$FleetUrl,
        [string]$DisplayName,
        # Daily scores (Day, Score) when there is no check history, as on the central server.
        [object[]]$ScoreHistory,
        # Set when this server has stopped reporting: the page is then its last known state.
        [string]$StoppedNotice,
        [switch]$Central,
        # From Get-aDBAHealthData: what aDBA did about each finding, each database's backups, and the jobs that failed.
        [System.Data.DataTable]$Changes,
        [System.Data.DataTable]$Protection,
        [System.Data.DataTable]$FailedJobs,
        # Set by the app: NavHtml, ExtraCss, MessageHtml, CanAccept.
        [hashtable]$App
    )
    $findings = $Data.Tables[1]; $remed = $Data.Tables[2]; $approvals = $Data.Tables[3]
    $enc = { param($v) Get-ReportHtmlText -Value $v }
    if ($Data.Tables[0].Rows.Count -eq 0) { throw 'The health report returned no score row.' }
    $s = $Data.Tables[0].Rows[0]
    $now = [datetime]$s['generated_utc']
    if (-not $DisplayName) { $DisplayName = $SqlInstance }
    $hasHistory = ($null -ne $History -and $History.Rows.Count -gt 0)
    $since = @{}
    if ($hasHistory) { foreach ($r in $History.Rows) { $since[[string]$r['canon_ref']] = $r } }

    $sb = [System.Text.StringBuilder]::new()
    $add = { param($h) [void]$sb.Append($h) }
    & $add (Get-ReportPageStart -Title "$DisplayName - aDBA" -Strapline $(if ($App) { 'Automated SQL Server DBA' } else { 'SQL Server monitoring by SQLOPTIMISE' }) -When (Format-ReportTime -Value $now) -NavHtml $(if ($App) { $App.NavHtml }) -ExtraCss $(if ($App) { $App.ExtraCss }))
    if ($App) { & $add $App.MessageHtml }
    if ($FleetUrl) { & $add ('<a class="back" href="' + (& $enc $FleetUrl) + '">&larr; All servers</a>') }

    # Things that make the rest of the page less trustworthy come first.
    $q = $null
    if ($Data.Tables[5].Rows.Count -gt 0) { $q = $Data.Tables[5].Rows[0] }
    $notices = [System.Text.StringBuilder]::new()
    if ($StoppedNotice) { [void]$notices.Append('<div class="notice" role="alert"><div><strong>This page is out of date</strong><p>' + (& $enc $StoppedNotice) + '</p></div></div>') }
    if ($q) {
        $pending = [long](Get-ReportField -Row $q -Name 'outbound_pending_count')
        $oldest = Get-ReportField -Row $q -Name 'outbound_oldest_pending_age_min'
        if ($pending -gt 0 -and $null -ne $oldest -and $oldest -ge $script:DeliveryStalledMinutes) {
            [void]$notices.Append('<div class="notice" role="alert"><div><strong>Alerts from this server are not being delivered</strong><p>' + (Format-ReportNumber -Value $pending) +
                ' messages are waiting and the oldest has waited ' + (Format-ReportAge -Minutes $oldest) + '. Check that the notification sender is running.</p></div></div>')
        }
    }
    if ($approvals.Rows.Count -gt 0) {
        $live = @($approvals.Rows | Where-Object { $e = Get-ReportField -Row $_ -Name 'expires_utc'; $null -eq $e -or [datetime]$e -ge $now })
        if ($live.Count -eq 1) { $title = '1 fix is waiting for your approval' }
        elseif ($live.Count -gt 1) { $title = "$($live.Count) fixes are waiting for your approval" }
        elseif ($approvals.Rows.Count -eq 1) { $title = '1 approval request expired without an answer' }
        else { $title = "$($approvals.Rows.Count) approval requests expired without an answer" }
        $link = ''; if ($ApprovalsUrl -match '^(https?:/)?/') { $link = ' <a href="' + (& $enc $ApprovalsUrl) + '">Review and decide</a>' }
        [void]$notices.Append('<div class="notice warn"><div><strong>' + $title + '</strong><p>The oldest request was made ' +
            (Format-ReportAge -Minutes $approvals.Rows[0]['waiting_minutes']) + ' ago.' + $link + '</p></div></div>')
    }

    $parts = @(foreach ($p in @(@('emergency_count', 'emergency'), @('critical_count', 'critical'), @('warning_count', 'warning'), @('info_count', 'information'))) {
        if ([int]$s[$p[0]] -gt 0) { "$($s[$p[0]]) $($p[1])" }
    })
    $headline = "All $($s['checks_evaluated']) checks are passing."
    if ($parts.Count -gt 0) {
        $list = $parts[0]; if ($parts.Count -gt 1) { $list = ($parts[0..($parts.Count - 2)] -join ', ') + ' and ' + $parts[-1] }
        $noun = 'findings'; if ($findings.Rows.Count -eq 1) { $noun = 'finding' }
        $headline = "$list $noun from $($s['checks_evaluated']) checks."
    }
    & $add ('<h1>' + (& $enc $DisplayName) + '</h1><p class="lede" style="margin-bottom:18px">' + (& $enc $headline) + '</p>' + $notices.ToString())

    # Score and trend
    $points = @(Get-ReportScoreHistory -History $History -CurrentScore ([int]$s['health_score']))
    if (-not $hasHistory -and $ScoreHistory) { $points = @($ScoreHistory) }
    $trend = Get-ReportTrendHtml -Points $points
    & $add ('<section class="panel hero"><div>' + (Get-ReportRingHtml -Score $s['health_score'] -Grade ([string]$s['health_grade'])) + '</div><div><h3>Health score</h3><p class="lede">Starts at 100 and drops for each open finding, most for the severe ones.</p></div>')
    if ($trend) { & $add ('<div class="t"><p class="cap">Score by day</p>' + $trend + '</div>') }
    & $add '</section>'

    # Findings
    & $add ('<h2>Needs attention (' + $findings.Rows.Count + ')</h2>')
    if ($findings.Rows.Count -eq 0) { & $add '<div class="panel"><p class="empty">Nothing is open. Every check passed the last time it ran.</p></div>' }
    else {
        & $add '<div class="panel list">'
        foreach ($r in $findings.Rows) {
            $ref = [string]$r['canon_ref']
            $reading = Get-ReportCheckReading -CanonRef $ref -Value (Get-ReportField -Row $r -Name 'check_value')
            # Versions without result set 7 also scored 9999 when no database used full recovery.
            if ($ref -eq 'B2' -and $Data.Tables.Count -lt 7 -and [double](Get-ReportField -Row $r -Name 'check_value') -ge 9999) { $reading = 'No log backup on record. This version also shows that when no database uses full recovery.' }
            $overdue = Get-ReportOverdueText -CanonRef $ref -Protection $Protection
            if ($overdue) { $reading = "Overdue: $overdue." }
            if ($ref -eq 'G1' -and $FailedJobs -and $FailedJobs.Rows.Count -gt 0) {
                $reading = 'Failed: ' + (@($FailedJobs.Rows | Select-Object -First 5 | ForEach-Object { [string]$_['name'] + ' (' + ([datetime]$_['failed_at']).ToString('d MMM HH:mm', [cultureinfo]::InvariantCulture) + ' server time)' }) -join ', ')
                if ($FailedJobs.Rows.Count -gt 5) { $reading += " and $($FailedJobs.Rows.Count - 5) more" }
                $reading += '.'
            }
            if ($reading) { $reading = '<span class="val">' + (& $enc $reading) + '</span> ' }
            $age = ''
            $rowOk = Get-ReportField -Row $r -Name 'last_ok_utc'
            if ($null -ne $rowOk) { $age = '<b>' + (Format-ReportAge -Minutes ($now - [datetime]$rowOk).TotalMinutes) + '</b> since last OK' }
            elseif ($since.ContainsKey($ref)) {
                $ok = Get-ReportField -Row $since[$ref] -Name 'last_ok_utc'; $first = Get-ReportField -Row $since[$ref] -Name 'first_seen_utc'
                if ($null -ne $ok) { $age = '<b>' + (Format-ReportAge -Minutes ($now - [datetime]$ok).TotalMinutes) + '</b> since last OK' }
                elseif ($null -ne $first) { $age = '<b>' + (Format-ReportAge -Minutes ($now - [datetime]$first).TotalMinutes) + '</b> never OK on record' }
            }
            $next = ''
            if ($script:NextSteps.ContainsKey($ref)) { $next = '<p class="next"><b>Next step:</b> ' + (& $enc $script:NextSteps[$ref]) + '</p>' }
            # What aDBA did or plans about it. A check that runs per database only gets its own database's changes.
            $about = @(if ($Changes) {
                foreach ($c in $Changes.Rows) {
                    $target = Get-ReportTargetText -TriggerRef $c['trigger_ref']
                    if ([string]$c['canon_ref'] -eq $ref -and ($ref -notin 'D1', 'J1', 'J2' -or -not $target -or ([string]$r['check_name']).EndsWith($target.Split('.')[0]))) { $c }
                }
            })
            $lines = @(foreach ($c in $about) { Get-ReportChangeLine -Row $c -Now $now -LinkBase $(if ($App) { '/changes/view?id=' }) })
            $open = @($about | Where-Object { $null -eq (Get-ReportField -Row $_ -Name 'closed_utc') })
            $fixed = @($about | Where-Object { [string]$_['state'] -eq 'implemented' -and [datetime]$_['closed_utc'] -gt [datetime]$r['last_evaluated_utc'] })
            if ($fixed.Count -gt 0 -and $open.Count -eq 0) { $next = '<p class="next"><b>aDBA made a fix since this check last ran.</b> It is checking again; look back in a few minutes.</p>' }
            elseif ($App -and $open.Count -eq 0 -and $script:AskFor.ContainsKey($ref)) { $next += '<p><a href="/changes/new?action=' + $script:AskFor[$ref][0] + '">' + $script:AskFor[$ref][1] + '</a></p>' }
            if ($lines.Count -gt 0) { $next += '<ul class="done">' + ($lines[0..([math]::Min(3, $lines.Count) - 1)] -join '') + '</ul>' }
            if ($App -and $App.CanAccept -and [string]$r['severity'] -ne 'Emergency' -and $null -ne (Get-ReportField -Row $r -Name 'check_id')) {
                $next += '<p><a href="/risk?check=' + [long]$r['check_id'] + '">Accept this risk</a></p>'
            }
            & $add ('<article class="item"><div>' + (Get-ReportSeverityHtml -Severity ([string]$r['severity'])) + '</div><div><h3>' + (& $enc (Get-ReportCheckTitle -CheckName $r['check_name'] -CanonRef $ref)) +
                $(if (-not $App) { '<span class="ref">' + (& $enc $ref) + '</span>' }) + '</h3><p>' + $reading + 'Risk: ' + (& $enc $r['detects']) + '. Checked ' + (Format-ReportTime -Value $r['last_evaluated_utc']) + ' UTC.</p>' + $next + '</div><div class="age">' + $age + '</div></article>')
        }
        & $add '</div>'
    }

    if ($Protection -and $Protection.Rows.Count -gt 0) { & $add (Get-ReportProtectionHtml -Protection $Protection) }

    # Approvals. The app has a page for them.
    if (-not $App -and $approvals.Rows.Count -gt 0) {
        & $add '<h2>Waiting for approval</h2><div class="panel scroll"><table><thead><tr><th>Severity</th><th>Request</th><th>Action</th><th>Waiting</th></tr></thead><tbody>'
        foreach ($r in $approvals.Rows) {
            $expired = ''; $exp = Get-ReportField -Row $r -Name 'expires_utc'
            if ($null -ne $exp -and [datetime]$exp -lt $now) { $expired = '<br><span class="ref" style="margin:0">expired ' + (Format-ReportTime -Value $exp) + '</span>' }
            & $add ('<tr><td>' + (Get-ReportSeverityHtml -Severity ([string]$r['incident_severity'])) + '</td><td>' + (& $enc $r['incident_summary']) + '</td><td>' + (& $enc (Get-ReportActionTitle -ActionCode $r['action_code'])) + '</td><td class="nw">' + (Format-ReportAge -Minutes $r['waiting_minutes']) + $expired + '</td></tr>')
        }
        & $add '</tbody></table></div>'
    }

    # Every check, by day
    if ($hasHistory) { & $add ('<h2>Every check, day by day</h2><div class="panel">' + $(if ($App) { '<details style="margin:0"><summary>Show the last 14 days</summary>' }) + '<p class="cap">Each bar is the worst level that day. The level is how far a check went past its limit; the severity in the list above is how much that check matters.</p>' + (Get-ReportCheckGridHtml -History $History -HideRef:([bool]$App)) + $(if ($App) { '</details>' }) + '</div>') }

    # Automatic fixes: grouped, because one failing job can write dozens of identical rows. The app has a page for them.
    if (-not $App) {
        & $add '<h2>Automatic fixes</h2><div class="panel">'
        if ($remed.Rows.Count -eq 0) { & $add '<p class="empty">aDBA did not attempt any fixes in this period.</p>' }
        else {
            & $add '<div class="scroll"><table><thead><tr><th>Action</th><th>Triggered by</th><th class="num">Attempts</th><th>Outcomes</th><th>Latest (UTC)</th><th>Latest message</th></tr></thead><tbody>'
            $groups = $remed.Rows | Group-Object -Property { [string]$_['action_code'] + '|' + [string]$_['trigger_ref'] } | Sort-Object -Property Count -Descending
            foreach ($g in $groups) {
                $latest = $g.Group[0]
                $out = @($g.Group | Group-Object -Property { [string]$_['outcome'] } | Sort-Object -Property Count -Descending | ForEach-Object { "$($_.Count) $($_.Name)" }) -join ', '
                $err = @($g.Group | ForEach-Object { Get-ReportField -Row $_ -Name 'error_text' } | Where-Object { $_ }) | Select-Object -First 1
                & $add ('<tr><td class="nw">' + (& $enc (Get-ReportActionTitle -ActionCode $latest['action_code'])) + '</td><td>' + (& $enc ([string]$latest['trigger_ref'] -replace '^chk:', '')) + '</td><td class="num">' + $g.Count + '</td><td>' + (& $enc $out) + '</td><td class="nw">' + (Format-ReportTime -Value $latest['started_utc']) + '</td><td>' + (& $enc $err) + '</td></tr>')
            }
            & $add ('</tbody></table></div><details><summary>Show all ' + $remed.Rows.Count + ' attempts</summary><div class="scroll"><table><thead><tr><th>Started (UTC)</th><th>Action</th><th>Tier</th><th>Outcome</th><th>By</th><th class="num">Took</th></tr></thead><tbody>')
            foreach ($r in $remed.Rows) {
                $took = 'not recorded'
                if ($null -ne (Get-ReportField -Row $r -Name 'completed_utc')) { $took = (Format-ReportNumber -Value $r['duration_ms']) + ' ms' }
                & $add ('<tr><td class="nw">' + (Format-ReportTime -Value $r['started_utc']) + '</td><td>' + (& $enc (Get-ReportActionTitle -ActionCode $r['action_code'])) + '</td><td>' + (& $enc $r['tier']) + '</td><td>' + (& $enc $r['outcome']) + '</td><td>' + (& $enc $r['actor']) + '</td><td class="num nw">' + $took + '</td></tr>')
            }
            & $add '</tbody></table></div></details>'
        }
        & $add '</div>'
    }

    # aDBA's own state
    & $add '<h2>How aDBA itself is doing</h2><div class="panel"><dl class="facts">'
    if ($q) {
        & $add ('<div><dt>Alerts waiting to send</dt><dd>' + (Format-ReportNumber -Value $q['outbound_pending_count']) + '<small>' + (Format-ReportNumber -Value $q['outbound_failed_count']) + ' failed</small></dd></div>')
        & $add ('<div><dt>Engine queue</dt><dd>' + (Format-ReportNumber -Value $q['queue_pending_count']) + '<small>' + (Format-ReportNumber -Value $q['queue_stuck_count']) + ' stuck for longer than the report window</small></dd></div>')
    }
    if ($Data.Tables[4].Rows.Count -gt 0) {
        $m = $Data.Tables[4].Rows[0]
        $total = [int]$m['baseline_grains_total']; $mature = [int]$m['baseline_grains_mature']
        $note = 'ready to set their own alert limits'
        if ($total -eq 0) { $note = 'no adaptive metrics are configured' }
        elseif ($mature -lt $total) {
            $note = 'learned so far; the rest use fixed limits. New installs need about 14 days'
            $start = $null
            if ($hasHistory) { $start = @($History.Rows | ForEach-Object { Get-ReportField -Row $_ -Name 'first_seen_utc' } | Where-Object { $null -ne $_ } | Sort-Object)[0] }
            if ($null -ne $start -and ($now - [datetime]$start).TotalDays -gt 21) { $note = 'learned after ' + (Format-ReportAge -Minutes ($now - [datetime]$start).TotalMinutes) + ' of data. About 14 days is normal, so check the baseline job' }
        }
        & $add ('<div><dt>Baselines</dt><dd>' + $mature + ' of ' + $total + '<small>' + (& $enc $note) + '</small></dd></div>')
    }
    & $add '</dl>'
    # Result set 7 (newer aDBA versions): what aDBA is failing to monitor or deliver.
    if ($Data.Tables.Count -gt 6 -and $Data.Tables[6].Rows.Count -gt 0) {
        & $add '<h3 style="margin-top:22px">Gaps in monitoring</h3><ul>'
        foreach ($r in $Data.Tables[6].Rows) { & $add ('<li>' + (& $enc $r['detail']) + '</li>') }
        & $add '</ul>'
    }
    & $add '</div>'
    if ($App) {
        & $add '</main></body></html>'
        return $sb.ToString()
    }
    & $add ('<p class="foot">Read-only snapshot by ' + (& $enc $Brand.ProductName) + $(if ($Central) { ', from the summary this server sent. <a href' } else { '. No data left this machine. <a href' }) + '="' + (& $enc $Brand.QuickStartUrl) + '">Quick start and check catalogue</a></p></main></body></html>')
    return $sb.ToString()
}

function ConvertTo-FleetReportHtml {
    <#
    .SYNOPSIS
        Renders the all-servers page, worst first. Each -Server object has: Name, Unreachable,
        Score, Grade, Findings (objects with Severity and Title), PendingApprovals,
        OutboundPending, OutboundOldestMinutes, History (Day, Score), LastSuccessUtc, ReportUrl.
        From a central server also: Status (stopped, checks_stopped, pending_approval, reporting),
        Environment, MutedUntilUtc, KeyId.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Server,
        [Parameter(Mandatory = $true)][datetime]$GeneratedUtc,
        [Parameter(Mandatory = $true)][hashtable]$Brand,
        [int]$RefreshSeconds = 300,
        # A problem with the central server itself, which makes the rest of the page unreliable.
        [string]$CentralNotice,
        # The page comes from a central server that servers report to, not from connecting to each one.
        [switch]$Central
    )
    $enc = { param($v) Get-ReportHtmlText -Value $v }
    $opt = { param($o, $n) $p = $o.PSObject.Properties[$n]; if ($null -ne $p) { $p.Value } }
    $waiting = @($Server | Where-Object { (& $opt $_ 'Status') -eq 'pending_approval' })
    $Server = @($Server | Where-Object { (& $opt $_ 'Status') -ne 'pending_approval' })
    $idle = @($Server | Where-Object { (& $opt $_ 'Status') -eq 'checks_stopped' })
    $down = @($Server | Where-Object { $_.Unreachable })
    $up = @($Server | Where-Object { -not $_.Unreachable })
    $stalled = @($up | Where-Object { $_.OutboundPending -gt 0 -and $_.OutboundOldestMinutes -ge $script:DeliveryStalledMinutes })
    $sb = [System.Text.StringBuilder]::new()
    $add = { param($h) [void]$sb.Append($h) }
    & $add (Get-ReportPageStart -Title 'All servers - aDBA' -Strapline 'SQL Server monitoring by SQLOPTIMISE' -When (Format-ReportTime -Value $GeneratedUtc) -RefreshSeconds $RefreshSeconds)
    $lede = "$($up.Count) of $($Server.Count) servers reported in the last run."
    if ($Central) { $lede = "$($up.Count) of $($Server.Count) servers are reporting." }
    & $add ('<h1>All servers</h1><p class="lede" style="margin-bottom:18px">' + $lede + '</p>')
    if ($CentralNotice) { & $add ('<div class="notice" role="alert"><div><strong>The central server is not receiving summaries</strong><p>' + (& $enc $CentralNotice) + '</p></div></div>') }
    $downTitle = 'Cannot reach '; if ($Central) { $downTitle = 'No longer reporting: ' }
    if ($down.Count -gt 0) { & $add ('<div class="notice" role="alert"><div><strong>' + $downTitle + (& $enc (($down | ForEach-Object { $_.Name }) -join ', ')) + '</strong><p>Nothing is known about its current health. The score shown is from its last successful run.</p></div></div>') }
    if ($idle.Count -gt 0) { & $add ('<div class="notice warn"><div><strong>Checks have stopped on ' + (& $enc (($idle | ForEach-Object { $_.Name }) -join ', ')) + '</strong><p>The server is up and reporting, but its findings are not being refreshed. Check SQL Server Agent there.</p></div></div>') }
    if ($waiting.Count -gt 0) { & $add ('<div class="notice warn"><div><strong>Waiting for approval: ' + (& $enc (($waiting | ForEach-Object { "$($_.Name) (key $(& $opt $_ 'KeyId'))" }) -join ', ')) + '</strong><p>If you expect it, approve it with Set-aDBAFleetServer.ps1 -Approve. Its findings appear after that.</p></div></div>') }
    if ($stalled.Count -gt 0) { & $add ('<div class="notice" role="alert"><div><strong>Alerts are not being delivered from ' + (& $enc (($stalled | ForEach-Object { $_.Name }) -join ', ')) + '</strong><p>Until this is fixed, this page is the only place problems will show up.</p></div></div>') }
    if ($Server.Count -eq 0) {
        $none = 'No servers are configured yet. Add one to the instances file and run the export again.'
        if ($Central) { $none = 'No servers report here yet. Add one with Set-aDBAFleetServer.ps1 -NewKey.' }
        & $add ('<div class="panel"><p class="empty">' + $none + '</p></div>')
    }
    else {
        & $add '<div class="panel list">'
        foreach ($x in ($Server | Sort-Object -Property @{ Expression = { -not $_.Unreachable } }, @{ Expression = { (& $opt $_ 'Status') -ne 'checks_stopped' } }, @{ Expression = { $_.Score } }, Name)) {
            $cls = 'srv'; if ($x.Unreachable) { $cls = 'srv down' }
            & $add ('<article class="' + $cls + '"><div>' + (Get-ReportRingHtml -Score $x.Score -Grade ([string]$x.Grade) -Size 84 -Stale:$x.Unreachable) + '</div><div><h3>')
            if ($x.ReportUrl) { & $add ('<a href="' + (& $enc $x.ReportUrl) + '">' + (& $enc $x.Name) + '</a>') } else { & $add (& $enc $x.Name) }
            & $add '</h3>'
            $muted = & $opt $x 'MutedUntilUtc'
            $tags = @(@((& $opt $x 'Environment'), $(if ($muted) { 'alerts muted until ' + (Format-ReportTime -Value $muted) + ' UTC' })) | Where-Object { $_ })
            if ($tags.Count -gt 0) { & $add ('<p>' + (& $enc ($tags -join ', ')) + '</p>') }
            if ($x.Unreachable) {
                $seen = 'It has never reported.'
                if ($null -ne $x.LastSuccessUtc) { $seen = 'Last reported ' + (Format-ReportTime -Value $x.LastSuccessUtc) + ' UTC, ' + (Format-ReportAge -Minutes ($GeneratedUtc - [datetime]$x.LastSuccessUtc).TotalMinutes) + ' ago.' }
                $word = 'Unreachable'; if ($Central) { $word = 'Stopped reporting' }
                & $add ('<p><span class="sev"><span class="mk mk-Down" aria-hidden="true"></span>' + $word + '</span></p><p>' + $seen + '</p></div><div></div><div></div></article>')
                continue
            }
            $bits = @()
            if ($x.PendingApprovals -gt 0) { $bits += "$($x.PendingApprovals) approval request(s) open" }
            if ($x.OutboundPending -gt 0) { $bits += (Format-ReportNumber -Value $x.OutboundPending) + ' alerts unsent' }
            & $add ('<p>' + (& $enc ($bits -join ', ')) + '</p></div><div>')
            $items = @($x.Findings)
            if ($null -eq $x.Score) { & $add '<span class="sev"><span class="mk mk-Wait" aria-hidden="true"></span>Waiting for its first summary</span>' }
            elseif ($items.Count -eq 0 -and (& $opt $x 'Status') -eq 'checks_stopped') { & $add '<span class="sev"><span class="mk mk-Wait" aria-hidden="true"></span>Nothing was open when its checks last ran</span>' }
            elseif ($items.Count -eq 0) { & $add '<span class="sev"><span class="mk mk-OK" aria-hidden="true"></span>All checks passing</span>' }
            else {
                & $add '<ul>'
                foreach ($f in ($items | Select-Object -First 4)) {
                    $sev = [string]$f.Severity; if ($sev -notin 'Emergency', 'Critical', 'Warning') { $sev = 'Info' }
                    & $add ('<li><span class="mk mk-' + $sev + '" role="img" aria-label="' + $sev + '" title="' + $sev + '"></span>' + (& $enc $f.Title) + '</li>')
                }
                if ($items.Count -gt 4) { & $add ('<li class="ref" style="margin:0">and ' + ($items.Count - 4) + ' more</li>') }
                & $add '</ul>'
            }
            & $add ('</div><div>' + (Get-ReportTrendHtml -Points @($x.History) -Height 100) + '</div></article>')
        }
        & $add '</div>'
    }
    & $add ('<p class="foot">Read-only snapshot by ' + (& $enc $Brand.ProductName) + '. If the time at the top is old, the export has stopped running.</p></main></body></html>')
    return $sb.ToString()
}

Export-ModuleMember -Function ConvertTo-HealthReportHtml, Get-ReportHtmlText, Format-ReportTime, Format-ReportNumber, Get-ReportSeverityHtml, Get-ReportPageStart,
    Get-ReportActionTitle, Get-ReportActionText, Get-ReportActionUndo, Get-ReportTargetText, Get-ReportCancelWord, ConvertTo-FleetReportHtml, Get-ReportScoreHistory, Get-ReportScore, Get-ReportCheckTitle, Get-ReportCheckReading, Format-ReportAge, Get-ReportField
