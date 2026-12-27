<#
ReportHtml.Tests.ps1

Pester tests for scripts/aDBAReportHtml.psm1 (the server report and the all-servers page).
Pure rendering: no database, no network. Pester 3.4 syntax, like the other suites here.

  Invoke-Pester -Path tests\ReportHtml.Tests.ps1
#>

#Requires -Version 5.1

$repoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repoRoot 'scripts/aDBAReportHtml.psm1') -Force
$brand = @{ ProductName = 'aDBA'; QuickStartUrl = 'https://example.test/quickstart' }
$now = [datetime]'2026-01-14T12:00:00'

function New-TestTable {
    param([string]$Name, [string[]]$Column, [object[]]$Row = @())
    $t = [System.Data.DataTable]::new($Name)
    foreach ($c in $Column) { [void]$t.Columns.Add($c, [object]) }
    foreach ($r in $Row) {
        $n = $t.NewRow()
        foreach ($k in $r.Keys) { $n[$k] = $r[$k] }
        $t.Rows.Add($n)
    }
    return , $t
}

function New-TestReport {
    param([object[]]$Finding = @(), [object[]]$Remediation = @(), [object[]]$Approval = @(), [int]$Pending = 0, [object]$OldestMinutes = [System.DBNull]::Value)
    $ds = [System.Data.DataSet]::new()
    $ds.Tables.Add((New-TestTable 'score' @('generated_utc', 'health_score', 'health_grade', 'emergency_count', 'critical_count', 'warning_count', 'info_count', 'checks_evaluated') @(
        @{ generated_utc = $now; health_score = 88; health_grade = 'B'; emergency_count = 0; critical_count = @($Finding).Count; warning_count = 0; info_count = 0; checks_evaluated = 27 })))
    $ds.Tables.Add((New-TestTable 'findings' @('canon_ref', 'check_name', 'severity', 'check_status', 'check_value', 'detects', 'last_evaluated_utc') $Finding))
    $ds.Tables.Add((New-TestTable 'remed' @('action_code', 'tier', 'trigger_ref', 'outcome', 'actor', 'started_utc', 'completed_utc', 'duration_ms', 'error_text') $Remediation))
    $ds.Tables.Add((New-TestTable 'approvals' @('action_code', 'incident_summary', 'incident_severity', 'requested_utc', 'expires_utc', 'waiting_minutes') $Approval))
    $ds.Tables.Add((New-TestTable 'maturity' @('baseline_grains_total', 'baseline_grains_mature') @(@{ baseline_grains_total = 13; baseline_grains_mature = 0 })))
    $ds.Tables.Add((New-TestTable 'queue' @('outbound_pending_count', 'outbound_oldest_pending_age_min', 'outbound_failed_count', 'queue_pending_count', 'queue_stuck_count') @(
        @{ outbound_pending_count = $Pending; outbound_oldest_pending_age_min = $OldestMinutes; outbound_failed_count = 0; queue_pending_count = 0; queue_stuck_count = 0 })))
    return , $ds
}

function New-TestHistory {
    param([object[]]$Row)
    return , (New-TestTable 'history' @('check_id', 'canon_ref', 'domain', 'severity', 'check_name', 'day_utc', 'last_status', 'worst_status', 'last_ok_utc', 'first_seen_utc') $Row)
}

$finding = @{ canon_ref = 'B1'; check_name = 'aDBA B1 Full backup age (hours)'; severity = 'Critical'; check_status = 'CRITICAL'; check_value = 60; detects = '<script>alert(1)</script>'; last_evaluated_utc = $now }

Describe 'What aDBA did about a finding' {
    $columns = 'change_id', 'action_code', 'state', 'trigger_ref', 'closed_utc', 'closed_by', 'closed_note', 'canon_ref', 'retry_utc', 'must_wait'
    $done = @{ change_id = 1; action_code = 'run_backup'; state = 'implemented'; trigger_ref = 'chk:B1:Sales'; closed_utc = $now.AddMinutes(1); closed_by = 'system'; canon_ref = 'B1' }
    $frame = @{ NavHtml = ''; ExtraCss = ''; MessageHtml = ''; CanAccept = $false }

    It 'says that a fix came after the last check' {
        ConvertTo-HealthReportHtml -Data (New-TestReport -Finding $finding) -SqlInstance 'S1' -Brand $brand -Changes (New-TestTable 'c' $columns @($done)) | Should Match 'It is checking again'
    }
    It 'does not say so once the check has run again' {
        $old = $done.Clone(); $old['closed_utc'] = $now.AddMinutes(-1)
        $html = ConvertTo-HealthReportHtml -Data (New-TestReport -Finding $finding) -SqlInstance 'S1' -Brand $brand -Changes (New-TestTable 'c' $columns @($old)) -App $frame
        $html | Should Not Match 'It is checking again'
        $html | Should Match 'action=run_backup&amp;backup_type=full">Request a backup</a>'
    }
    It 'offers no request while a change is open' {
        $open = $done.Clone(); $open['state'] = 'scheduled'; $open['closed_utc'] = [System.DBNull]::Value
        ConvertTo-HealthReportHtml -Data (New-TestReport -Finding $finding) -SqlInstance 'S1' -Brand $brand -Changes (New-TestTable 'c' $columns @($open)) -App $frame | Should Not Match 'Request a backup'
    }
    It 'says when it tries again after a failure' {
        $failed = $done.Clone(); $failed['state'] = 'failed'; $failed['closed_note'] = 'The disk is full.'; $failed['closed_utc'] = $now.AddMinutes(-1); $failed['retry_utc'] = $now.AddMinutes(59)
        ConvertTo-HealthReportHtml -Data (New-TestReport -Finding $finding) -SqlInstance 'S1' -Brand $brand -Changes (New-TestTable 'c' $columns @($failed)) | Should Match 'The disk is full\. aDBA leaves this database alone until 14 Jan 2026 12:59 UTC'
    }
    It 'says that a planned fix runs soon while a window is open' {
        $planned = $done.Clone(); $planned['state'] = 'planned'; $planned['closed_utc'] = [System.DBNull]::Value; $planned['must_wait'] = $false
        ConvertTo-HealthReportHtml -Data (New-TestReport -Finding $finding) -SqlInstance 'S1' -Brand $brand -Changes (New-TestTable 'c' $columns @($planned)) | Should Match 'within a few minutes'
    }
    It 'names the jobs that failed' {
        $g1 = $finding.Clone(); $g1['canon_ref'] = 'G1'; $g1['check_value'] = 1
        $jobs = New-TestTable 'j' @('name', 'failed_at') @(@{ name = 'Nightly <load>'; failed_at = $now })
        ConvertTo-HealthReportHtml -Data (New-TestReport -Finding $g1) -SqlInstance 'S1' -Brand $brand -FailedJobs $jobs | Should Match 'Failed: Nightly &lt;load&gt; \(14 Jan 12:00 server time\)'
    }
}

Describe 'ConvertTo-HealthReportHtml' {
    It 'renders a finding with a plain title, its reading and a next step' {
        $html = ConvertTo-HealthReportHtml -Data (New-TestReport -Finding $finding) -SqlInstance 'S1' -Brand $brand
        $html | Should Match '<h3>Full backup age<span class="ref">B1'
        $html | Should Match 'Oldest full backup is 60 hours old'
        $html | Should Match 'Next step:'
    }
    It 'encodes values from SQL and ships no script or external asset' {
        $html = ConvertTo-HealthReportHtml -Data (New-TestReport -Finding $finding) -SqlInstance '<b>S1</b>' -Brand $brand
        $html | Should Not Match '<script'
        $html | Should Not Match '<b>S1</b>'
        $html | Should Not Match '(src=|<link|@import|url\()'
    }
    It 'ignores an approvals link that is not http(s)' {
        $a = @{ action_code = 'grow_file'; incident_summary = 'x'; incident_severity = 'Warning'; requested_utc = $now; expires_utc = $now.AddDays(1); waiting_minutes = 5 }
        $html = ConvertTo-HealthReportHtml -Data (New-TestReport -Approval $a) -SqlInstance 'S1' -Brand $brand -ApprovalsUrl 'javascript:alert(1)'
        $html | Should Match '1 fix is waiting for your approval'
        $html | Should Not Match 'javascript:'
    }
    It 'says when an approval request has expired' {
        $a = @{ action_code = 'grow_file'; incident_summary = 'x'; incident_severity = 'Warning'; requested_utc = $now.AddDays(-3); expires_utc = $now.AddDays(-2); waiting_minutes = 4320 }
        ConvertTo-HealthReportHtml -Data (New-TestReport -Approval $a) -SqlInstance 'S1' -Brand $brand | Should Match 'expired without an answer'
    }
    It 'lists monitoring gaps when the proc returns them and stays quiet when it does not' {
        ConvertTo-HealthReportHtml -Data (New-TestReport) -SqlInstance 'S1' -Brand $brand | Should Not Match 'Gaps in monitoring'
        $ds = New-TestReport
        $ds.Tables.Add((New-TestTable 'gaps' @('gap', 'detail') @(@{ gap = 'delivery'; detail = 'The sender <never> ran.' })))
        ConvertTo-HealthReportHtml -Data $ds -SqlInstance 'S1' -Brand $brand | Should Match '<li>The sender &lt;never&gt; ran\.</li>'
    }
    It 'warns about stalled alerts, but not about a short queue' {
        ConvertTo-HealthReportHtml -Data (New-TestReport -Pending 4 -OldestMinutes 5000) -SqlInstance 'S1' -Brand $brand | Should Match 'not being delivered'
        ConvertTo-HealthReportHtml -Data (New-TestReport -Pending 4 -OldestMinutes 2) -SqlInstance 'S1' -Brand $brand | Should Not Match 'not being delivered'
    }
    It 'groups repeated fixes and gives no duration to one that never recorded its end' {
        $r = @{ action_code = 'retry_job'; tier = 'SAFE_AUTO'; trigger_ref = 'chk:G1:J'; outcome = 'success'; actor = 'worker'; started_utc = $now; duration_ms = 999999 }
        $html = ConvertTo-HealthReportHtml -Data (New-TestReport -Remediation @($r, $r, $r)) -SqlInstance 'S1' -Brand $brand
        $html | Should Match '3 success'
        $html | Should Match 'not recorded'
        $html | Should Not Match '999,999'
    }
    It 'omits the check grid without history and shows it with history' {
        $h = New-TestHistory @(@{ check_id = -103; canon_ref = 'B1'; domain = 'B'; severity = 'Critical'; check_name = 'aDBA B1 Full backup age (hours)'; day_utc = $now.Date; last_status = 'CRITICAL'; worst_status = 'CRITICAL'; last_ok_utc = $now.AddDays(-4); first_seen_utc = $now.AddDays(-90) })
        ConvertTo-HealthReportHtml -Data (New-TestReport -Finding $finding) -SqlInstance 'S1' -Brand $brand | Should Not Match 'day by day'
        $html = ConvertTo-HealthReportHtml -Data (New-TestReport -Finding $finding) -History $h -SqlInstance 'S1' -Brand $brand
        $html | Should Match 'day by day'
        $html | Should Match '<b>4 days</b> since last OK'
    }
}

Describe 'Get-ReportScoreHistory' {
    It 'carries a check forward over days it did not run and ends on the reported score' {
        $row = { param($id, $d, $st) @{ check_id = $id; canon_ref = "X$id"; domain = 'B'; severity = 'Critical'; check_name = 'x'; day_utc = $now.Date.AddDays($d); last_status = $st; worst_status = $st } }
        $h = New-TestHistory @((& $row 1 -2 'CRITICAL'), (& $row 2 -2 'OK'), (& $row 2 -1 'OK'), (& $row 2 0 'OK'))
        $p = @(Get-ReportScoreHistory -History $h -CurrentScore 91)
        ($p | ForEach-Object { $_.Score }) -join ',' | Should Be '88,88,91'
    }
}

Describe 'ConvertTo-FleetReportHtml' {
    $up = [pscustomobject]@{ Name = 'GOOD'; Unreachable = $false; Score = 95; Grade = 'A'; Findings = @(); PendingApprovals = 0; History = @(); OutboundPending = 0; OutboundOldestMinutes = $null; LastSuccessUtc = $now; ReportUrl = 'good.html' }
    $down = [pscustomobject]@{ Name = 'GONE<1>'; Unreachable = $true; Score = 84; Grade = 'B'; Findings = @(); PendingApprovals = 0; History = @(); OutboundPending = 0; OutboundOldestMinutes = $null; LastSuccessUtc = $now.AddDays(-10); ReportUrl = $null }
    It 'puts an unreachable server first and never presents its old score as current' {
        $html = ConvertTo-FleetReportHtml -Server @($up, $down) -GeneratedUtc $now -Brand $brand
        $html | Should Match '1 of 2 servers reported'
        $html | Should Match '10 days ago'
        ($html.IndexOf('<h3>GONE&lt;1&gt;') -lt $html.IndexOf('<h3><a href="good.html">')) | Should Be $true
        $html | Should Match '<h3>GONE&lt;1&gt;'
        $html | Should Not Match 'GONE<1>'
    }
    It 'shows on a central page who is new, muted or no longer checking' {
        $row = { param($name, $status, $muted) [pscustomobject]@{ Name = $name; Unreachable = ($status -eq 'stopped'); Status = $status; Environment = 'Production'; MutedUntilUtc = $muted; KeyId = 'k<1>'; Score = $null; Grade = $null
                Findings = @(); PendingApprovals = 0; History = @(); OutboundPending = 0; OutboundOldestMinutes = $null; LastSuccessUtc = $now; ReportUrl = $null } }
        $html = ConvertTo-FleetReportHtml -Server @((& $row 'NEW' 'pending_approval' $null), (& $row 'IDLE' 'checks_stopped' $null), (& $row 'DOWN' 'stopped' $now.AddHours(2))) -GeneratedUtc $now -Brand $brand -Central -CentralNotice 'Receiver <gone>.'
        $html | Should Match 'Receiver &lt;gone&gt;\.'
        $html | Should Match '(?i)approv'
        $html | Should Match 'k&lt;1&gt;'
        $html | Should Match '(?i)checks (have )?stopped'
        $html | Should Match '(?i)muted'
    }
    It 'renders with no servers configured' {
        ConvertTo-FleetReportHtml -Server @() -GeneratedUtc $now -Brand $brand | Should Match 'No servers are configured yet'
    }
}
