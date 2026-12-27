<#
.SYNOPSIS
    The pages of the aDBA app: Health, Changes, Activity and Settings.

.DESCRIPTION
    Pure functions from tables (aDBAAppData.psm1) to HTML: no SQL, no files, no network. The pages
    use the report's frame and styles, and have no JavaScript and no external assets. Every value
    from SQL or a person is HTML-encoded. Every form carries the page's single-use nonce.

    $App, passed to every page: User, IsAdmin, CanChange (the page's own SQL login may change
    settings), Nonce, Pending (requests waiting) and Message / Error (text for the top of the page).

    ASCII only: Windows PowerShell 5.1 misreads a BOM-less UTF-8 file.
#>

Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'aDBAReportHtml.psm1')
Import-Module (Join-Path $PSScriptRoot 'aDBAApprovalPortal.psm1')

$script:Invariant = [cultureinfo]::InvariantCulture
$script:Days = @('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat')   # bit 0 = Sunday, as in adba.maintenance_window
$script:Domains = @{
    A = 'Availability'; B = 'Backups'; C = 'Integrity'; D = 'Space'; E = 'Performance'; F = 'Blocking and deadlocks'; G = 'Agent jobs'
    H = 'Configuration'; I = 'Replicas and restarts'; J = 'Indexes and statistics'; K = 'Security'; L = 'Newer features'; M = 'Patching'; N = 'Mirroring'
}
$script:Channels = @{ EMAIL = 'Email'; TEAMS = 'Microsoft Teams'; SLACK = 'Slack'; DISCORD = 'Discord'; PAGER = 'Pager'; ROLLUP = 'Central server' }
$script:States = @{
    awaiting_approval = 'Waiting for a decision'; scheduled = 'Scheduled'; implementing = 'Running now'; implemented = 'Done'
    failed = 'Failed'; rejected = 'Denied'; cancelled = 'Cancelled'
}
$script:Modes = [ordered]@{
    detect_only         = @('Only watch', 'aDBA finds and reports problems. It changes nothing unless a person asks for a change here and it is approved.')
    approval            = @('Ask first', 'aDBA proposes fixes and waits for a person to approve each one.')
    auto_within_windows = @('Fix automatically', 'aDBA runs the fixes marked Automatic below by itself, heavy ones only inside a maintenance window. It still asks about the rest.')
}
$script:WindowTypes = [ordered]@{
    maintenance = 'Maintenance: heavy fixes may run'; blackout = 'Blackout: no fixes that need a window'; quiet = 'Quiet: only emergency alerts are sent'
}
# What a person can ask for, and the fields each request needs.
$script:Raise = [ordered]@{
    run_backup = @('backup_type'); run_checkdb = @(); update_statistics = @('schema_name', 'object_name')
    index_rebuild = @('schema_name', 'object_name', 'index_name'); grow_file = @('file_name', 'new_size_mb')
}

# Of those, the ones that wait for a maintenance window unless the person asking says otherwise.
$script:Windowed = @('run_backup', 'run_checkdb', 'update_statistics', 'index_rebuild')

$script:GuardText = @{
    app_allowlist = 'Its program is not on your list of programs aDBA may disconnect.'
    small_rollback = 'It has unfinished work that could take a while to undo.'
    victim_count = 'Too few sessions are waiting, or not for long enough, to act without asking.'
    not_system = 'It may be a system, backup or replication session.'
}

function ConvertTo-Text { param([object]$Value) return (Get-ReportHtmlText -Value $Value) }

function Get-Cell {
    # A column's value, or $null for DBNull.
    param($Row, [string]$Name)
    return (Get-ReportField -Row $Row -Name $Name)
}

function Get-PersonText {
    # 'approver:asmith' -> 'asmith'
    param([object]$Actor)
    $a = [string]$Actor
    if ($a -in '', 'system') { return 'aDBA' }
    if ($a -eq 'magic-link') { return 'someone, by an emailed link' }
    return ConvertTo-Text ($a -replace '^approver:', '')
}

function Get-TargetText {
    param($Row)
    $t = $null
    if ($Row.Table.Columns.Contains('target_ref')) { $t = Get-Cell $Row 'target_ref' }
    if (-not $t) { $t = Get-ReportTargetText -TriggerRef (Get-Cell $Row 'trigger_ref') }
    return ConvertTo-Text $t
}

function Get-ChangeLinkHtml {
    param($Row)
    $title = ConvertTo-Text (Get-ReportActionTitle -ActionCode $Row['action_code'])
    $id = Get-Cell $Row 'change_id'
    if ($null -eq $id) { return $title }
    return '<a href="/changes/view?id=' + [long]$id + '">' + $title + '</a>'
}

function Get-FormHtml {
    param($App, [string]$Action, [string]$Body, [string]$Class = '')
    return '<form method="post" action="' + $Action + '" class="' + $Class + '"><input type="hidden" name="nonce" value="' + (ConvertTo-Text $App.Nonce) + '">' + $Body + '</form>'
}

function Get-HiddenHtml { param([string]$Name, [object]$Value) return '<input type="hidden" name="' + $Name + '" value="' + (ConvertTo-Text $Value) + '">' }

function Get-SelectHtml {
    param([string]$Name, [System.Collections.IDictionary]$Options, [object]$Selected, [string]$Id = $Name, [string]$Label)
    $o = foreach ($k in $Options.Keys) {
        '<option value="' + (ConvertTo-Text $k) + '"' + $(if ([string]$k -eq [string]$Selected) { ' selected' }) + '>' + (ConvertTo-Text $Options[$k]) + '</option>'
    }
    return '<select name="' + (ConvertTo-Text $Name) + '" id="' + (ConvertTo-Text $Id) + '"' + $(if ($Label) { ' aria-label="' + (ConvertTo-Text $Label) + '"' }) + '>' + ($o -join '') + '</select>'
}

function Get-MessageHtml {
    param($App)
    $h = ''
    if ($App.Error) { $h += '<p class="error" role="alert">' + (ConvertTo-Text $App.Error) + '</p>' }
    if ($App.Message) { $h += '<p class="okmsg" role="status">' + (ConvertTo-Text $App.Message) + '</p>' }
    return $h
}

function Get-aDBAAppNavHtml {
    <# The menu, with the page shown, how many requests wait, and who is signed in. #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][hashtable]$App, [string]$Active)
    $links = foreach ($p in @(@('Health', '/'), @('Changes', '/changes'), @('Activity', '/activity'), @('Settings', '/settings'))) {
        $badge = ''
        if ($p[0] -eq 'Changes' -and $App.Pending -gt 0) { $badge = '<span class="n" title="waiting for a decision">' + [int]$App.Pending + '</span>' }
        '<a href="' + $p[1] + '"' + $(if ($p[0] -eq $Active) { ' aria-current="page"' }) + '>' + $p[0] + $badge + '</a>'
    }
    return '<nav class="nav" aria-label="Main"><div class="nav-in">' + ($links -join '') + '<div class="who"><span>Signed in as <strong>' + (ConvertTo-Text $App.User) +
        '</strong></span><form method="post" action="/signout"><button type="submit" class="plain">Sign out</button></form></div></div></nav>'
}

function Get-AppPage {
    param([hashtable]$App, [string]$Active, [string]$Title, [string]$Body)
    return Get-PortalPageShell -Title $Title -NavHtml (Get-aDBAAppNavHtml -App $App -Active $Active) -BodyHtml ((Get-MessageHtml $App) + $Body)
}

# --- Health -------------------------------------------------------------------------------

function ConvertTo-aDBAAppHealthPage {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][hashtable]$App, [Parameter(Mandatory = $true)]$Health)
    $frame = @{
        NavHtml = Get-aDBAAppNavHtml -App $App -Active 'Health'; ExtraCss = Get-aDBAPortalCss; MessageHtml = Get-MessageHtml $App
        CanAccept = ($App.IsAdmin -and $App.CanChange)
    }
    return ConvertTo-HealthReportHtml -Data $Health.Report -History $Health.History -Changes $Health.Changes -Protection $Health.Protection -FailedJobs $Health.FailedJobs `
        -SqlInstance ([string]$Health.Report.Tables[0].Rows[0]['sql_instance']) -Brand @{ ProductName = 'aDBA'; QuickStartUrl = '' } -ApprovalsUrl '/changes' -App $frame
}

function ConvertTo-aDBAAppRiskPage {
    <# Accept one finding for a while. #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][hashtable]$App, [Parameter(Mandatory = $true)]$Check, [hashtable]$Form = @{})
    $title = Get-ReportCheckTitle -CheckName $Check['check_name'] -CanonRef $Check['canon_ref']
    $body = '<h1>Accept this risk: ' + (ConvertTo-Text $title) + '</h1><p class="lede">' + (ConvertTo-Text $Check['detects']) + '</p><div class="panel" style="margin-top:18px">' +
        '<p style="margin-top:0">Until the date you choose, this finding does not count in the health score, sends no alerts and gets no fixes. aDBA keeps checking, and lists it as accepted at the foot of the health page and under Settings. A warning that turns critical counts again.</p>' +
        $(if ($Check['canon_ref'] -in 'B1', 'B2', 'C1') { '<p><b>This check covers every database on the server.</b> Accepting it hides the others too, and stops their automatic fixes.</p>' }) +
        (Get-FormHtml -App $App -Action '/risk/accept' -Body ((Get-HiddenHtml 'check' $Check['check_id']) +
            '<label class="f" for="reason">Why is this acceptable?</label><textarea id="reason" name="reason" maxlength="1000" required>' + (ConvertTo-Text $Form['reason']) + '</textarea>' +
            '<label class="f" for="days">For how long?</label>' + (Get-SelectHtml -Name 'days' -Options ([ordered]@{ '7' = '1 week'; '30' = '30 days'; '90' = '90 days'; '180' = '6 months'; '365' = '1 year' }) -Selected $(if ($Form['days']) { $Form['days'] } else { '90' })) +
            '<div class="forms"><button type="submit" class="confirm">Accept the risk</button><a class="button" href="/">Cancel</a></div>')) + '</div>'
    return Get-AppPage -App $App -Active 'Health' -Title 'Accept a risk' -Body $body
}

# --- Changes ------------------------------------------------------------------------------

function Get-GuardListHtml {
    # Why aDBA asks about a fix it could otherwise run by itself: the safety rules that said no.
    param([object]$GuardJson)
    if ($null -eq $GuardJson -or $GuardJson -is [System.DBNull] -or -not [string]$GuardJson) { return '' }
    try { $guards = @([string]$GuardJson | ConvertFrom-Json) } catch { return '' }
    if ($guards.Count -eq 1 -and $guards[0] -is [array]) { $guards = @($guards[0]) }
    $items = foreach ($g in $guards) {
        if (-not $g -or -not $g.PSObject.Properties['guard'] -or [bool]$g.passed) { continue }
        $text = [string]$g.guard
        if ($script:GuardText.ContainsKey($text)) { $text = $script:GuardText[$text] }
        '<li>' + (ConvertTo-Text $text) + '</li>'
    }
    if (-not $items) { return '' }
    return '<p><b>Why aDBA is asking:</b></p><ul style="margin:4px 0">' + ($items -join '') + '</ul>'
}

# Decided one at a time: the first runs nothing, and the second ends someone's work.
$script:OneByOne = @('repair_corruption', 'kill_blocker')

function Get-PendingCardHtml {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'App', Justification = 'Used inside the script block.')]
    param($Row, [hashtable]$App, [switch]$Pick)
    $code = [string]$Row['action_code']
    $id = [long]$Row['approval_id']
    $sev = Get-Cell $Row 'incident_severity'
    $target = Get-TargetText $Row
    $by = Get-Cell $Row 'requested_by'
    $h = [System.Text.StringBuilder]::new()
    $add = { param($t) [void]$h.Append($t) }
    & $add ('<article class="finding"><div>' + (Get-ReportSeverityHtml -Severity ([string]$sev)) + '<span class="muted">Waiting ' + (Format-ReportAge -Minutes $Row['waiting_minutes']) + '</span>' +
        $(if ($Pick -and $code -notin $script:OneByOne) { '<label class="pick"><input type="checkbox" form="many" name="pick:' + $id + '" value="1">Select<span class="vh"> ' + (ConvertTo-Text (Get-ReportActionTitle -ActionCode $code)) + ' ' + $target + '</span></label>' }) + '</div>')
    & $add ('<h3>' + (Get-ChangeLinkHtml $Row) + $(if ($target) { ', ' + $target }) + '</h3><p>' + (ConvertTo-Text (Get-ReportActionText -ActionCode $code)) + '</p>')
    if ($by -and $by -ne 'system') { & $add ('<p><b>Asked for by ' + (Get-PersonText $by) + ':</b> ' + (ConvertTo-Text (Get-Cell $Row 'request_reason')) + '</p>') }
    & $add (Get-GuardListHtml (Get-Cell $Row 'guard_results'))
    & $add (Get-PortalFactsHtml -Json (Get-Cell $Row 'context_json'), (Get-Cell $Row 'params_json'))

    $form = { param($decision, $label, $class) Get-FormHtml -App $App -Action '/approvals/decide' -Class 'inline' -Body ((Get-HiddenHtml 'approval_id' $id) + (Get-HiddenHtml 'decision' $decision) + '<button type="submit" class="' + $class + '">' + $label + '</button>') }
    if ($code -eq 'repair_corruption') {
        # Nothing runs if it is approved, so do not offer it.
        & $add ('<div class="forms">' + (& $form 'deny' 'Close: a person is dealing with it' 'deny') + '</div></article>')
        return $h.ToString()
    }
    $timing = Get-PortalTimingHtml -MustWait $Row['must_wait'] -NextWindowUtc $Row['next_window_utc']
    & $add ('<p>If approved, i' + $timing.Substring(1) + '</p><p class="muted">' + (ConvertTo-Text (Get-Cell $Row 'risk_summary')) + ' ' + (ConvertTo-Text (Get-ReportActionUndo -ActionCode $code)) + ' ' + (Get-PortalPriorRunsHtml -Row $Row) + '</p>')
    & $add ('<div class="forms">' + (& $form 'approve' 'Approve' 'approve') + (& $form 'deny' 'Deny' 'deny') + '</div></article>')
    return $h.ToString()
}

function Get-StateText {
    param([string]$State, [object]$Note)
    if ($State -eq 'cancelled') { return Get-ReportCancelWord -Note $Note }
    if ($script:States.ContainsKey($State)) { return $script:States[$State] }
    return $State
}

function Get-WaitText {
    param($Row)
    if ("$($Row['must_wait'])" -notin 'True', '1') { return 'Runs within a few minutes' }
    $next = Get-Cell $Row 'next_window_utc'
    if ($null -eq $next) { return 'Has to wait: a blackout covers this time, or no maintenance window is due. <a href="/settings#windows">See the windows</a>' }
    return 'Waits for the maintenance window, which opens ' + (Get-PortalUtcText -Value $next)
}

function ConvertTo-aDBAAppChangesPage {
    <#
    .PARAMETER Pending
        Get-aDBAPortalPendingApprovals.
    .PARAMETER Changes
        Get-aDBAAppChanges.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][hashtable]$App, [Parameter(Mandatory = $true)]$Pending, [Parameter(Mandatory = $true)]$Changes)
    $h = [System.Text.StringBuilder]::new()
    $add = { param($t) [void]$h.Append($t) }
    & $add '<h1>Changes</h1><p class="lede">Every fix aDBA wants to make, is about to make or has made, and every change a person asked for.</p><p><a class="button go" href="/changes/new">Request a change</a></p>'

    & $add ('<h2>Waiting for a decision (' + $Pending.Rows.Count + ')</h2>')
    if ($Pending.Rows.Count -eq 0) { & $add '<div class="panel"><p class="empty">Nothing is waiting for a decision.</p></div>' }
    $several = @($Pending.Rows | Where-Object { [string]$_['action_code'] -notin $script:OneByOne }).Count -gt 1
    foreach ($r in $Pending.Rows) { & $add (Get-PendingCardHtml -Row $r -App $App -Pick:$several) }
    if ($several) {
        & $add ('<form method="post" action="/approvals/many" id="many" class="panel forms"><input type="hidden" name="nonce" value="' + (ConvertTo-Text $App.Nonce) + '"><span>With the selected requests:</span>' +
            '<button type="submit" name="decision" value="approve" class="approve">Approve selected</button><button type="submit" name="decision" value="deny" class="deny">Deny selected</button></form>')
    }

    $next = $Changes.Scheduled.Rows.Count + $Changes.Planned.Rows.Count
    & $add ('<h2>Coming up (' + $next + ')</h2><div class="panel">')
    if ($next -eq 0) { & $add '<p class="empty">Nothing is scheduled.</p>' }
    else {
        & $add '<ul style="margin:0;padding-left:20px">'
        foreach ($r in $Changes.Scheduled.Rows) {
            $target = Get-TargetText $r
            $approver = Get-Cell $r 'approver'
            $when = Get-WaitText $r
            if ([int]$r['is_running'] -eq 1) { $when = 'Running now' }
            & $add ('<li>' + (Get-ChangeLinkHtml $r) + $(if ($target) { ', ' + $target }) + ': ' + $when + '.' + $(if ($approver) { ' Approved by ' + (Get-PersonText $approver) + '.' }) + '</li>')
        }
        foreach ($r in $Changes.Planned.Rows) {
            $target = Get-TargetText $r
            & $add ('<li>' + (Get-ChangeLinkHtml $r) + $(if ($target) { ', ' + $target }) + ': planned. ' + (Get-WaitText $r) + '.</li>')
        }
        & $add '</ul>'
    }
    & $add '</div>'

    & $add '<h2>Finished</h2><div class="panel scroll">'
    if ($Changes.Closed.Rows.Count -eq 0) { & $add '<p class="empty">No change has finished yet.</p>' }
    else {
        & $add '<table><thead><tr><th>Change</th><th>On</th><th>Result</th><th>Decided by</th><th>Finished (UTC)</th></tr></thead><tbody>'
        foreach ($r in $Changes.Closed.Rows) {
            $state = [string]$r['state']; $note = Get-Cell $r 'closed_note'
            $word = Get-StateText -State $state -Note $note; $note = [string]$note -replace '^(Not needed|Withdrawn): ', ''
            $who = Get-Cell $r 'approver'
            if (-not $who) { $who = Get-Cell $r 'closed_by' }
            & $add ('<tr><td>' + (Get-ChangeLinkHtml $r) + '</td><td>' + (Get-TargetText $r) + '</td><td><b>' + (ConvertTo-Text $word) + '</b>' + $(if ($note) { '<br><span class="muted">' + (ConvertTo-Text $note) + '</span>' }) +
                '</td><td>' + (Get-PersonText $who) + '</td><td class="nw">' + (Format-ReportTime -Value $r['closed_utc']) + '</td></tr>')
        }
        & $add '</tbody></table>'
        if ($Changes.Closed.Rows.Count -ge 100) { & $add '<p class="muted">The latest 100. Older ones are in adba.change_request.</p>' }
    }
    & $add '</div>'
    return Get-AppPage -App $App -Active 'Changes' -Title 'Changes' -Body $h.ToString()
}

function Get-SnapshotHtml {
    # Before and after, as the fix recorded them. Usually JSON, sometimes plain text.
    param([string]$Label, [object]$Value)
    if ($null -eq $Value -or $Value -is [System.DBNull] -or -not [string]$Value) { return '' }
    $text = [string]$Value
    if ($text.Length -gt 4000) { $text = $text.Substring(0, 4000) + ' ...' }
    $parsed = $null
    if ($text -match '^\s*[\[{]') { try { $parsed = $text | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null } }
    if ($parsed -is [System.Management.Automation.PSCustomObject] -and $text -notmatch '^\s*\[') {
        $facts = Get-PortalFactsHtml -Json $text
        return $(if ($facts) { '<p class="muted">' + $Label + '</p>' + $facts })
    }
    $rows = @($parsed | ForEach-Object { $_ })
    if ($rows.Count -gt 0 -and @($rows | Where-Object { $_ -isnot [System.Management.Automation.PSCustomObject] }).Count -eq 0) { return '<p class="muted">' + $Label + '</p>' + (Get-PortalRowsHtml -Row $rows) }
    return '<p class="muted">' + $Label + '</p><pre>' + (ConvertTo-Text $text) + '</pre>'
}

function ConvertTo-aDBAAppChangePage {
    <# One change: what, why, risk, way back, when, and everything that happened to it. #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][hashtable]$App, [Parameter(Mandatory = $true)]$Change, [Parameter(Mandatory = $true)]$Timeline, $Pending)
    $c = $Change
    $h = [System.Text.StringBuilder]::new()
    $add = { param($t) [void]$h.Append($t) }
    $state = [string]$c['state']
    $word = Get-StateText -State $state -Note (Get-Cell $c 'closed_note')
    $target = Get-TargetText $c
    & $add ('<p class="back"><a href="/changes">&larr; All changes</a></p><h1>' + (ConvertTo-Text (Get-ReportActionTitle -ActionCode $c['action_code'])) + $(if ($target) { ', ' + $target }) + '</h1>')
    & $add ('<p class="lede"><b>' + (ConvertTo-Text $word) + '</b>, change number ' + [long]$c['change_id'] + '</p>')

    if ($Pending -and $Pending.Rows.Count -gt 0) { & $add ('<h2>Decide</h2>' + (Get-PendingCardHtml -Row $Pending.Rows[0] -App $App)) }

    & $add '<h2>The change</h2><div class="panel"><dl class="kv">'
    $fact = { param($k, $v) if ($v) { & $add ('<dt>' + $k + '</dt><dd>' + $v + '</dd>') } }
    & $fact 'What it does' (ConvertTo-Text (Get-ReportActionText -ActionCode $c['action_code']))
    $by = Get-Cell $c 'requested_by'
    $check = Get-Cell $c 'check_name'
    if ($by -and $by -ne 'system') { & $fact 'Why' ((ConvertTo-Text (Get-Cell $c 'request_reason')) + ' (asked for by ' + (Get-PersonText $by) + ')') }
    elseif ($check) { & $fact 'Why' ((ConvertTo-Text (Get-ReportCheckTitle -CheckName ($check -replace '\s*\{DATABASE\}', '') -CanonRef (([string]$c['trigger_ref'] -split ':')[1]))) + '. ' + (ConvertTo-Text (Get-Cell $c 'detects'))) }
    & $fact 'Risk' (ConvertTo-Text (Get-Cell $c 'risk_summary'))
    & $fact 'Undoing it' (ConvertTo-Text (Get-ReportActionUndo -ActionCode $c['action_code']))
    if ($state -eq 'scheduled') { & $fact 'When' (Get-WaitText $c) }
    & $fact 'Note' (ConvertTo-Text (Get-Cell $c 'closed_note'))
    & $add '</dl>'
    if (-not ($Pending -and $Pending.Rows.Count -gt 0)) {
        $facts = Get-PortalFactsHtml -Json (Get-Cell $c 'context'), (Get-Cell $c 'params')
        if ($facts) { & $add ('<h3 style="margin-top:18px">What aDBA saw, or was told</h3>' + $facts) }
    }
    if ([bool]$c['can_cancel']) {
        & $add (Get-FormHtml -App $App -Action '/changes/cancel' -Body ((Get-HiddenHtml 'id' $c['change_id']) +
            '<label class="f" for="reason">Stop it before it starts</label><input class="wide" id="reason" name="reason" maxlength="1000" placeholder="Reason (optional)"><div class="forms"><button type="submit" class="deny">Cancel this change</button></div>'))
    }
    & $add '</div><h2>What happened</h2><div class="panel scroll"><table class="story"><thead><tr><th>When (UTC)</th><th>What</th><th>Who</th></tr></thead><tbody>'

    $events = [System.Collections.Generic.List[object]]::new()
    $addEvent = { param($at, $what, $who, $more) $events.Add([pscustomobject]@{ At = [datetime]$at; What = $what; Who = $who; More = $more }) }
    & $addEvent $c['requested_utc'] 'Requested' $by ''
    $decided = Get-Cell $c 'decided_utc'
    if ($null -ne $decided) { & $addEvent $decided $(if ([string](Get-Cell $c 'approval_status') -eq 'rejected') { 'Denied' } else { 'Approved' }) (Get-Cell $c 'approver') '' }
    foreach ($t in $Timeline.Rows) {
        $ended = Get-Cell $t 'completed_utc'
        if ($null -eq $ended) { continue }     # asked or queued: already said above
        $detail = Get-Cell $t 'error_text'
        if ([string]$t['outcome'] -eq 'success' -and (Get-ReportCancelWord -Note (Get-Cell $c 'closed_note')) -eq 'Not needed') { $what = 'Not needed, so nothing was done' }
        elseif ([string]$t['outcome'] -eq 'success') {
            $took = ([datetime]$ended - [datetime]$t['started_utc']).TotalSeconds
            $what = 'Done in ' + $(if ($took -lt 60) { $took.ToString('0.#', $script:Invariant) + ' seconds' } else { Format-ReportAge -Minutes ($took / 60) })
        }
        elseif ([string]$t['outcome'] -eq 'failed') { $what = 'Failed' }
        else { $what = 'Stopped' }
        $more = $(if ($detail) { '<br>' + (ConvertTo-Text $detail) }) + (Get-SnapshotHtml 'Before' (Get-Cell $t 'before_snapshot')) + (Get-SnapshotHtml 'After' (Get-Cell $t 'after_snapshot'))
        & $addEvent $ended $what (Get-Cell $t 'actor') $more
    }
    foreach ($e in ($events | Sort-Object -Property At)) {
        & $add ('<tr><td class="nw">' + (Format-ReportTime -Value $e.At) + '</td><td>' + $e.What + $e.More + '</td><td>' + (Get-PersonText $e.Who) + '</td></tr>')
    }
    & $add '</tbody></table></div>'
    return Get-AppPage -App $App -Active 'Changes' -Title (Get-ReportActionTitle -ActionCode $c['action_code']) -Body $h.ToString()
}

function ConvertTo-aDBAAppRequestPage {
    <# Ask for a change: first which one, then its details. #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][hashtable]$App, [string]$ActionCode, $Database, [hashtable]$Form = @{})
    if (-not $ActionCode -or -not $script:Raise.Contains($ActionCode)) {
        $items = foreach ($code in $script:Raise.Keys) {
            '<article class="item" style="grid-template-columns:1fr auto"><div><h3>' + (ConvertTo-Text (Get-ReportActionTitle -ActionCode $code)) + '</h3><p>' + (ConvertTo-Text (Get-ReportActionText -ActionCode $code)) +
            '</p></div><div><a class="button" href="/changes/new?action=' + $code + '">Choose</a></div></article>'
        }
        return Get-AppPage -App $App -Active 'Changes' -Title 'Request a change' -Body ('<p class="back"><a href="/changes">&larr; All changes</a></p><h1>Request a change</h1><p class="lede">Your request waits for a decision, like the ones aDBA makes.</p><div class="panel list" style="margin-top:18px">' + ($items -join '') + '</div>')
    }
    $labels = @{ schema_name = 'Schema'; object_name = 'Table'; index_name = 'Index'; file_name = 'Logical file name'; new_size_mb = 'New size in MB' }
    $names = [ordered]@{ '' = 'Choose a database' }
    foreach ($r in $Database.Rows) { $names[[string]$r['name']] = [string]$r['name'] }
    $fields = '<label class="f" for="database_name">Database</label>' + (Get-SelectHtml -Name 'database_name' -Options $names -Selected $Form['database_name'])
    foreach ($f in $script:Raise[$ActionCode]) {
        if ($f -eq 'backup_type') {
            $fields += '<label class="f" for="backup_type">Backup type</label>' + (Get-SelectHtml -Name 'backup_type' -Options ([ordered]@{ full = 'Full'; log = 'Log' }) -Selected $Form['backup_type'])
            continue
        }
        $value = $Form[$f]; if ($null -eq $value -and $f -eq 'schema_name') { $value = 'dbo' }
        $type = 'text" maxlength="128'; if ($f -eq 'new_size_mb') { $type = 'number" min="1" max="2147483647' }
        $fields += '<label class="f" for="' + $f + '">' + $labels[$f] + '</label><input id="' + $f + '" name="' + $f + '" type="' + $type + '" value="' + (ConvertTo-Text $value) + '" required>'
    }
    $body = '<p class="back"><a href="/changes/new">&larr; Another change</a></p><h1>' + (ConvertTo-Text (Get-ReportActionTitle -ActionCode $ActionCode)) + '</h1><p class="lede">' + (ConvertTo-Text (Get-ReportActionText -ActionCode $ActionCode)) + '</p><div class="panel" style="margin-top:18px">' +
        (Get-FormHtml -App $App -Action '/changes/new' -Body ((Get-HiddenHtml 'action' $ActionCode) + $fields +
            $(if ($ActionCode -in $script:Windowed) { '<fieldset><legend class="f">When should it run?</legend><label><input type="radio" name="run_now" value="0"' + $(if ($Form['run_now'] -ne '1') { ' checked' }) + '>In the next maintenance window</label><label><input type="radio" name="run_now" value="1"' + $(if ($Form['run_now'] -eq '1') { ' checked' }) + '>As soon as it is approved, even while people are working</label></fieldset>' }) +
            '<label class="f" for="reason">Why is it needed?</label><textarea id="reason" name="reason" maxlength="1000" required>' + (ConvertTo-Text $Form['reason']) + '</textarea>' +
            '<div class="forms"><button type="submit" class="confirm">Send the request</button><a class="button" href="/changes">Cancel</a></div>')) + '</div>'
    return Get-AppPage -App $App -Active 'Changes' -Title 'Request a change' -Body $body
}

# --- Activity -----------------------------------------------------------------------------

$script:Results = @{
    success = 'Done'; failed = 'Failed'; queued = 'Queued'; asked = 'Asked for a decision'; cancelled = 'Cancelled'; not_needed = 'Not needed'; deferred = 'Planned for the next maintenance window'
    approved = 'Approved'; denied = 'Denied'
}
$script:Kinds = @{
    config = ''; check = 'Check: '; action_catalog = 'Fix: '; maintenance_window = 'Window: '; notification_route = 'Alerts: '; risk_acceptance = 'Accepted risk: '
    guard_definition = 'Safety rule: '; baseline_metric = 'Baseline: '; application = 'Application: '; change_connector = 'Connector: '
}
$script:Columns = @{
    config_value = ''; enabled = 'on'; tier = 'runs'; start_time = 'start'; end_time = 'end'; days_of_week = 'days'; window_type = 'type'; active_from_date = 'from'
    active_to_date = 'to'; config_json = 'rule'; expires_utc = 'until'; revoked_utc = 'ended'; reason = 'reason'
}

function Format-SettingValue {
    param([string]$Column, [object]$Value)
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return '' }
    $v = [string]$Value
    if ($Column -eq 'enabled') { return $(if ($v -in '1', 'True') { 'on' } else { 'off' }) }
    if ($Column -eq 'tier') { return $(if ($v -eq 'SAFE_AUTO') { 'automatic' } else { 'asks first' }) }
    if ($Column -eq 'days_of_week') { return Format-DayMask ([int]$v) }
    if ($script:Modes.Contains($v)) { return $script:Modes[$v][0] }
    return $v
}

function Format-DayMask {
    param([int]$Mask)
    if ($Mask -eq 127) { return 'every day' }
    if ($Mask -eq 62) { return 'Monday to Friday' }
    return (@(for ($i = 0; $i -lt 7; $i++) { if ($Mask -band (1 -shl $i)) { $script:Days[$i] } }) -join ', ')
}

function ConvertTo-aDBAAppActivityPage {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][hashtable]$App, [Parameter(Mandatory = $true)]$Activity, [int]$Days, [string]$Kind)
    $h = [System.Text.StringBuilder]::new()
    $add = { param($t) [void]$h.Append($t) }
    & $add '<h1>Activity</h1><p class="lede">What aDBA did, who decided, and who changed a setting. Newest first.</p>'
    & $add ('<form method="get" action="/activity" class="forms"><label for="kind">Show</label>' + (Get-SelectHtml -Name 'kind' -Options ([ordered]@{ all = 'everything'; fix = 'fixes and decisions'; setting = 'settings' }) -Selected $Kind) +
        '<label for="days">from</label>' + (Get-SelectHtml -Name 'days' -Options ([ordered]@{ '1' = 'the last day'; '7' = 'the last week'; '30' = 'the last month'; '365' = 'the last year' }) -Selected $Days) + '<button type="submit">Show</button></form>')
    & $add '<div class="panel scroll" style="margin-top:18px">'
    if ($Activity.Rows.Count -eq 0) { & $add '<p class="empty">Nothing happened in this time.</p>' }
    else {
        & $add '<table><thead><tr><th>When (UTC)</th><th>What</th><th>Result</th><th>Who</th></tr></thead><tbody>'
        foreach ($r in $Activity.Rows) {
            if ([string]$r['kind'] -eq 'setting') {
                $obj = [string]$r['subject']; $col = [string]$r['result']
                $prefix = $obj + ': '; if ($script:Kinds.ContainsKey($obj)) { $prefix = $script:Kinds[$obj] }
                $name = [string]$r['target'] -replace '^aDBA [A-Z]\d+ ', '' -replace '\s*\{DATABASE\}', '' -replace '^remediation_mode$', 'What aDBA may do by itself'
                if ($obj -eq 'action_catalog') { $name = Get-ReportActionTitle -ActionCode $name }
                if ($obj -eq 'guard_definition' -and $name -eq 'app_allowlist') { $name = 'programs aDBA may disconnect' }
                $what = (ConvertTo-Text ($prefix + $name)); $label = $col; if ($script:Columns.ContainsKey($col)) { $label = $script:Columns[$col] }
                $old = Format-SettingValue -Column $col -Value $r['old_value']; $new = Format-SettingValue -Column $col -Value $r['new_value']
                if ($col -eq 'enabled' -or $col -eq 'tier') { $label = '' }
                $result = $(if ($label) { (ConvertTo-Text $label) + ' ' }) + $(if ($old) { 'from ' + (ConvertTo-Text $old) + ' ' }) + 'to <b>' + $(if ($new) { ConvertTo-Text $new } else { 'nothing' }) + '</b>'
            }
            else {
                $target = ConvertTo-Text (Get-ReportTargetText -TriggerRef $r['target']); $code = [string]$r['result']; $detail = Get-Cell $r 'detail'
                $title = ConvertTo-Text (Get-ReportActionTitle -ActionCode $r['subject']); $id = Get-Cell $r 'change_id'
                if ($null -ne $id) { $title = '<a href="/changes/view?id=' + [long]$id + '">' + $title + '</a>' }
                $what = $title + $(if ($target) { ', ' + $target })
                $result = $code; if ($script:Results.ContainsKey($code)) { $result = $script:Results[$code] }
                $result = '<b>' + (ConvertTo-Text $result) + '</b>' + $(if ($detail) { '<br><span class="muted">' + (ConvertTo-Text $detail) + '</span>' })
            }
            & $add ('<tr><td class="nw">' + (Format-ReportTime -Value $r['at_utc']) + '</td><td>' + $what + '</td><td>' + $result + '</td><td class="nw">' + (Get-PersonText $r['actor']) + '</td></tr>')
        }
        & $add '</tbody></table>'
        if ($Activity.Rows.Count -ge 500) { & $add '<p class="muted">The latest 500. Choose a shorter time to see fewer.</p>' }
    }
    & $add '</div>'
    return Get-AppPage -App $App -Active 'Activity' -Title 'Activity' -Body $h.ToString()
}

# --- Settings -----------------------------------------------------------------------------

function Get-WindowFormHtml {
    param([hashtable]$App, $Row)
    $id = 'new'; $mask = 127; $type = 'maintenance'; $from = '01:00'; $to = '05:00'; $fromDate = ''; $toDate = ''; $on = $true
    if ($Row) {
        $id = [string]$Row['window_id']; $mask = [int]$Row['days_of_week']; $type = [string]$Row['window_type']; $on = [bool]$Row['enabled']
        $from = ([timespan]$Row['start_time']).ToString('hh\:mm', $script:Invariant); $to = ([timespan]$Row['end_time']).ToString('hh\:mm', $script:Invariant)
        if ($null -ne (Get-Cell $Row 'active_from_date')) { $fromDate = ([datetime]$Row['active_from_date']).ToString('yyyy-MM-dd', $script:Invariant) }
        if ($null -ne (Get-Cell $Row 'active_to_date')) { $toDate = ([datetime]$Row['active_to_date']).ToString('yyyy-MM-dd', $script:Invariant) }
    }
    $days = for ($i = 1; $i -le 7; $i++) {
        $d = $i % 7
        '<label style="margin-right:14px"><input type="checkbox" name="day' + $d + '" value="1"' + $(if ($mask -band (1 -shl $d)) { ' checked' }) + '>' + $script:Days[$d] + '</label>'
    }
    $body = Get-HiddenHtml 'window_id' $(if ($Row) { $id })
    if (-not $Row) { $body += '<label class="f" for="wname">Name</label><input id="wname" name="name" maxlength="128" required>' }
    $body += '<label class="f" for="wt' + $id + '">Kind</label>' + (Get-SelectHtml -Name 'window_type' -Id "wt$id" -Options $script:WindowTypes -Selected $type) +
        '<fieldset style="border:0;padding:0;margin:16px 0 0"><legend style="font-size:14px;font-weight:600;margin-bottom:4px">Days</legend>' + ($days -join '') + '</fieldset>' +
        '<div class="forms" style="gap:20px"><div><label class="f" for="ws' + $id + '">Starts</label><input id="ws' + $id + '" type="time" name="start_time" value="' + $from + '" required></div><div><label class="f" for="we' + $id + '">Ends</label><input id="we' + $id + '" type="time" name="end_time" value="' + $to + '" required></div>' +
        '<div><label class="f" for="wf' + $id + '">First day (optional)</label><input id="wf' + $id + '" type="date" name="active_from_date" value="' + $fromDate + '"></div><div><label class="f" for="wl' + $id + '">Last day (optional)</label><input id="wl' + $id + '" type="date" name="active_to_date" value="' + $toDate + '"></div></div>' +
        '<p><label><input type="checkbox" name="enabled" value="1"' + $(if ($on) { ' checked' }) + '>In use</label></p><div class="forms"><button type="submit" class="confirm">' + $(if ($Row) { 'Save this window' } else { 'Add the window' }) + '</button></div>'
    return Get-FormHtml -App $App -Action '/settings/window' -Body $body
}

function ConvertTo-aDBAAppSettingsPage {
    <#
    .SYNOPSIS
        Every setting on one page: forms for an administrator, plain values for anyone else.
    .DESCRIPTION
        Each group is one form. Beside every field goes the value it had ("was:<name>"), so the
        server changes only what the person changed, and not what someone else did meanwhile.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][hashtable]$App, [Parameter(Mandatory = $true)][hashtable]$Settings)
    $server = $Settings.Server.Rows[0]
    $edit = $App.IsAdmin -and $App.CanChange
    $h = [System.Text.StringBuilder]::new()
    $add = { param($t) [void]$h.Append($t) }
    # One group: a form when it can be edited, otherwise a plain block with its fields switched off.
    $group = {
        param($name, $button, $html)
        if (-not $edit) { return '<fieldset disabled style="border:0;padding:0;margin:0">' + $html + '</fieldset>' }
        return Get-FormHtml -App $App -Action '/settings/save' -Body ((Get-HiddenHtml 'group' $name) + $html + '<div class="forms"><button type="submit" class="confirm">' + $button + '</button></div>')
    }
    $check = {
        param($name, $on, $label)
        (Get-HiddenHtml "was:$name" ([int]$on)) + '<label><input type="checkbox" name="new:' + (ConvertTo-Text $name) + '" value="1"' + $(if ($on) { ' checked' }) + '>' + $label + '</label>'
    }

    & $add '<h1>Settings</h1><p class="lede">Every change here is recorded with your name under Activity.</p>'
    if (-not $App.IsAdmin) { & $add '<div class="notice warn"><div><strong>You can look, but not change</strong><p>Settings can be changed by people with the admin role. On the computer that runs this page: Set-aDBAApprover.ps1 -Name &lt;name&gt; -Role admin</p></div></div>' }
    elseif (-not $App.CanChange) { & $add ('<div class="notice warn"><div><strong>This page may not change settings yet</strong><p>Its SQL login, ' + (ConvertTo-Text $server['login_name']) + ', needs the adba_operator role in the aDBA database.</p></div></div>') }
    & $add '<p class="muted">On this page: <a href="#mode">What aDBA may do</a> &middot; <a href="#windows">Windows</a> &middot; <a href="#quiet">Quiet period</a> &middot; <a href="#checks">Checks</a> &middot; <a href="#alerts">Alerts</a> &middot; <a href="#values">Limits and times</a> &middot; <a href="#risks">Accepted risks</a> &middot; <a href="#server">Set on the server</a></p>'

    # What aDBA may do
    $mode = [string](Get-Cell $server 'mode')
    $radios = foreach ($m in $script:Modes.Keys) {
        '<p><label><input type="radio" name="new:mode" value="' + $m + '"' + $(if ($m -eq $mode) { ' checked' }) + '><b>' + $script:Modes[$m][0] + '.</b> ' + $script:Modes[$m][1] + '</label></p>'
    }
    & $add ('<h2 id="mode">What aDBA may do by itself</h2><div class="panel">' + (& $group 'mode' 'Save' ((Get-HiddenHtml 'was:mode' $mode) + ($radios -join ''))))
    & $add '<h3 style="margin-top:26px">Each fix</h3><p class="muted">Choosing one of the three above sets these too. Change one afterwards to make an exception.</p>'
    $rows = foreach ($a in $Settings.Actions.Rows) {
        $code = [string]$a['action_code']
        if ($code -eq 'repair_corruption') { continue }     # never run by aDBA: nothing to set
        $now = 'ask'; if (-not [bool]$a['enabled']) { $now = 'off' } elseif ([string]$a['tier'] -eq 'SAFE_AUTO') { $now = 'automatic' }
        $o = [ordered]@{}
        if ([bool]$a['auto_allowed']) { $o['automatic'] = 'Automatic' }
        $o['ask'] = 'Ask first'; $o['off'] = 'Off'
        $title = Get-ReportActionTitle -ActionCode $code
        '<tr><td><b>' + (ConvertTo-Text $title) + '</b><br><span class="muted">' + (ConvertTo-Text (Get-ReportActionText -ActionCode $code)) + $(if ([bool]$a['requires_window']) { ' Only in a maintenance window.' }) + $(if (-not [bool]$a['auto_allowed']) { ' Always needs a person.' }) + '</span></td><td>' +
            (Get-HiddenHtml "was:$code" $now) + (Get-SelectHtml -Name "new:$code" -Options $o -Selected $now -Label $title) + '</td></tr>'
    }
    & $add ((& $group 'fixes' 'Save the fixes' ('<div class="scroll"><table><tbody>' + ($rows -join '') + '</tbody></table></div>')))
    $programs = (@($Settings.Programs.Rows | ForEach-Object { [string]$_['value'] }) -join "`n")
    & $add ('<h3 style="margin-top:26px">Programs aDBA may disconnect</h3><p class="muted">aDBA ends a blocking session by itself only when its program name is on this list, it has little work to undo and others have waited long enough. Otherwise it asks. An empty list means it always asks.</p>' +
        (& $group 'programs' 'Save the list' ((Get-HiddenHtml 'was:programs' $programs) + '<label class="f" for="programs">One program name per line, exactly as SQL Server shows it</label><textarea id="programs" name="new:programs">' + (ConvertTo-Text $programs) + '</textarea>')) + '</div>')

    # Windows
    $state = 'No maintenance window is scheduled, so heavy fixes such as backups and integrity checks cannot run.'
    $next = Get-Cell $server 'next_window_utc'
    if ([bool]$server['is_open']) { $state = 'A maintenance window is open now.' } elseif ($null -ne $next) { $state = 'The next maintenance window opens ' + (Get-PortalUtcText -Value $next) + '.' }
    & $add ('<h2 id="windows">Maintenance windows</h2><div class="panel"><p style="margin-top:0">' + $state + '</p><p class="muted">Times are the server''s own. Its clock says ' + ([datetime]$server['server_time']).ToString('ddd HH:mm', $script:Invariant) + ' now. A window that ends before it starts runs into the next morning.</p>')
    foreach ($w in $Settings.Windows.Rows) {
        $kind = [string]$w['window_type']
        $line = '<b>' + (ConvertTo-Text $w['name']) + '</b>: ' + (ConvertTo-Text $kind) + ', ' + (Format-DayMask ([int]$w['days_of_week'])) + ', ' + ([timespan]$w['start_time']).ToString('hh\:mm', $script:Invariant) + ' to ' + ([timespan]$w['end_time']).ToString('hh\:mm', $script:Invariant) + $(if (-not [bool]$w['enabled']) { ' (not in use)' })
        if ($edit) { & $add ('<details><summary>' + $line + '</summary>' + (Get-WindowFormHtml -App $App -Row $w) + '</details>') } else { & $add "<p>$line</p>" }
    }
    if ($edit) { & $add ('<details><summary>Add a window</summary>' + (Get-WindowFormHtml -App $App) + '</details>') }
    & $add '</div>'

    # Quiet period
    $quiet = Get-Cell $server 'quiet_name'
    & $add ('<h2 id="quiet">Quiet period</h2><div class="panel"><p style="margin-top:0">' + $(if ($quiet) { 'Alerts are held back now: <b>' + (ConvertTo-Text $quiet) + '</b>. ' } else { 'Holds back every alert except emergencies while you do planned work. ' }) + 'aDBA keeps checking and fixing.</p>')
    if ($edit) {
        & $add (Get-FormHtml -App $App -Action '/settings/quiet' -Body ('<div class="forms"><label for="minutes">For</label>' + (Get-SelectHtml -Name 'minutes' -Options ([ordered]@{ '30' = '30 minutes'; '60' = '1 hour'; '120' = '2 hours'; '240' = '4 hours'; '480' = '8 hours'; '720' = '12 hours' }) -Selected '60') +
            '<input name="reason" maxlength="60" placeholder="What is it for?" aria-label="What is it for?" required><button type="submit" name="do" value="start">Start</button></div>'))
        if ($quiet -and -not (Get-Cell $server 'quiet_once')) { & $add '<p class="muted">This one comes back every week. Change it under <a href="#windows">Windows</a>.</p>' }
        elseif ($quiet) { & $add (Get-FormHtml -App $App -Action '/settings/quiet' -Body '<div class="forms"><button type="submit" name="do" value="stop">End it now</button></div>') }
    }
    & $add '</div>'

    # Checks
    $list = [System.Text.StringBuilder]::new(); $domain = ''
    foreach ($c in $Settings.Checks.Rows) {
        if ([string]$c['domain'] -ne $domain) {
            $domain = [string]$c['domain']; $name = $domain; if ($script:Domains.ContainsKey($domain)) { $name = $script:Domains[$domain] }
            [void]$list.Append('<h3 style="margin-top:20px">' + (ConvertTo-Text $name) + '</h3>')
        }
        $label = '<b>' + (ConvertTo-Text (Get-ReportCheckTitle -CheckName ([string]$c['check_name'] -replace '\s*\{DATABASE\}', '') -CanonRef $c['canon_ref'])) + '</b> <span class="muted">' + (ConvertTo-Text $c['detects']) + '</span>'
        if ('Emergency' -in [string]$c['severity'], [string]$c['escalation_tier']) { [void]$list.Append('<p><label><input type="checkbox" checked disabled>' + $label + ' <span class="muted">Always on.</span></label></p>') }
        else { [void]$list.Append('<p>' + (& $check ([string]$c['canon_ref']) ([bool]$c['check_enabled']) $label) + '</p>') }
    }
    $off = @($Settings.Checks.Rows | Where-Object { -not [bool]$_['check_enabled'] }).Count
    & $add ('<h2 id="checks">Checks</h2><div class="panel"><p style="margin-top:0">' + ($Settings.Checks.Rows.Count - $off) + ' on, ' + $off + ' off. A check that is off reports nothing and fixes nothing. To hide one finding for a while, accept its risk on the health page instead.</p><details><summary>Show the checks</summary>' +
        (& $group 'checks' 'Save the checks' $list.ToString()) + '</details></div>')

    # Alerts
    $tiers = @('Emergency', 'Critical', 'Warning', 'Info')
    $routes = @{}; foreach ($r in $Settings.Routes.Rows) { $routes[[string]$r['channel'] + '|' + [string]$r['escalation_tier']] = [bool]$r['enabled'] }
    $rows = foreach ($ch in ($Settings.Routes.Rows | ForEach-Object { [string]$_['channel'] } | Sort-Object -Unique)) {
        $name = $ch; if ($script:Channels.ContainsKey($ch)) { $name = $script:Channels[$ch] }
        '<tr><td><b>' + (ConvertTo-Text $name) + '</b></td>' + (@(foreach ($t in $tiers) { '<td>' + $(if ($routes.ContainsKey("$ch|$t")) { & $check "$ch|$t" $routes["$ch|$t"] ('<span class="muted">' + $(if ($routes["$ch|$t"]) { 'on' } else { 'off' }) + '</span>') }) + '</td>' }) -join '') + '</tr>'
    }
    & $add ('<h2 id="alerts">Alerts</h2><div class="panel"><p style="margin-top:0">Which alerts go where. A service only receives alerts once its address is set up on the server, in the notification secrets file.</p>' +
        (& $group 'alerts' 'Save the alerts' ('<div class="scroll"><table><thead><tr><th>Send to</th>' + (@($tiers | ForEach-Object { "<th>$_</th>" }) -join '') + '</tr></thead><tbody>' + ($rows -join '') + '</tbody></table></div>')) + '</div>')

    # Limits and times
    $list = [System.Text.StringBuilder]::new(); $section = ''
    foreach ($v in $Settings.Values.Rows) {
        if ([bool]$v['central_only'] -and [string](Get-Cell $server 'node_role') -ne 'central') { continue }
        if ([string]$v['section'] -ne $section) { $section = [string]$v['section']; [void]$list.Append('<h3 style="margin-top:22px">' + (ConvertTo-Text $section) + '</h3>') }
        $key = [string]$v['setting_key']; $value = [string](Get-Cell $v 'config_value')
        if ([string]$v['value_type'] -eq 'bool') { [void]$list.Append('<p>' + (& $check $key ($value -in 'true', '1') ('<b>' + (ConvertTo-Text $v['label']) + '</b>')) + '</p>') }
        else {
            [void]$list.Append('<label class="f" for="v-' + $key + '">' + (ConvertTo-Text $v['label']) + '</label>' + (Get-HiddenHtml "was:$key" $value) + '<input id="v-' + $key + '" type="number" name="new:' + $key + '" value="' + (ConvertTo-Text $value) +
                '" min="' + $v['min_value'] + '" max="' + $v['max_value'] + '" required> ' + (ConvertTo-Text $v['unit']))
        }
        if ([string]$v['help']) { [void]$list.Append('<p class="hint">' + (ConvertTo-Text $v['help']) + '</p>') }
    }
    & $add ('<h2 id="values">Limits and times</h2><div class="panel">' + (& $group 'values' 'Save the limits and times' $list.ToString()) + '</div>')

    # Accepted risks
    & $add '<h2 id="risks">Accepted risks</h2><div class="panel scroll">'
    if ($Settings.Risks.Rows.Count -eq 0) { & $add '<p class="empty">None. Use "Accept this risk" beside a finding on the health page.</p>' }
    else {
        & $add '<table><thead><tr><th>Finding</th><th>Reason</th><th>Accepted by</th><th>Until</th><th></th></tr></thead><tbody>'
        foreach ($r in $Settings.Risks.Rows) {
            & $add ('<tr><td><b>' + (ConvertTo-Text (Get-ReportCheckTitle -CheckName (Get-Cell $r 'check_name') -CanonRef $r['canon_ref'])) + '</b></td><td>' + (ConvertTo-Text $r['reason']) + '</td><td>' + (Get-PersonText $r['accepted_by']) + '</td><td class="nw">' + ([datetime]$r['expires_utc']).ToString('d MMM yyyy', $script:Invariant) + '</td><td>' +
                $(if ($edit) { Get-FormHtml -App $App -Action '/risk/revoke' -Body ((Get-HiddenHtml 'id' $r['acceptance_id']) + '<button type="submit">Stop accepting</button>') }) + '</td></tr>')
        }
        & $add '</tbody></table>'
    }
    & $add '</div>'

    # Read-only here
    $folder = Get-Cell $server 'backup_folder'; if (-not $folder) { $folder = 'SQL Server''s default backup folder' }
    & $add ('<h2 id="server">Set on the server</h2><div class="panel"><p style="margin-top:0">These decide where files and links go and which jobs may run, so they are changed on the server, with scripts/Set-aDBAConfig.ps1, and only shown here.</p><dl class="kv"><dt>Backups go to</dt><dd>' + (ConvertTo-Text $folder) +
        '</dd><dt>Emailed links open</dt><dd>' + (ConvertTo-Text (Get-Cell $server 'link_address')) +
        '</dd><dt>Agent jobs aDBA may start again after a failure</dt><dd>' + $(if (Get-Cell $server 'retry_jobs') { 'Its own, and: ' + (ConvertTo-Text (Get-Cell $server 'retry_jobs')) } else { 'Only its own' }) + '</dd></dl></div>')
    return Get-AppPage -App $App -Active 'Settings' -Title 'Settings' -Body $h.ToString()
}

function ConvertTo-aDBAAppMessagePage {
    <# A short page inside the app, such as "that change does not exist". #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][hashtable]$App, [string]$Active, [Parameter(Mandatory = $true)][string]$Title, [Parameter(Mandatory = $true)][string]$Message, [string]$Code)
    return Get-AppPage -App $App -Active $Active -Title $Title -Body ('<h1>' + (ConvertTo-Text $Title) + '</h1><p>' + (ConvertTo-Text $Message) + '</p>' + $(if ($Code) { '<pre>' + (ConvertTo-Text $Code) + '</pre>' }))
}

Export-ModuleMember -Function Get-aDBAAppNavHtml, ConvertTo-aDBAAppHealthPage, ConvertTo-aDBAAppRiskPage, ConvertTo-aDBAAppChangesPage, ConvertTo-aDBAAppChangePage,
    ConvertTo-aDBAAppRequestPage, ConvertTo-aDBAAppActivityPage, ConvertTo-aDBAAppSettingsPage, ConvertTo-aDBAAppMessagePage
