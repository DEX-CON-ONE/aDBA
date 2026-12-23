<#
Invoke-PSScriptAnalyzerGate.ps1

CI gate: run PSScriptAnalyzer over every tracked *.ps1 / *.psm1 / *.psd1 and
FAIL (exit 1) on any Error- or Warning-severity finding. Information-severity
diagnostics are reported but do not fail the build.

A few older scripts are excluded through the baseline below, so the gate
scores everything else in full.

Usage:
  pwsh -File scripts/secure/Invoke-PSScriptAnalyzerGate.ps1
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
    [ValidateSet('Error', 'Warning', 'Information')]
    [string]$FailOn = 'Warning',
    [string]$SettingsPath = (Join-Path $PSScriptRoot 'PSScriptAnalyzerSettings.psd1')
)

$ErrorActionPreference = 'Stop'
Set-Location $RepoRoot

if (-not (Get-Module -ListAvailable -Name PSScriptAnalyzer)) {
    Write-Host "Installing PSScriptAnalyzer..."
    Install-Module -Name PSScriptAnalyzer -Scope CurrentUser -Force -Repository PSGallery
}
Import-Module PSScriptAnalyzer

# Pre-existing PowerShell that predates this gate and carries inherited findings.
# These are NOT clean yet; new/maintained code (scripts/secure, tests/sql, future
# additions) is held to the gate. Remove entries here as each file is fixed.
$legacyBaseline = @(
    'aDBA-Install.ps1'                        # legacy interactive installer (migration input)
    'tools/Invoke-aDBAAssessmentAndInstall.ps1' # legacy assessment/install helper
    'tools/Normalize-aDBAConfig.ps1'          # legacy config normalizer
    'tests/Verify-Install.Tests.ps1'          # pre-existing Pester test
)

function Test-IsBaselined {
    param([string]$RelPath)
    $norm = $RelPath -replace '\\','/'
    foreach ($entry in $legacyBaseline) {
        if ($entry.EndsWith('/')) { if ($norm.StartsWith($entry)) { return $true } }
        elseif ($norm -eq $entry) { return $true }
    }
    return $false
}

# Tracked PowerShell files, excluding the vendored/legacy baseline.
$tracked = & git ls-files '*.ps1' '*.psm1' '*.psd1'
if ($LASTEXITCODE -ne 0) { throw "git ls-files failed (is this a git repo?)" }

$files = $tracked |
    Where-Object { $_ -and -not (Test-IsBaselined $_) } |
    ForEach-Object { Join-Path $RepoRoot $_ } |
    Where-Object { Test-Path -LiteralPath $_ }

if (-not $files) {
    Write-Host "PSScriptAnalyzer gate: no PowerShell files in scope. PASS." -ForegroundColor Green
    exit 0
}

Write-Host "PSScriptAnalyzer gate: analyzing $($files.Count) file(s); failing on >= $FailOn."

$analyzerArgs = @{ Severity = @('Error','Warning','Information'); ErrorAction = 'SilentlyContinue' }
if (Test-Path -LiteralPath $SettingsPath) {
    Write-Host "Using settings: $SettingsPath"
    $analyzerArgs['Settings'] = $SettingsPath
}

$results = $files | ForEach-Object {
    Invoke-ScriptAnalyzer -Path $_ @analyzerArgs
}

if ($results) {
    $results |
        Select-Object Severity, RuleName,
            @{ n = 'File'; e = { (Resolve-Path -LiteralPath $_.ScriptPath -Relative) } },
            Line, Message |
        Sort-Object Severity, File, Line |
        Format-Table -AutoSize -Wrap | Out-String | Write-Host
}

$order = @{ 'Error' = 3; 'Warning' = 2; 'Information' = 1 }
$threshold = $order[$FailOn]
$blocking = @($results | Where-Object { $order[[string]$_.Severity] -ge $threshold })

if ($blocking.Count -gt 0) {
    Write-Host "PSScriptAnalyzer gate: FAIL — $($blocking.Count) finding(s) at or above '$FailOn'." -ForegroundColor Red
    exit 1
}

Write-Host "PSScriptAnalyzer gate: PASS." -ForegroundColor Green
exit 0
