<#
Scan-Secrets.ps1
Simple, local-only secret scanner that looks for high-risk patterns in the repository and reports findings.
Not a replacement for dedicated secret scanners; intended as a fast pre-push check.
#>
param(
    [string]$Path = '.'
)

Write-Host "Scanning $Path for common secret patterns..."

$patterns = @{
    'Potential Email' = '[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}'
    'IPv4 Address' = '\b(?:\d{1,3}\.){3}\d{1,3}\b'
    'AWS Access Key ID' = '\bAKIA[0-9A-Z]{16}\b'
    'Potential Password Literal' = '(?i)password\s*[:=]\s*\"?[^\",}]+\"?'
    'Azure Key' = '(?i)azure\-?key|client_secret|tenant_id|subscription_id'
}

$hits = @()
Get-ChildItem -Path $Path -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
    $file = $_.FullName
    $content = Get-Content $file -Raw -ErrorAction SilentlyContinue
    foreach ($k in $patterns.Keys) {
        $rx = $patterns[$k]
        if ($content -match $rx) {
            $hits += [pscustomobject]@{ File = $file; Pattern = $k; Match = ($Matches[0]) }
        }
    }
}

if ($hits.Count -eq 0) { Write-Host "No obvious hits found." -ForegroundColor Green; return }

Write-Host "Potential secret hits:" -ForegroundColor Yellow
$hits | Select-Object File,Pattern,Match | Format-Table -AutoSize
Write-Host "Review each hit and redact or rotate credentials as needed. Use scripts\secure\Redact-Specs.ps1 to redact generated specs before committing." -ForegroundColor Cyan
