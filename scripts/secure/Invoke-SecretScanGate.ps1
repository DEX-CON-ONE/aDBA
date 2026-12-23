<#
Invoke-SecretScanGate.ps1

CI gate wrapper around the high-signal subset of the local secret scanner.

Why a separate gate (not just Scan-Secrets.ps1)?
  * Scan-Secrets.ps1 is a developer convenience: it PRINTS findings but always
    exits 0, and its broad Email/IPv4 patterns fire on legitimate content
    (doc author emails, dotted version numbers like 4.11.0.576, the scanner's
    own pattern definitions). That noise is fine for a human eyeballing output
    but useless as a hard CI gate.
  * This script keeps only the genuinely high-signal patterns (provider keys,
    private keys, assigned password/secret literals) and FAILS (exit 1) on any
    real finding, so a leaked credential blocks the pipeline.

Scope: only git-tracked files (build artifacts under sql/**/bin|obj and other
ignored paths are never scanned). A small, explicit allowlist covers files that
legitimately contain a matching token (e.g. the scanner sources that define the
patterns themselves).

Usage:
  pwsh -File scripts/secure/Invoke-SecretScanGate.ps1
  (run from the repository root)
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
)

$ErrorActionPreference = 'Stop'
Set-Location $RepoRoot

Write-Host "Secret-scan gate: scanning git-tracked files under $RepoRoot"

# High-signal patterns only. Each must indicate a *real* leaked credential,
# not an incidental match. Broad Email/IPv4 checks from Scan-Secrets.ps1 are
# intentionally excluded here (too noisy to gate on).
$patterns = [ordered]@{
    'AWS Access Key ID'      = '\bAKIA[0-9A-Z]{16}\b'
    'AWS Secret Access Key'  = '(?i)aws_secret_access_key\s*[:=]\s*["'']?[A-Za-z0-9/+=]{40}["'']?'
    'Private Key Block'      = '-----BEGIN (?:RSA |EC |OPENSSH |DSA |PGP )?PRIVATE KEY-----'
    'Assigned Password'      = '(?i)\b(?:password|passwd|pwd)\s*[:=]\s*["''][^"''\s${}]{6,}["'']'
    'Assigned Secret/Token'  = '(?i)\b(?:client_secret|api[_-]?key|secret[_-]?key|access[_-]?token|bearer)\s*[:=]\s*["''][^"''\s${}]{8,}["'']'
    'Slack Token'            = '\bxox[baprs]-[0-9A-Za-z-]{10,}\b'
    'GitHub PAT'             = '\bghp_[0-9A-Za-z]{36}\b'
}

# Files that legitimately contain a matching token (the scanners/redactors that
# DEFINE these patterns, and docs that discuss them). Paths are repo-relative,
# forward-slashed, compared case-insensitively.
$allowlist = @(
    'scripts/secure/Scan-Secrets.ps1'
    'scripts/secure/Invoke-SecretScanGate.ps1'
    'scripts/secure/Redact-Specs.ps1'
    # Vendored SQLWATCH proc: builds a Register-ScheduledTask command string whose
    # default is the literal placeholder $Password = "UserPassword" (not a real
    # credential). Third-party source — no secret to redact, so allowlist the file.
    'sql/dbo/Procedures/usp_sqlwatch_internal_create_agent_job.sql'
)

# Enumerate git-tracked files (honours .gitignore: build artifacts excluded).
$tracked = & git ls-files
if ($LASTEXITCODE -ne 0) { throw "git ls-files failed (is this a git repo?)" }

$hits = New-Object System.Collections.Generic.List[object]

foreach ($rel in $tracked) {
    if ([string]::IsNullOrWhiteSpace($rel)) { continue }
    $relNorm = $rel -replace '\\', '/'
    if ($allowlist -contains $relNorm) { continue }

    $full = Join-Path $RepoRoot $rel
    if (-not (Test-Path -LiteralPath $full)) { continue }

    # Skip obviously binary extensions.
    if ($relNorm -match '\.(dacpac|dll|exe|png|jpg|jpeg|gif|ico|zip|pdf|snk)$') { continue }

    $content = Get-Content -LiteralPath $full -Raw -ErrorAction SilentlyContinue
    if ([string]::IsNullOrEmpty($content)) { continue }

    foreach ($name in $patterns.Keys) {
        $rx = $patterns[$name]
        $m = [regex]::Matches($content, $rx)
        foreach ($match in $m) {
            $hits.Add([pscustomobject]@{
                File    = $relNorm
                Pattern = $name
                Match   = $match.Value
            })
        }
    }
}

if ($hits.Count -eq 0) {
    Write-Host "Secret-scan gate: PASS (no high-signal secrets found)." -ForegroundColor Green
    exit 0
}

Write-Host "Secret-scan gate: FAIL — potential secrets detected:" -ForegroundColor Red
$hits | Format-Table File, Pattern, Match -AutoSize | Out-String | Write-Host
Write-Host "If a finding is a false positive, redact it or add the file to the allowlist in this script with justification." -ForegroundColor Yellow
exit 1
