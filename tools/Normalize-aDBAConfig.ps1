<#
Normalize-aDBAConfig.ps1
Simple helper to load `aDBA-Configuration\aDBAConfig.json`, coerce types, align keys, and return a PowerShell object.
#>
param(
    [string]$ConfigPath = "..\aDBA-Configuration\aDBAConfig.json"
)

function Get-NormalizedConfig {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Path
    )
    if (-not (Test-Path $Path)) { throw "Config not found: $Path" }
    $raw = Get-Content $Path -Raw | ConvertFrom-Json

    # Normalize keys and types
    $cfg = @{}
    $cfg.BossMode = $raw.BossMode
    $cfg.TargetServer = @()
    if ($raw.TargetServer -is [array]) { $cfg.TargetServer = $raw.TargetServer }
    elseif ($raw.TargetServer) { $cfg.TargetServer = @($raw.TargetServer) }

    $cfg.DBMailAccountName = $raw.DBMailAccountName
    $cfg.DBMailProfileName = $raw.DBMailProfileName
    $cfg.AgentOperatorName = $raw.AgentOperatorName
    $cfg.MailServer = $raw.MailServer
    $cfg.AgentOperatorEmail = $raw.AgentOperatorEmail
    $cfg.ServerEmailAddress = $raw.ServerEmailAddress
    $cfg.ServerEnvironment = $raw.ServerEnvironment

    # Coerce numeric alerts to ints
    $cfg.MessageAlerts = @()
    if ($raw.MessageAlerts) {
        foreach ($m in $raw.MessageAlerts) { $cfg.MessageAlerts += [int]$m }
    }
    $cfg.SeverityAlerts = @()
    if ($raw.SeverityAlerts) {
        foreach ($s in $raw.SeverityAlerts) { $cfg.SeverityAlerts += [int]$s }
    }

    # Normalize installer keys (case and naming)
    $cfg.InstallSQLWatch = $raw.InstallSQLWatch -or $raw.InstallSqlWatch -or $false
    $cfg.InstallMaintenanceSolution = $raw.InstallMaintenanceSolution -or $false
    $cfg.ScheduleMaintenanceSolutionJobs = $raw.ScheduleMaintenanceSolutionJobs -or $false
    $cfg.MaintenanceSolutionJobSchedule = $raw.MaintenanceSolutionJobSchedule
    # Avoid boolean coalescing for strings; prefer explicit precedence and default
    if ($raw.MaintenanceJobPrefix) {
        $cfg.MaintenanceJobPrefix = $raw.MaintenanceJobPrefix
    }
    elseif ($raw.MaintenanceSolutionJobPrefix) {
        $cfg.MaintenanceJobPrefix = $raw.MaintenanceSolutionJobPrefix
    }
    else {
        $cfg.MaintenanceJobPrefix = 'aDBA - '
    }

    return $cfg
}

# If script called directly, print normalized config
if ($MyInvocation.InvocationName -eq $PSCommandPath) {
    $fullPath = Resolve-Path -Path $ConfigPath
    $normalized = Get-NormalizedConfig -Path $fullPath
    $normalized | ConvertTo-Json -Depth 5
}
