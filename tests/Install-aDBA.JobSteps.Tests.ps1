<#
Install-aDBA.JobSteps.Tests.ps1

LOCAL-ONLY Pester smoke test (CI has no Pester runner; see tests/Invoke-aDBAAudit.Tests.ps1
for the same convention; written against the Pester 3.4.0 that ships with Windows, which uses
the older positional 'Should Be' syntax rather than 'Should -Be'). Regression guard for the
bug where the 'aDBA - Collectors' job step called dbo.usp_sqlwatch_internal_process_actions
with ZERO arguments: that proc is the per-triggered-action executor (called by
usp_sqlwatch_internal_process_checks from inside a cursor, with a full parameter set) and has
no defaults for @check_id/@action_id/@check_status/@check_value, so a bare EXEC always raises
error 201 and kills the whole job step before any later statement in it runs.

Statically parses every Set-aDBAAgentJob -StepCommand block in Install-aDBA.ps1: for each
'EXEC schema.proc' call, finds the proc's vendored .sql source and asserts every declared
parameter WITHOUT a default is supplied by name in the call. No SQL connection required.

  Invoke-Pester -Path tests/Install-aDBA.JobSteps.Tests.ps1
#>

#Requires -Version 5.1

$repoRoot = Split-Path -Parent $PSScriptRoot
$installScript = Join-Path $repoRoot 'Install-aDBA.ps1'
$installContent = Get-Content -LiteralPath $installScript -Raw

$stepBlocks = [regex]::Matches($installContent, "-StepCommand\s+@'(.*?)'@", 'Singleline') |
    ForEach-Object { $_.Groups[1].Value }
$execCalls = [regex]::Matches(($stepBlocks -join "`n"), '(?im)^\s*EXEC\s+\[?(\w+)\]?\.\[?(\w+)\]?\s*(.*?);')

Describe 'Install-aDBA.ps1 job-step proc calls are satisfiable' {

    It 'finds at least one EXEC call to validate' {
        $execCalls.Count | Should BeGreaterThan 0
    }

    foreach ($call in $execCalls) {
        $schema, $proc, $argsText = $call.Groups[1].Value, $call.Groups[2].Value, $call.Groups[3].Value
        $srcCandidates = @(
            (Join-Path $repoRoot "sql\$schema\Procedures\$proc.sql"),
            (Join-Path $repoRoot "sql\Programmability\$schema.$proc.sql")
        )
        $src = $srcCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

        It "$schema.$proc : source file exists" {
            $src | Should Not BeNullOrEmpty
        }
        if (-not $src) { continue }

        $srcContent = Get-Content -LiteralPath $src -Raw
        $sigMatch = [regex]::Match($srcContent, '(?is)CREATE\s+(?:OR\s+ALTER\s+)?PROCEDURE\s+\[?\w+\]?\.\[?\w+\]?\s*\(?(.*?)\)?\s*AS\b')
        $paramBlock = if ($sigMatch.Success) { $sigMatch.Groups[1].Value } else { '' }
        $mandatoryParams = [regex]::Matches($paramBlock, '(?m)(@\w+)\s+[\w\(\),\s]+?(?=,\s*@|\z)') |
            Where-Object { $_.Value -notmatch '=' } |
            ForEach-Object { ([regex]::Match($_.Value, '@\w+')).Value }

        It "$schema.$proc : every mandatory parameter is supplied by the job step" {
            foreach ($p in $mandatoryParams) {
                # $schema.$proc has no default for $p, so it cannot be called bare from a job step.
                $argsText | Should Match ([regex]::Escape($p) + '\s*=')
            }
        }
    }
}
