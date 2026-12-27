<#
AppPages.Tests.ps1

Pester tests for scripts/aDBAAppPages.psm1 and the parts of scripts/aDBAAppData.psm1 that need no
database. Pester 3 syntax, like the other suites here. The pages against a real database:
tests/browser.

  Invoke-Pester -Path tests/AppPages.Tests.ps1
#>

#Requires -Version 5.1

$repoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repoRoot 'scripts/aDBAReportHtml.psm1') -Force
Import-Module (Join-Path $repoRoot 'scripts/aDBAAppPages.psm1') -Force
Import-Module (Join-Path $repoRoot 'scripts/aDBAAppData.psm1') -Force
$now = [datetime]'2026-01-14T12:00:00'
$app = @{ User = 'asmith'; IsAdmin = $true; CanChange = $true; Nonce = 'n1'; Pending = 0; Message = $null; Error = $null }

function New-TestTable {
    param([string[]]$Column, [object[]]$Row = @())
    $t = [System.Data.DataTable]::new()
    foreach ($c in $Column) { [void]$t.Columns.Add($c, [object]) }
    foreach ($r in $Row) {
        $n = $t.NewRow()
        foreach ($k in $r.Keys) { $n[$k] = $r[$k] }
        $t.Rows.Add($n)
    }
    return , $t
}

function New-TestChange {
    param([string]$State = 'scheduled', [object]$Decided = [System.DBNull]::Value, [int]$CanCancel = 0)
    $columns = 'change_id', 'action_code', 'state', 'trigger_ref', 'target_ref', 'check_name', 'detects', 'risk_summary', 'requested_by', 'request_reason', 'requested_utc',
        'decided_utc', 'approval_status', 'approver', 'closed_note', 'context', 'params', 'can_cancel', 'must_wait', 'next_window_utc'
    return (New-TestTable $columns @(@{ change_id = 7; action_code = 'grow_file'; state = $State; trigger_ref = 'manual:grow_file:Sales'; requested_by = 'approver:asmith'
                request_reason = '<script>1</script>'; requested_utc = $now; decided_utc = $Decided; approver = 'approver:bjones'; can_cancel = $CanCancel; must_wait = 0 })).Rows[0]
}

Describe 'A change' {
    $timeline = New-TestTable @('started_utc', 'completed_utc', 'outcome', 'error_text', 'actor', 'before_snapshot', 'after_snapshot') @(
        @{ started_utc = $now.AddMinutes(20); completed_utc = $now.AddMinutes(20).AddSeconds(3); outcome = 'success'; actor = 'worker'; before_snapshot = '{"size_mb":10}' })

    It 'renders when the request is all that happened so far' {
        $html = ConvertTo-aDBAAppChangePage -App $app -Change (New-TestChange) -Timeline $timeline.Clone()
        $html | Should Match 'Requested'
        $html | Should Match 'asmith'
    }
    It 'tells its story in order and encodes what people typed' {
        $html = ConvertTo-aDBAAppChangePage -App $app -Change (New-TestChange -Decided $now.AddMinutes(5)) -Timeline $timeline
        ($html.IndexOf('<td>Requested') -lt $html.IndexOf('<td>Approved') -and $html.IndexOf('<td>Approved') -lt $html.IndexOf('<td>Done in 3 seconds')) | Should Be $true
        $html | Should Match '&lt;script&gt;'
        $html | Should Not Match '<script'
    }
    It 'offers to cancel only what can still be cancelled' {
        ConvertTo-aDBAAppChangePage -App $app -Change (New-TestChange -CanCancel 1) -Timeline $timeline.Clone() | Should Match 'action="/changes/cancel"'
        ConvertTo-aDBAAppChangePage -App $app -Change (New-TestChange) -Timeline $timeline.Clone() | Should Not Match 'action="/changes/cancel"'
    }
}

Describe 'Activity' {
    It 'says in words who changed what' {
        $rows = New-TestTable @('at_utc', 'kind', 'subject', 'target', 'result', 'old_value', 'new_value', 'detail', 'actor', 'change_id') @(
            @{ at_utc = $now; kind = 'setting'; subject = 'config'; target = 'remediation_mode'; result = 'config_value'; old_value = 'approval'; new_value = 'detect_only'; actor = 'approver:asmith' }
            @{ at_utc = $now; kind = 'setting'; subject = 'maintenance_window'; target = '<b>W</b>'; result = 'days_of_week'; old_value = '127'; new_value = '62'; actor = 'approver:asmith' })
        $html = ConvertTo-aDBAAppActivityPage -App $app -Activity $rows -Days 7 -Kind 'all'
        $html | Should Match 'from Ask first to <b>Only watch</b>'
        $html | Should Match 'to <b>Monday to Friday</b>'
        $html | Should Match 'Window: &lt;b&gt;W&lt;/b&gt;'
    }
}

Describe 'What each fix says about undoing it' {
    It 'never calls ending a session undoable' {
        Get-ReportActionUndo -ActionCode 'kill_blocker' | Should Match '^It cannot be undone'
    }
    It 'is told for every fix the app can ask for' {
        foreach ($code in 'run_backup', 'run_checkdb', 'update_statistics', 'index_rebuild', 'grow_file') { Get-ReportActionUndo -ActionCode $code | Should Not BeNullOrEmpty }
    }
}

Describe 'Invoke-aDBAAppProcedure' {
    It 'refuses a procedure that is not on its list, before it connects' {
        { Invoke-aDBAAppProcedure -ConnectionString 'Server=nowhere.invalid' -Procedure 'usp_remediation_worker' -Values @{} -Actor 'x' } | Should Throw
    }
}

Describe 'PowerShell 5.1' {
    It 'finds a byte order mark in every script with characters outside ASCII' {
        $bad = foreach ($f in Get-ChildItem -Path (Join-Path $repoRoot 'scripts') -Include '*.ps1', '*.psm1' -Recurse) {
            $b = [IO.File]::ReadAllBytes($f.FullName)
            if ($b.Length -gt 2 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB) { continue }
            if (@($b | Where-Object { $_ -gt 127 }).Count) { $f.Name }
        }
        ($bad -join ', ') | Should Be ''
    }
}
