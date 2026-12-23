param(
    [switch]$NonInteractive,
    [string]$ConfigPath = "aDBA-Configuration\aDBAConfig.json",
    [string]$Server,
    [switch]$WhatIf
)

# Load the JSON configuration file
$configFilePath = $ConfigPath
$rawBaseConfig = Get-Content $configFilePath | ConvertFrom-Json

# Helper: merge an override spec JSON into the base config (used when installer is called with a per-server spec)
function Merge-ConfigOverrides {
    param(
        [psobject]$Base,
        [string]$OverridePath
    )
    # Start with a deep copy of base
    $merged = $Base | ConvertTo-Json -Depth 10 | ConvertFrom-Json
    if ((Test-Path $OverridePath) -and ($OverridePath -ne $configFilePath)) {
        $rawOverride = Get-Content $OverridePath | ConvertFrom-Json

        if ($rawOverride.PSObject.Properties.Name -contains 'ServerName') {
            $merged.TargetServer = @($rawOverride.ServerName)
        }
        if ($rawOverride.PSObject.Properties.Name -contains 'Email') {
            $e = $rawOverride.Email
            if ($e.MailServer) { $merged.MailServer = $e.MailServer }
            if ($e.DBMailAccountName) { $merged.DBMailAccountName = $e.DBMailAccountName }
            if ($e.DBMailProfileName) { $merged.DBMailProfileName = $e.DBMailProfileName }
            if ($e.AgentOperatorName) { $merged.AgentOperatorName = $e.AgentOperatorName }
            if ($e.AgentOperatorEmail) { $merged.AgentOperatorEmail = $e.AgentOperatorEmail }
            if ($e.ServerEmailAddress) { $merged.ServerEmailAddress = $e.ServerEmailAddress }
        }
        if ($rawOverride.PSObject.Properties.Name -contains 'Modules') {
            $m = $rawOverride.Modules
            if ($m.MaintenanceSolution -and $m.MaintenanceSolution.Install -ne $null) { $merged.InstallMaintenanceSolution = $m.MaintenanceSolution.Install }
            if ($m.MaintenanceSolution -and $m.MaintenanceSolution.Schedule) { $merged.MaintenanceSolutionJobSchedule = $m.MaintenanceSolution.Schedule }
            if ($m.MaintenanceSolution -and $m.MaintenanceSolution.JobPrefix) { $merged.MaintenanceJobPrefix = $m.MaintenanceSolution.JobPrefix }
            if ($m.SQLWatch -and $m.SQLWatch.Install -ne $null) { $merged.InstallSQLWatch = $m.SQLWatch.Install }
        }

        foreach ($prop in $rawOverride.PSObject.Properties) {
            $name = $prop.Name
            if ($merged.PSObject.Properties.Name -notcontains $name) {
                $merged | Add-Member -NotePropertyName $name -NotePropertyValue $prop.Value -Force
            }
        }
    }
    return $merged
}

# Merge base config with any overrides provided via the ConfigPath (if spec provided)
$mergedRaw = Merge-ConfigOverrides -Base $rawBaseConfig -OverridePath $configFilePath

function Convert-ToBooleanString {
    param(
        [Parameter(Mandatory=$true)]$Value
    )
    if ($null -eq $Value) { return 'false' }
    $s = $Value.ToString().Trim().ToLowerInvariant()
    if ($s -in @('true','1','y','yes')) { return 'true' }
    return 'false'
}

function Get-NormalizedConfig {
    param(
        [Parameter(Mandatory=$true)] [pscustomobject]$Raw
    )

    $norm = [ordered]@{}

    if ($Raw.PSObject.Properties.Name -contains 'TargetServer') {
        $servers = @()
        $rawServers = $Raw.TargetServer
        if ($rawServers -is [array]) { $servers = $rawServers } else { $servers = @($rawServers) }
        $servers = $servers | Where-Object { $_ -and $_.ToString().Trim().Length -gt 0 } | ForEach-Object { $_.ToString().Trim() } | Select-Object -Unique
        $norm['TargetServer'] = $servers
    }

    foreach ($k in @('BossMode','DBMailAccountName','DBMailProfileName','AgentOperatorName','MailServer','AgentOperatorEmail','ServerEmailAddress','ServerEnvironment','MaintenanceSolutionJobSchedule')) {
        if ($Raw.PSObject.Properties.Name -contains $k) { $norm[$k] = $Raw.$k }
    }

    foreach ($k in @('MessageAlerts','SeverityAlerts')) {
        if ($Raw.PSObject.Properties.Name -contains $k) {
            $v = $Raw.$k
            if ($v -is [array]) { $norm[$k] = ($v | ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ -ne '' }) -join ',' }
            else { $norm[$k] = $v.ToString() }
        }
    }

    foreach ($k in @('InstallMaintenanceSolution','ScheduleMaintenanceSolutionJobs')) {
        if ($Raw.PSObject.Properties.Name -contains $k) { $norm[$k] = Convert-ToBooleanString -Value $Raw.$k }
    }

    if ($Raw.PSObject.Properties.Name -contains 'InstallSQLWatch') {
        $norm['InstallSQLWatch'] = Convert-ToBooleanString -Value $Raw.InstallSQLWatch
    } elseif ($Raw.PSObject.Properties.Name -contains 'InstallSqlWatch') {
        $norm['InstallSQLWatch'] = Convert-ToBooleanString -Value $Raw.InstallSqlWatch
    }

    if ($Raw.PSObject.Properties.Name -contains 'MaintenanceJobPrefix') {
        $norm['MaintenanceJobPrefix'] = $Raw.MaintenanceJobPrefix
    } elseif ($Raw.PSObject.Properties.Name -contains 'MaintenanceSolutionJobPrefix') {
        $norm['MaintenanceJobPrefix'] = $Raw.MaintenanceSolutionJobPrefix
    }

    return [pscustomobject]$norm
}

function Test-ConfigBool {
    param(
        [hashtable]$Config,
        [string]$Key
    )
    if (-not $Config.ContainsKey($Key)) { return $false }
    $v = $Config[$Key]
    if ($null -eq $v) { return $false }
    $s = $v.ToString().Trim().ToLowerInvariant()
    return ($s -in @('true','1','y','yes'))
}

# Function to change configuration values
function Change-Config {
    Write-Host "Viewing and Changing Configuration Values..."
    
    # Display current configuration
    Write-Host "`nCurrent Configuration:"
    $config | Format-List

    # Loop until the user provides valid configuration values
    $configUpdated = $false
    while (-not $configUpdated) {
        try {
            # Ask the user if they want to change values
            $changeConfig = Read-Host "`nDo you want to change any configuration values? (Y/N)"
            
            if ($changeConfig -eq "Y") {
                # Iterate over each configuration key in the JSON
                foreach ($key in $config.PSObject.Properties.Name) {
                    # Display the current value
                    $currentValue = $config.$key
                    
                    if ($key -eq "TargetServer") {
                        # Special handling for TargetServer - Ask user if they want to use registered servers or manually enter
                        do {
                            $serverInputMethod = Read-Host "Do you want to (1) Enter target SQL Server instance names manually or (2) Use SSMS Registered Servers? Enter 1 or 2:"
                            
                            if ($serverInputMethod -eq "1") {
                                # Manual entry
                                $newValue = Read-Host "Enter the target SQL Server instance names (comma-separated, no quotes, Current: $($currentValue -join ', '))"
                                if (-not [string]::IsNullOrEmpty($newValue)) {
                                    $newValueArray = $newValue -split "," | ForEach-Object { $_.Trim() }
                                    $config.$key = $newValueArray
                                }
                                break
                            }
                            elseif ($serverInputMethod -eq "2") {
                                # Use registered servers from SSMS with user options for source and group
                                try {
                                    Import-Module dbatools

                                    # Prompt for registered server details
                                    $regSource = Read-Host "Enter the source for registered servers (leave empty for 'Local Server Groups')"
                                    if (-not $regSource) {
                                        $regSource = "Local Server Groups"
                                    }

                                    $regGroup = Read-Host "Enter the group name (leave empty for no group)"
                                    $specificServer = Read-Host "Enter a specific server name (leave empty to include all servers in the group)"

                                    # Retrieve all registered servers from the specified source
                                    $registeredServers = Get-DbaRegServer

                                    # Filter the results using Where-Object based on user input
                                    if ($specificServer) {
                                        # Filter for a specific server names
                                        $filteredServers = $registeredServers | Where-Object { $_.ServerName -like "*$specificServer*" }
                                    }
                                    elseif ($regGroup) {
                                        # Filter for a specific group name
                                        $filteredServers = $registeredServers | Where-Object { $_.GroupName -eq $regGroup }
                                    }
                                    else {
                                        # No filters, use all servers from the source
                                        $filteredServers = $registeredServers
                                    }

                                    # Extract server names and update the JSON configuration
                                    $serverNamesArray = $filteredServers.ServerName | ForEach-Object { $_.Trim() }
                                    $config.$key = $serverNamesArray

                                    Write-Host "Registered servers retrieved successfully:"
                                    $serverNamesArray | ForEach-Object { Write-Host "- $_" }
                                }
                                catch {
                                    Write-Host "Failed to retrieve registered servers. Make sure dbatools is installed and the registered servers list is accessible."
                                    continue
                                }
                                break
                            }
                            else {
                                Write-Host "Intelligence test failed. Please try again." -ForegroundColor Red
                            }
                        } while ($true)
                    }
                    else {
                        # Generic prompt for other configuration keys
                        $newValue = Read-Host "Enter new value for $key (Current: $currentValue, press Enter to keep)"
                        
                        # If the user provides a new value, update it; otherwise, keep the current value
                        if (-not [string]::IsNullOrEmpty($newValue)) {
                            $config.$key = $newValue
                        }
                    }
                }

                # Save changes back to the JSON file
                $config | ConvertTo-Json | Set-Content $configFilePath
                Write-Host "Configuration updated successfully!"
                $configUpdated = $true
            }
            elseif ($changeConfig -eq "N") {
                $configUpdated = $true
            }
            else {
                Write-Host "Invalid selection. Please enter 'Y' or 'N'."
            }
        }
        catch {
            Write-Host "An error occurred during configuration. Restarting configuration..."
        }
    }
}

# Function to perform installation
function Install-aDBA {
    Write-Host "`nProceeding with the aDBA Installation..." -ForegroundColor Green

    # Load updated configuration from merged raw and normalize
    $config = Get-NormalizedConfig -Raw $mergedRaw

    # If a single server override parameter was passed, use that
    if ($Server) { $config.TargetServer = @($Server) }

    # Now $config.TargetServer will be treated as an array
    $TargetServerArray = $config.TargetServer

    # Display the server and configuration settings before proceeding
    foreach ($server in $TargetServerArray) {
       # Display Configuration for Confirmation
        Write-Host "`nInstallation Target Server: $server" -ForegroundColor Green  # Show only the current server
        Write-Host ""
        Write-Host "Current Configuration Options:"

        foreach ($key in $config.PSObject.Properties.Name) {
            $value = $config.$key
            if ($key -eq "TargetServer") {
                Write-Host "$key : $server"  # Display only the current server for TargetServer
            } else {
                Write-Host "$key : $value"
            }
        }

        if (-not $NonInteractive) {
            # Ask the user if they want to proceed with the installation or change configuration
            $proceedInstall = Read-Host "`nDo you want to proceed with the installation? (Y/N, Enter 'C' to change configuration)"
            
            if ($proceedInstall -eq "N") {
                Write-Host "Installation aborted by the user." -ForegroundColor Red
                return
            }
            elseif ($proceedInstall -eq "C") {
                # Run the configuration change function and then restart the installation
                Change-Config
                Write-Host "`nRestarting installation process..." -ForegroundColor Yellow
                return Install-aDBA
            }
            elseif ($proceedInstall -ne "Y") {
                Write-Host "Invalid selection. Please enter 'Y', 'N', or 'C'." -ForegroundColor Red
                return Install-aDBA
            }
        }
        
        # Proceed with the installation
        try {
            Import-Module dbatools

            # Helper to run actions with WhatIf support
            function Invoke-InstallAction {
                param(
                    [string]$Description,
                    [scriptblock]$Action
                )
                if ($WhatIf) { Write-Host "WhatIf: $Description"; return }
                try { & $Action } catch { Write-Host "Error during: $Description - $_" -ForegroundColor Red }
            }

            # Connect to the target server
            $serverConnection = Connect-DbaInstance -SqlInstance $server

            # Check if the aDBA database exists, create if it doesn't
            if ($serverConnection.Databases.Name -notcontains 'aDBA') {
                Invoke-InstallAction -Description "Create aDBA database on $server" -Action { New-DbaDatabase -SqlInstance $serverConnection -Database 'aDBA' }
            }

            # Execute SQL file to create the config table if it doesn't exist
            $sqlFilePath = "aDBA-Configuration\Resources\aDBAConfig_Table.sql"
            Invoke-InstallAction -Description "Create aDBAConfig table on $server" -Action { Invoke-DbaQuery -SqlInstance $serverConnection -Database 'aDBA' -File $sqlFilePath }

            # Loop through each configuration item and upsert into aDBAConfig using parameters
            foreach ($key in $config.PSObject.Properties.Name) {
                $value = $config.$key

                $upsertSql = @"
IF NOT EXISTS (SELECT 1 FROM aDBAConfig WHERE ConfigName = @ConfigName)
BEGIN
    INSERT INTO aDBAConfig (ConfigName, ConfigValue, DateAdded)
    VALUES (@ConfigName, @ConfigValue, GETDATE())
END
ELSE
BEGIN
    UPDATE aDBAConfig
    SET ConfigValue = @ConfigValue, DateModified = GETDATE()
    WHERE ConfigName = @ConfigName
END
"@

                $nameParam = $key
                $valueParam = if ($key -eq 'TargetServer') { $server } else { $value }
                Invoke-InstallAction -Description "Upsert config $nameParam into aDBAConfig on $server" -Action { Invoke-DbaQuery -SqlInstance $serverConnection -Database 'aDBA' -Query $upsertSql -SqlParameters @{ ConfigName = $nameParam; ConfigValue = "$valueParam" } }
            }


            Write-Host "`nConfiguration values loaded into aDBAConfig table successfully." -ForegroundColor Green

            # Transition: Use values from the aDBAConfig table going forward
            Write-Host "`nSwitching to database-driven configuration values..." -ForegroundColor Magenta
            
            # Query all configuration values from the aDBAConfig table
            $configFromDb = Invoke-DbaQuery -SqlInstance $serverConnection -Database 'aDBA' -Query "SELECT ConfigName, ConfigValue FROM aDBAConfig"
            
            # Convert the result set to a hashtable for easier access
            $dbConfig = @{}
            foreach ($row in $configFromDb) {
                $dbConfig[$row.ConfigName] = $row.ConfigValue
            }

            Write-Host "`nExecuting installation commands with database-driven values..." -ForegroundColor Green

            # Check if the Database Mail account exists
            $dbMailAccountExists = Get-DbaDbMailAccount -SqlInstance $serverConnection -Account $dbConfig['DBMailAccountName'] -ErrorAction SilentlyContinue
            if (-not $dbMailAccountExists) {
                Invoke-InstallAction -Description "Create Database Mail Account $($dbConfig['DBMailAccountName']) on $server" -Action { New-DbaDbMailAccount -SqlInstance $serverConnection -Account $dbConfig['DBMailAccountName'] -DisplayName $dbConfig['DBMailAccountName'] -MailServer $dbConfig['MailServer'] -EmailAddress $dbConfig['ServerEmailAddress'] -Description "Created by aDBA+Solutions_Install.ps1 | To be used for SQL Server alerts and notifications" -Force }
            }

            # Check if the Database Mail profile exists
            $dbMailProfileExists = Get-DbaDbMailProfile -SqlInstance $serverConnection -Profile $dbConfig['DBMailProfileName'] -ErrorAction SilentlyContinue
            if (-not $dbMailProfileExists) {
                Invoke-InstallAction -Description "Create Database Mail Profile $($dbConfig['DBMailProfileName']) on $server" -Action { New-DbaDbMailProfile -SqlInstance $serverConnection -Profile $dbConfig['DBMailProfileName'] -MailAccountName $dbConfig['DBMailAccountName'] }
            }

            # Check if the SQL Agent operator exists
            $operatorExists = Get-DbaAgentOperator -SqlInstance $serverConnection -Operator $dbConfig['AgentOperatorName'] -ErrorAction SilentlyContinue
            if (-not $operatorExists) {
                Invoke-InstallAction -Description "Create SQL Agent Operator $($dbConfig['AgentOperatorName']) on $server" -Action { New-DbaAgentOperator -SqlInstance $serverConnection -Operator $dbConfig['AgentOperatorName'] -EmailAddress $dbConfig['AgentOperatorEmail'] }
            }
            
            
            ### Additional installation commands go here using $dbConfig values...  ###
            # Check if Ola Hallengren's maintenance solution should be installed
            if (Test-ConfigBool -Config $dbConfig -Key 'InstallMaintenanceSolution') {
                Write-Host "`nInstalling Ola Hallengren's Maintenance Solution..."

                # Determine the schedule parameter for AutoScheduleJobs
                $scheduleOption = $null
                if (Test-ConfigBool -Config $dbConfig -Key 'ScheduleMaintenanceSolutionJobs' -and $dbConfig.ContainsKey('MaintenanceSolutionJobSchedule')) {
                    $scheduleOption = $dbConfig['MaintenanceSolutionJobSchedule']
                }

                try {
                    # Install the maintenance solution with the specified schedule option, if provided
                    if ($scheduleOption) {
                        Invoke-InstallAction -Description "Install Ola Hallengren Maintenance Solution on $server with schedule $scheduleOption" -Action { Install-DbaMaintenanceSolution -SqlInstance $serverConnection -Database 'aDBA' -InstallJobs -AutoScheduleJobs $scheduleOption }
                        Write-Host "`nOla Hallengren's Maintenance Solution installed and scheduled with $scheduleOption."
                    } else {
                        # Install without scheduling if no valid schedule option is provided
                        Invoke-InstallAction -Description "Install Ola Hallengren Maintenance Solution on $server without schedule" -Action { Install-DbaMaintenanceSolution -SqlInstance $serverConnection -Database 'aDBA' -InstallJobs }
                        Write-Host "`nOla Hallengren's Maintenance Solution installed without scheduling."
                    }

                    # Retrieve all jobs with the description "Source: https://ola.hallengren.com" to identify maintenance jobs
                    $maintenanceJobs = Get-DbaAgentJob -SqlInstance $serverConnection | Where-Object { $_.Description -like 'Source: https://ola.hallengren.com' }

                    # Prefix jobs as specified in the configuration
                    $jobPrefix = if ($dbConfig.ContainsKey('MaintenanceJobPrefix')) { $dbConfig['MaintenanceJobPrefix'] } elseif ($dbConfig.ContainsKey('MaintenanceSolutionJobPrefix')) { $dbConfig['MaintenanceSolutionJobPrefix'] } else { 'aDBA - ' }
                    foreach ($job in $maintenanceJobs) {
                        $newJobName = "$jobPrefix$($job.Name)"
                        Invoke-InstallAction -Description "Prefix maintenance job $($job.Name) to $newJobName on $server" -Action { Set-DbaAgentJob -SqlInstance $serverConnection -Job $job.Name -NewName $newJobName -Description 'Source: SQLOPTIMISE + https://ola.hallengren.com' }
                        if (-not $WhatIf) { Write-Host "Prefixed job: $newJobName" }
                    }

                } catch {
                    Write-Host "An error occurred during the installation of Ola Hallengren's Maintenance Solution: $_"
                }
            } else {
                Write-Host "Ola Hallengren's Maintenance Solution installation is disabled in the configuration."
            }


            # Check if SQL Watch installation is enabled in the configuration
            $installSqlWatch = if ($dbConfig.ContainsKey('InstallSQLWatch')) { Test-ConfigBool -Config $dbConfig -Key 'InstallSQLWatch' } elseif ($dbConfig.ContainsKey('InstallSqlWatch')) { Test-ConfigBool -Config $dbConfig -Key 'InstallSqlWatch' } else { $false }
            if ($installSqlWatch) {
                Write-Host "`nInstalling SQL Watch on the target server..." -ForegroundColor Magenta

                # Install SQL Watch using dbatools
                try {
                    Invoke-InstallAction -Description "Install SQL Watch on $server" -Action { Install-DbaSqlWatch -SqlInstance $serverConnection -Database 'aDBA' -Confirm:$false }
                    Write-Host "`nSQL Watch installation completed successfully." -ForegroundColor Green
                    # Configure SQL Watch settings
                    Write-Host "`nConfiguring SQLWatch settings..." -ForegroundColor Magenta
                    Invoke-InstallAction -Description "Configure SQL Watch default agent jobs on $server" -Action { Invoke-DbaQuery -SqlInstance $serverConnection -Database 'aDBA' -Query "EXEC [dbo].[usp_sqlwatch_config_create_default_agent_jobs]" }
                    if (-not $WhatIf) { Write-Host "`nSQLWATCH missing jobs added." -ForegroundColor Cyan }
                    Invoke-InstallAction -Description "Set SQL Watch blocked proc threshold on $server" -Action { Invoke-DbaQuery -SqlInstance $serverConnection -Database 'aDBA' -Query "EXEC [dbo].[usp_sqlwatch_config_sqlserver_set_blocked_proc_threshold]" }
                    if (-not $WhatIf) { Write-Host "`nSQLWATCH blocked process threshold set." -ForegroundColor Cyan }
                    Write-Host "`nSQL Watch settings configured successfully." -ForegroundColor Green
                }
                catch {
                    Write-Host "An error occurred during SQL Watch installation: $_" -ForegroundColor Red
                }
            } else {
                Write-Host "`nSQL Watch installation is disabled in the configuration. Skipping SQL Watch installation." -ForegroundColor Gray
            }

            Write-Host "aDBA installation complete." -ForegroundColor Green

            # Run post-install verification (if not a WhatIf dry-run)
            if (-not $WhatIf) {
                try {
                    $verifyScript = Join-Path $PSScriptRoot 'tools\Verify-Install.ps1'
                    if (Test-Path $verifyScript) {
                        Write-Host "Running post-install verification script: $verifyScript" -ForegroundColor Cyan
                        & $verifyScript
                        Write-Host "Post-install verification finished." -ForegroundColor Green
                    }
                    else {
                        Write-Host "Post-install verification script not found at $verifyScript" -ForegroundColor Yellow
                    }
                }
                catch {
                    Write-Host "Post-install verification failed: $_" -ForegroundColor Red
                }
            }
        }
        catch {
            Write-Host "An error occurred during the installation. Please check the server connection and configuration settings." -ForegroundColor Red
        }
    }
}


# Main script logic
if (-not $NonInteractive) {
    # Ask user if they want to change configuration values before proceeding
    $viewConfig = Read-Host "Do you want to view or change aDBA configuration values before proceeding with the installation? (Y/N)"

    if ($viewConfig -eq "Y") {
        Change-Config
    }
}

# Proceed with the installation
Install-aDBA

