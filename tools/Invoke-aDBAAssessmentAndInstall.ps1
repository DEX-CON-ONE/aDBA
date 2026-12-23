<#
Invoke-aDBAAssessmentAndInstall.ps1
Older assessment helper: parse server list, assess with dbatools if available, write per-server spec JSON to aDBA-Assessment/specs, write reports/assessment-<timestamp>.md to aDBA-Assessment/reports, optionally call aDBA-Install.ps1 with ConfigPath override.
#>
param(
    [Parameter(Mandatory=$true)]
    [string]$Servers,
    [string]$OutDir = ".\aDBA-Assessment",
    [switch]$WhatIf
)

# Ensure out directories
New-Item -Path $OutDir -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $OutDir 'specs') -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $OutDir 'reports') -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $OutDir 'logs') -ItemType Directory -Force | Out-Null

# Load normalizer
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $scriptDir 'Normalize-aDBAConfig.ps1')

# Read repo config
$configPath = Resolve-Path -Path (Join-Path $scriptDir '..\aDBA-Configuration\aDBAConfig.json')
$baseConfig = Get-NormalizedConfig -Path $configPath

# Parse server list (comma/newline/space separated)
$serverArray = $Servers -split '[,;\s]+' | Where-Object { $_ -ne '' } | Select-Object -Unique

$timestamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
$reportPath = Join-Path $OutDir "reports\assessment-$timestamp.md"
$logPath = Join-Path $OutDir "logs\assessment-$timestamp.log"
Start-Transcript -Path $logPath -Force | Out-Null

$reportLines = @()
$reportLines += "# Assessment report - $timestamp"

foreach ($server in $serverArray) {
    $reportLines += "## Server: $server"
    $spec = @{}
    $spec.ServerName = $server
    $spec.Environment = $baseConfig.ServerEnvironment
    $spec.Modules = @{ MaintenanceSolution = @{ Install = $baseConfig.InstallMaintenanceSolution; Schedule = $baseConfig.MaintenanceSolutionJobSchedule; JobPrefix = $baseConfig.MaintenanceJobPrefix }; SQLWatch = @{ Install = $baseConfig.InstallSQLWatch }; HealthCheck = @{ Enable = $true }; IndexAudit = @{ Enable = $true } }

    # Attempt to assess using dbatools if present
    if (Get-Module -ListAvailable -Name dbatools) {
        Import-Module dbatools -ErrorAction SilentlyContinue
        try {
            Test-DbaConnection -SqlInstance $server -ErrorAction Stop | Out-Null
            $reportLines += "Reachable: True"
            # Minimal facts for MVP
            $build = Get-DbaBuildReference -SqlInstance $server -ErrorAction SilentlyContinue
            if ($build) { $spec.SqlVersion = $build.ProductVersion }
            $dbCount = (Get-DbaDatabase -SqlInstance $server -ErrorAction SilentlyContinue).Count
            $spec.DatabaseCount = $dbCount
        } catch {
            $reportLines += "Reachable: False - $_"
            $spec.AssessmentError = $_.Exception.Message
        }
    } else {
        $reportLines += "dbatools: not available locally; performing light connectivity test"
        try {
            $tcpOk = Test-NetConnection -ComputerName ($server -split '[\\,;]')[0] -Port 1433 -WarningAction SilentlyContinue
            $reportLines += "Basic TCP 1433 reachable: $($tcpOk.TcpTestSucceeded)"
            $spec.BasicTcp1433 = $tcpOk.TcpTestSucceeded
        } catch {
            $reportLines += "Connectivity check failed: $_"
            $spec.AssessmentError = $_.Exception.Message
        }
    }

    $specPath = Join-Path $OutDir "specs\$($server -replace '[\\\\/:]','_').json"
    $spec | ConvertTo-Json -Depth 5 | Out-File -FilePath $specPath -Encoding UTF8
    $reportLines += "Spec written: $specPath"

    # Call installer if not WhatIf
    if (-not $WhatIf) {
        $installer = Join-Path $scriptDir '..\aDBA-Install.ps1'
        if (Test-Path $installer) {
            & powershell -NoProfile -ExecutionPolicy Bypass -File $installer -ConfigPath $specPath -Server $server
            $reportLines += "Installer invoked for $server (config: $specPath)"
        } else {
            $reportLines += "Installer not found at $installer"
        }
    } else {
        $reportLines += "WhatIf: Skipping installer invocation for $server"
    }
}

$reportLines | Out-File -FilePath $reportPath -Encoding UTF8
Stop-Transcript | Out-Null
Write-Output "Assessment complete. Report: $reportPath`nLog: $logPath"
