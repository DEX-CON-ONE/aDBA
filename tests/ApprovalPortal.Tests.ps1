<#
ApprovalPortal.Tests.ps1

LOCAL-ONLY Pester smoke tests for scripts/aDBAApprovalPortal.psm1. No DB
connection, no HTTP listener — pure module function tests plus a static AST parse-only
check of Start-aDBAApprovalEndpoint.ps1 (mirrors Install-aDBA.JobSteps.Tests.ps1's
convention: written against the Pester 3.4.0 that ships with Windows, so 'Should Be' /
'Should Not' rather than 'Should -Be').

  Invoke-Pester -Path tests\ApprovalPortal.Tests.ps1
#>

#Requires -Version 5.1

$repoRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $repoRoot 'scripts/aDBAApprovalPortal.psm1'
Import-Module $modulePath -Force

function New-FakeApprovalTable {
    <# Builds a DataTable shaped like the pending-approvals query result, for
       rendering-safety tests. Uses [System.Data.DataTable]::new() (generics ::new()
       gotcha) and returns with the load-bearing comma. #>
    $dt = [System.Data.DataTable]::new()
    foreach ($col in @(
        'approval_id', 'incident_id', 'action_code', 'requested_utc', 'expires_utc',
        'waiting_minutes', 'incident_summary', 'incident_severity', 'incident_opened',
        'display_name', 'tier', 'is_reversible', 'rollback_capture', 'requires_window',
        'service_impact', 'change_class', 'trigger_ref', 'params_json',
        'prior_runs', 'prior_last_outcome', 'prior_last_utc', 'must_wait'
    )) {
        [void]$dt.Columns.Add($col)
    }
    [void]$dt.Columns.Add('next_window_utc', [datetime])
    $row = $dt.NewRow()
    $row['approval_id'] = 42
    $row['incident_id'] = 7
    $row['action_code'] = 'run_checkdb'
    $row['requested_utc'] = '2026-07-06 08:00:00'
    $row['expires_utc'] = '2026-07-07 08:00:00'
    $row['waiting_minutes'] = 12
    $row['incident_summary'] = '<script>alert(1)</script>'
    $row['incident_severity'] = 'Critical'
    $row['incident_opened'] = '2026-07-06 07:58:00'
    $row['display_name'] = 'Run CHECKDB'
    $row['tier'] = 'APPROVAL'
    $row['is_reversible'] = $false
    $row['rollback_capture'] = [System.DBNull]::Value
    $row['requires_window'] = $true
    $row['service_impact'] = 'SERVICE_AFFECTING'
    $row['change_class'] = 'normal'
    $row['trigger_ref'] = '"><img src=x onerror=alert(1)>'
    $row['params_json'] = '{"database_name":"AccessImport"}'
    $row['prior_runs'] = 2
    $row['prior_last_outcome'] = 'success'
    $row['prior_last_utc'] = '2026-06-01 03:00:00'
    $row['must_wait'] = $true
    $row['next_window_utc'] = [datetime]'2026-07-07T01:00:00'
    $dt.Rows.Add($row)
    return , $dt
}

Describe 'ConvertFrom-aDBAPortalForm' {
    It 'parses a happy-path body' {
        $r = ConvertFrom-aDBAPortalForm -Body 'a=1&b=2'
        $r['a'] | Should Be '1'
        $r['b'] | Should Be '2'
    }
    It 'url-decodes both keys and values' {
        $r = ConvertFrom-aDBAPortalForm -Body 'a%3Db=x%261%262'
        $r['a=b'] | Should Be 'x&1&2'
    }
    It 'returns an empty hashtable for an empty body' {
        $r = ConvertFrom-aDBAPortalForm -Body ''
        $r.Count | Should Be 0
    }
    It 'treats a pair with no equals sign as a key with empty value' {
        $r = ConvertFrom-aDBAPortalForm -Body 'lonelykey'
        $r['lonelykey'] | Should Be ''
    }
    It 'last value wins for duplicate keys' {
        $r = ConvertFrom-aDBAPortalForm -Body 'a=1&a=2'
        $r['a'] | Should Be '2'
    }
}

Describe 'Nonce lifecycle' {
    It 'mint then validate succeeds once, then fails (single-use)' {
        $nonce = New-aDBAPortalNonce -Context 's1'
        (Test-aDBAPortalNonce -Nonce $nonce -Context 's1') | Should Be $true
        (Test-aDBAPortalNonce -Nonce $nonce -Context 's1') | Should Be $false
    }
    It 'works only for the session it was made for' {
        $nonce = New-aDBAPortalNonce -Context 's1'
        (Test-aDBAPortalNonce -Nonce $nonce -Context 's2') | Should Be $false
    }
    It 'an unknown nonce is invalid' {
        (Test-aDBAPortalNonce -Nonce 'not-a-real-nonce' -Context 's1') | Should Be $false
    }
    It 'an empty/missing nonce is invalid' {
        (Test-aDBAPortalNonce -Nonce '' -Context 's1') | Should Be $false
        (Test-aDBAPortalNonce -Nonce $null -Context 's1') | Should Be $false
    }
    It 'the store prunes and caps at 500 entries even after minting 600' {
        1..600 | ForEach-Object { [void](New-aDBAPortalNonce -Context 's1') }
        # Reach into the module scope to check the store size without a public getter.
        $count = & (Get-Module aDBAApprovalPortal) { $script:NonceStore.Count }
        $count | Should BeLessThan 501
    }
}

Describe 'Rendering safety (XSS encoding)' {
    $fakeTable = New-FakeApprovalTable

    It 'list page encodes a script-tag summary and does not contain the raw string' {
        $html = ConvertTo-aDBAPortalListPage -Rows $fakeTable -SqlInstance 'HOST\INST' -Database 'aDBA' -Nonce 'n1' -Approver 'asmith'
        $html | Should Not Match '<script>alert\(1\)</script>'
        $html | Should Match '&lt;script&gt;alert\(1\)&lt;/script&gt;'
    }
    It 'list page encodes a hostile trigger_ref and does not contain the raw payload' {
        $html = ConvertTo-aDBAPortalListPage -Rows $fakeTable -SqlInstance 'HOST\INST' -Database 'aDBA' -Nonce 'n1' -Approver 'asmith'
        $html | Should Not Match '"><img src=x onerror=alert\(1\)>'
        $html | Should Match '&quot;&gt;&lt;img'
    }
    It 'confirm page encodes dynamic values too' {
        $html = ConvertTo-aDBAPortalConfirmPage -Row $fakeTable.Rows[0] -Decision 'approve' -Nonce 'n2'
        $html | Should Not Match '"><img src=x onerror=alert\(1\)>'
    }
}

Describe 'List page content contract' {
    $fakeTable = New-FakeApprovalTable
    $html = ConvertTo-aDBAPortalListPage -Rows $fakeTable -SqlInstance 'HOST\INST' -Database 'aDBA' -Nonce 'shared-nonce' -Approver 'a<b'

    It 'names the signed-in approver, encoded, and offers sign-out' {
        $html | Should Match 'Signed in as <strong>a&lt;b</strong>'
        $html | Should Match 'action="/signout"'
    }
    It 'says when an approved fix would run' {
        $html | Should Match 'it waits for the next maintenance window, which opens at <strong>2026-07-07 01:00 UTC'
    }
    It 'contains no token-looking placeholder or query-string token' {
        $html | Should Not Match '\{\{APPROVE_URL\}\}'
        $html | Should Not Match '\{\{DENY_URL\}\}'
        $html | Should Not Match '[?&]t='
    }
    It 'forms post to /approvals/decide' {
        $html | Should Match 'method="post" action="/approvals/decide"'
    }
    It 'has no script tags and no external http(s) links other than the report/approvals links' {
        $html | Should Not Match '<script'
        # Every href="http... must NOT appear (no external assets); internal /approvals is fine.
        $html | Should Not Match 'href="http'
    }
}

Describe 'Empty state' {
    It 'renders a friendly empty state' {
        $emptyTable = New-FakeApprovalTable
        $emptyTable.Rows.Clear()
        $html = ConvertTo-aDBAPortalListPage -Rows $emptyTable -SqlInstance 'HOST\INST' -Database 'aDBA' -Nonce 'n3' -Approver 'asmith'
        $html | Should Match 'Nothing is waiting on a human decision'
    }
}

Describe 'Confirm page decision copy' {
    $fakeTable = New-FakeApprovalTable

    It 'approve says when it runs, and that emailed links stop working' {
        $html = ConvertTo-aDBAPortalConfirmPage -Row $fakeTable.Rows[0] -Decision 'approve' -Nonce 'n4'
        $html | Should Match 'It waits for the next maintenance window'
        $html | Should Match 'stops working'
    }
    It 'an emailed link gets a form with no address in it' {
        $html = ConvertTo-aDBAPortalConfirmPage -Row $fakeTable.Rows[0] -Decision 'ack'
        $html | Should Match '<form method="post"><button'
        $html | Should Not Match 'type="hidden"'
    }
    It 'deny states incident closure' {
        $html = ConvertTo-aDBAPortalConfirmPage -Row $fakeTable.Rows[0] -Decision 'deny' -Nonce 'n5'
        $html | Should Match 'rejected and incident #7 closed'
    }
}

Describe 'Result page mapping' {
    It 'renders a recognisable message for each known result' {
        (ConvertTo-aDBAPortalResultPage -Result 'approved') | Should Match 'Approved'
        (ConvertTo-aDBAPortalResultPage -Result 'rejected') | Should Match 'Denied'
        (ConvertTo-aDBAPortalResultPage -Result 'already_decided') | Should Match 'Already decided'
        (ConvertTo-aDBAPortalResultPage -Result 'expired') | Should Match 'has expired'
    }
}

Describe 'Start-aDBAApprovalEndpoint.ps1 static safety (AST parse-only, no execution)' {
    $endpointPath = Join-Path $repoRoot 'scripts/Start-aDBAApprovalEndpoint.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($endpointPath, [ref]$tokens, [ref]$errors)

    It 'parses with zero syntax errors' {
        $errors.Count | Should Be 0
    }

    It 'never passes a .Token property to anything that writes a page or the log' {
        $riskyCommands = @('Write-HtmlPage', 'Write-MessagePage', 'Write-Host', 'Write-Warning', 'Write-Verbose')
        $violations = $ast.FindAll({
            param($node)
            if ($node -isnot [System.Management.Automation.Language.CommandAst]) { return $false }
            $cmdName = $node.GetCommandName()
            if ($cmdName -notin $riskyCommands) { return $false }
            $text = $node.Extent.Text
            return ($text -match '\.Token\b' -and $text -notmatch '\.TokenHashSql\b')
        }, $true)
        $violations.Count | Should Be 0
    }

    It 'checks the session before any approvals route' {
        $endpointText = Get-Content -LiteralPath $endpointPath -Raw
        $endpointText.IndexOf('Get-aDBAApproverSession') | Should BeGreaterThan 0
        $endpointText.IndexOf("'GET /approvals' {") | Should BeGreaterThan $endpointText.IndexOf('Get-aDBAApproverSession')
    }
}

Describe 'Pending-approvals query' {
    # SQL Server rejects a bare column beside COUNT/MAX with no GROUP BY (Msg 8120), which made
    # every GET /approvals fail as soon as the page queried the database.
    It 'aggregates every column of the prior-run lookup' {
        $moduleText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../scripts/aDBAApprovalPortal.psm1') -Raw
        $moduleText | Should Match 'last_utc\s+=\s+MAX\(mx\.mx_utc\)'
    }
}
