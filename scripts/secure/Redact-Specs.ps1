param(
    [Parameter(Mandatory=$true)][string]$SpecPath,
    [string]$OutPath
)

if (-not (Test-Path $SpecPath)) { Throw "Spec not found: $SpecPath" }

$json = Get-Content $SpecPath -Raw

# Simple redaction patterns: emails, IPv4, obvious tokens
 $redacted = $json -replace '(?i)[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}', '<REDACTED_EMAIL>'
 $redacted = $redacted -replace '\b(?:\d{1,3}\.){3}\d{1,3}\b', '<REDACTED_IP>'
 $redacted = $redacted -replace '(?i)password\s*[:=]\s*\"?[^\",}]+' , 'password: <REDACTED>'

if (-not $OutPath) { $OutPath = "$SpecPath.redacted.json" }

Set-Content -Path $OutPath -Value $redacted -Encoding UTF8
Write-Host ('Redacted spec written to {0}' -f $OutPath)
