<#
Invoke-aDBAAudit.Tests.ps1

LOCAL-ONLY Pester smoke test for scripts/Invoke-aDBAAudit.ps1. CI has no Pester
runner (the CI gates are Build DACPAC, secret-scan, PSScriptAnalyzer and tSQLt);
run this on a dev box before shipping changes to the audit script:

  Invoke-Pester -Path tests/Invoke-aDBAAudit.Tests.ps1

Nothing here opens a SQL connection: it parses the script, runs the offline
-ListChecks self-test, and asserts the embedded T-SQL stays strictly read-only.
#>

#Requires -Version 5.1

$script:AuditScriptPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\Invoke-aDBAAudit.ps1'

Describe 'Invoke-aDBAAudit.ps1 offline smoke tests' {

    It 'exists where the docs say it is' {
        Test-Path -LiteralPath $script:AuditScriptPath | Should -BeTrue
    }

    It 'parses without syntax errors' {
        $tokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($script:AuditScriptPath, [ref]$tokens, [ref]$parseErrors)
        @($parseErrors).Count | Should -Be 0
    }

    It 'lists at least 25 checks with -ListChecks and never connects' {
        # 'localhost' is never contacted: -ListChecks returns before any connection code.
        $checks = @(& $script:AuditScriptPath -SqlInstance 'localhost' -ListChecks 6>$null)
        $checks.Count | Should -BeGreaterOrEqual 25
        $LASTEXITCODE | Should -Be 0
    }

    It 'never creates generic collections via New-Object (PSObject-wrapped lists break @() array conversion)' {
        # Regression guard: a List created with New-Object comes back PSObject-wrapped,
        # and @($wrappedList) throws 'Argument types do not match' when the final
        # report object is assembled (hit in live verification, PS 5.1 and 7.5 alike).
        # Use [System.Collections.Generic.List[...]]::new() instead.
        $content = Get-Content -LiteralPath $script:AuditScriptPath -Raw
        $content | Should -Not -Match '(?i)New-Object\s+System\.Collections\.Generic'
    }

    It 'keeps the embedded T-SQL strictly read-only' {
        $content = Get-Content -LiteralPath $script:AuditScriptPath -Raw
        $forbidden = @(
            '(?i)\binsert\s+into\b'
            '(?i)\bdelete\s+from\b'
            '(?i)\bupdate\s+\S+\s+set\b'
            '(?i)\bmerge\s+into\b'
            '(?i)\bdbcc\b'
            '(?i)\btruncate\s+table\b'
            '(?i)\bcreate\s+(table|index|proc|view|database)\b'
            '(?i)\balter\s+(table|index|proc|view|database|server)\b'
            '(?i)\bdrop\s+(table|index|proc|view|database)\b'
        )
        foreach ($pattern in $forbidden) {
            $content | Should -Not -Match $pattern
        }
    }
}
