<#
.SYNOPSIS
    Publishes a disposable aDBA database and starts the app for the browser tests.

.DESCRIPTION
    Test use only. Expects a built DACPAC in sql/bin/Release, and in -RunDir the throwaway files
    sa-password.txt, approver-password.txt and notify.secrets.json. Replaces -Database if it
    exists. Adds an admin, 'browser-tester', and an approver, 'browser-approver', with
    the same password, and leaves the app running in the
    background; its output goes to endpoint.log and endpoint.err in -RunDir.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RunDir,
    [Parameter(Mandatory = $true)][string]$SqlInstance,
    [Parameter(Mandatory = $true)][ValidatePattern('^aDBA_\w+$')][string]$Database,
    [int]$Port = 9001
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$scripts = Join-Path $repoRoot 'scripts'
Import-Module (Join-Path $scripts 'aDBASql.psm1') -Force
Import-Module (Join-Path $scripts 'aDBAApproverAuth.psm1') -Force

$saPassword = (Get-Content -LiteralPath (Join-Path $RunDir 'sa-password.txt') -Raw).Trim()
$credential = [pscredential]::new('sa', [System.Net.NetworkCredential]::new('', $saPassword).SecurePassword)

$deadline = [datetime]::UtcNow.AddMinutes(2)
while (-not ($probe = Test-aDBAConnection -SqlInstance $SqlInstance -SqlCredential $credential).Ok) {
    if ([datetime]::UtcNow -gt $deadline) { throw "SQL Server did not start: $($probe.Error)" }
    Start-Sleep -Seconds 2
}

& sqlpackage /Action:Publish "/SourceFile:$(Join-Path $repoRoot 'sql/bin/Release/aDBA.dacpac')" `
    "/TargetServerName:$SqlInstance" "/TargetDatabaseName:$Database" /TargetUser:sa "/TargetPassword:$saPassword" `
    /TargetTrustServerCertificate:True /p:CreateNewDatabase=True
if ($LASTEXITCODE -ne 0) { throw 'Publishing the test database failed.' }

$approvers = Join-Path $RunDir 'approvers.json'
$approverPassword = (Get-Content -LiteralPath (Join-Path $RunDir 'approver-password.txt') -Raw).Trim()
foreach ($person in @(@('browser-tester', 'admin'), @('browser-approver', 'approver'))) {
    Set-aDBAApproverPassword -Path $approvers -Name $person[0] -Role $person[1] -Password ([System.Net.NetworkCredential]::new('', $approverPassword).SecurePassword)
}

# The app's login gets the rights Start-aDBAApp.ps1 names and nothing else, as in a real install.
$endpointPassword = 'aA1!' + [guid]::NewGuid().ToString('N')
Set-Content -LiteralPath (Join-Path $RunDir 'endpoint-password.txt') -Value $endpointPassword
$login = 'aDBA_test_endpoint'
Invoke-aDBASqlNonQuery -SqlInstance $SqlInstance -SqlCredential $credential -Database $Database -Query @"
IF SUSER_ID(N'$login') IS NOT NULL DROP LOGIN [$login];
CREATE LOGIN [$login] WITH PASSWORD = N'$endpointPassword';
CREATE USER [$login] FOR LOGIN [$login];
ALTER ROLE adba_reader ADD MEMBER [$login];
ALTER ROLE adba_approver ADD MEMBER [$login];
ALTER ROLE adba_operator ADD MEMBER [$login];
USE master;
GRANT VIEW SERVER STATE TO [$login];
USE msdb;
DROP USER IF EXISTS [$login];
CREATE USER [$login] FOR LOGIN [$login];
GRANT SELECT ON dbo.backupset TO [$login];
GRANT SELECT ON dbo.sysjobs TO [$login];
GRANT SELECT ON dbo.sysjobhistory TO [$login];
"@ | Out-Null

# The child reads the password from the file, so it never appears on a command line.
$start = @'
$pw = [System.Net.NetworkCredential]::new('', (Get-Content -LiteralPath '{0}/endpoint-password.txt' -Raw).Trim()).SecurePassword
& '{1}/Start-aDBAApp.ps1' -Prefix 'http://localhost:{2}/' -SqlInstance '{3}' -Database '{4}' `
    -SqlCredential ([pscredential]::new('{5}', $pw)) -ConfigPath '{0}/notify.secrets.json' -ApproverPath '{0}/approvers.json'
'@ -f $RunDir, $scripts, $Port, $SqlInstance, $Database, $login
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($start))
$child = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-OutputFormat', 'Text', '-EncodedCommand', $encoded -PassThru `
    -RedirectStandardOutput (Join-Path $RunDir 'endpoint.log') -RedirectStandardError (Join-Path $RunDir 'endpoint.err')

for ($i = 0; $i -lt 60; $i++) {
    if ($child.HasExited) { throw "The endpoint stopped: $(Get-Content -LiteralPath (Join-Path $RunDir 'endpoint.err') -Raw)" }
    try {
        if ((Invoke-WebRequest -Uri "http://localhost:$Port/healthz" -UseBasicParsing).StatusCode -eq 200) {
            Write-Host "Endpoint ready on port $Port"
            return
        }
    }
    catch { Start-Sleep -Milliseconds 500 }
}
throw 'The endpoint did not answer within 30 seconds.'
