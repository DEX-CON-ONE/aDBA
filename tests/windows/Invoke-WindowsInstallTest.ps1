<#
.SYNOPSIS
    Installs aDBA on a real SQL Server for Windows with Windows authentication, and checks that
    the Agent jobs run and that the Notify job itself delivers an alert.

.DESCRIPTION
    DISPOSABLE INSTANCE ONLY: it drops the aDBA database and its jobs, and restarts SQL Server.
    Mail and chat go to a fake server on this machine. Throws on the first failed expectation.
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    [string]$SqlInstance = 'localhost',
    [string]$ServiceName = 'MSSQLSERVER',
    [string]$AgentServiceName = 'SQLSERVERAGENT',
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path,
    # Folder to install from: the unpacked release zip, or the repository itself.
    [string]$PackageRoot = $RepoRoot,
    [string]$DeployPath = 'C:\aDBA\scripts'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $RepoRoot 'tests/sql/FakeNotifyServer.psm1') -Force

function Invoke-Db {
    param([string]$Query, [string]$Database = 'aDBA')
    # No pooling: a pooled connection would be dead after the restart below.
    $conn = [System.Data.SqlClient.SqlConnection]::new("Server=$SqlInstance;Database=$Database;Integrated Security=SSPI;TrustServerCertificate=True;Pooling=False")
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand(); $cmd.CommandText = $Query; $cmd.CommandTimeout = 120
        return $cmd.ExecuteScalar()
    }
    finally { $conn.Dispose() }
}

function Assert-That {
    param([bool]$Condition, [string]$What)
    if (-not $Condition) { throw "FAILED: $What" }
    Write-Host "ok: $What"
}

function Wait-Until {
    param([scriptblock]$Condition, [int]$Seconds = 90)
    for ($i = 0; $i -lt $Seconds * 2; $i++) {
        if (& $Condition) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Get-FailedStep {
    return [string](Invoke-Db -Database 'msdb' -Query @'
SELECT STRING_AGG(CONVERT(nvarchar(max), CONCAT(j.name, N' / ', h.step_name, N': ', h.message)), NCHAR(10))
FROM dbo.sysjobhistory h JOIN dbo.sysjobs j ON j.job_id = h.job_id
WHERE j.name LIKE N'aDBA%' AND h.step_id > 0 AND h.run_status = 0;
'@)
}

$fake = Start-FakeNotifyServer
try {
    Assert-That ([string](Invoke-Db -Database 'master' -Query "SELECT host_platform FROM sys.dm_os_host_info") -eq 'Windows') 'this is SQL Server on Windows'
    Write-Host "    $(Invoke-Db -Database 'master' -Query "SELECT CONCAT(CONVERT(nvarchar(60), SERVERPROPERTY('ProductVersion')), N' ', CONVERT(nvarchar(60), SERVERPROPERTY('Edition')))")"

    # The sender runs as the Agent service account, so it lives outside the build folder.
    New-Item -ItemType Directory -Force -Path $DeployPath | Out-Null
    Copy-Item -Path (Join-Path $PackageRoot 'scripts/*') -Destination $DeployPath -Recurse -Force
    @{
        smtp     = @{ host = '127.0.0.1'; port = $fake.SmtpPort; useSsl = $false; from = 'adba@example.test'; to = 'dba@example.test' }
        webhooks = @{ slack = "http://127.0.0.1:$($fake.HttpPort)/slack" }
    } | ConvertTo-Json | Set-Content -Path (Join-Path $DeployPath 'notify.secrets.json') -Encoding utf8

    $installer = Join-Path $PackageRoot 'Install-aDBA.ps1'
    $common = @{ SqlInstance = $SqlInstance; DacpacPath = (Join-Path $PackageRoot 'sql/bin/Release/aDBA.dacpac'); SenderScriptPath = (Join-Path $DeployPath 'Send-aDBANotifications.ps1') }
    & $installer @common
    Assert-That ((Invoke-Db -Database 'msdb' -Query "SELECT COUNT(*) FROM dbo.sysjobs j JOIN dbo.sysjobsteps s ON s.job_id = j.job_id WHERE j.name = N'aDBA - Notify' AND s.subsystem = N'CmdExec'") -eq 1) 'a fresh install with Windows authentication adds the sender step to the Notify job'

    & (Join-Path $PackageRoot 'tools/Verify-Install.ps1') -SqlInstance $SqlInstance
    Assert-That ($LASTEXITCODE -eq 0) 'Verify-Install passes'

    # The change below ends every session in the database, and the installer has just started a job there.
    $idle = Wait-Until -Seconds 120 {
        (Invoke-Db -Database 'msdb' -Query "SELECT COUNT(*) FROM dbo.sysjobactivity a JOIN dbo.sysjobs j ON j.job_id = a.job_id WHERE j.name LIKE N'aDBA%' AND a.session_id = (SELECT MAX(session_id) FROM dbo.syssessions) AND a.start_execution_date IS NOT NULL AND a.stop_execution_date IS NULL") -eq 0
    }
    Assert-That $idle 'the jobs started by the installer finish'
    Stop-Service -Name $AgentServiceName
    Invoke-Db -Database 'master' -Query 'ALTER DATABASE aDBA SET RECOVERY FULL; ALTER DATABASE aDBA SET ACCELERATED_DATABASE_RECOVERY = ON WITH ROLLBACK IMMEDIATE;' | Out-Null
    Start-Service -Name $AgentServiceName

    # The guide says Windows PowerShell 5.1 works too. Running it again is also the upgrade path.
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installer -SqlInstance $SqlInstance -DacpacPath $common.DacpacPath -SenderScriptPath $common.SenderScriptPath -LeastPrivilege | Out-Host
    Assert-That ($LASTEXITCODE -eq 0) 'Windows PowerShell 5.1 can run the installer over an existing install'
    Assert-That ((Invoke-Db -Database 'master' -Query "SELECT COUNT(*) FROM sys.databases WHERE name = N'aDBA' AND recovery_model = 1 AND is_accelerated_database_recovery_on = 1") -eq 1) 'and the database options the DBA set are kept'
    Assert-That ((Invoke-Db -Database 'msdb' -Query "SELECT COUNT(*) FROM dbo.sysjobs WHERE name LIKE N'aDBA%' AND SUSER_SNAME(owner_sid) = N'aDBA_jobs'") -eq 6) 'and -LeastPrivilege gives six jobs to the limited login'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PackageRoot 'tools/Verify-Install.ps1') -SqlInstance $SqlInstance | Out-Host
    Assert-That ($LASTEXITCODE -eq 0) 'and the verification'

    # An alert, delivered by the scheduled job under the Agent service account.
    Invoke-Db @'
INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec)
VALUES (CONVERT(varchar(32), SERVERPROPERTY('ServerName')), 'ADBA_NOTIFY',
        '{"kind":"alert","canon_ref":"C2","trigger_ref":"chk:windows-test","severity":"Critical","params":{"summary":"windows delivery test"}}');
'@ | Out-Null
    $arrived = Wait-Until -Seconds 150 { @($fake.Received.ToArray() | Where-Object { $_.Body -match 'windows delivery test' }).Count -ge 2 }
    if (-not $arrived) { Write-Host (Get-FailedStep) }
    Assert-That $arrived 'the scheduled Notify job delivers an alert by mail and webhook'
    # The sender records each message just after the channel has accepted it.
    Assert-That (Wait-Until -Seconds 30 { (Invoke-Db "SELECT COUNT(*) FROM adba.outbound_message WHERE exec_status = N'sent' AND subject LIKE N'%windows delivery test%'") -ge 2 }) 'and records it as sent'

    # The approvals page in Windows PowerShell 5.1, with Windows authentication.
    $password = [guid]::NewGuid().ToString('N')
    $approvers = Join-Path $DeployPath 'approvers.json'
    $secretFile = Join-Path $DeployPath 'endpoint.secrets.json'
    @{ hmac = @{ signingKey = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N') } } | ConvertTo-Json | Set-Content -Path $secretFile -Encoding utf8
    foreach ($name in 'first', 'asmith') {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '$DeployPath\Set-aDBAApprover.ps1' -Path '$approvers' -Name $name -Password ([System.Net.NetworkCredential]::new('', '$password').SecurePassword)" | Out-Host
        Assert-That ($LASTEXITCODE -eq 0) "Set-aDBAApprover adds $name"
        if ($name -eq 'first') { & icacls $approvers /grant '*S-1-5-20:(R)' | Out-Null }
    }
    Assert-That ([bool]((Get-Acl -LiteralPath $approvers).Access | Where-Object { $_.IdentityReference -match 'NETWORK SERVICE' })) 'and keeps the access given to the endpoint account'
    $approvalId = Invoke-Db @'
DECLARE @o nvarchar(16), @a bigint, @id bigint, @i varchar(32) = CONVERT(varchar(32), SERVERPROPERTY('ServerName'));
EXEC adba.usp_remediation_dispatch N'index_rebuild', @i, N'chk:windows-page', N'{"database_name":"aDBA","schema_name":"adba","object_name":"approval","index_name":"IX_adba_approval_incident"}', NULL, @o OUTPUT, @a OUTPUT, @id OUTPUT;
SELECT @id;
'@
    $page = 'http://localhost:8615'
    $endpoint = Start-Process -FilePath 'powershell.exe' -PassThru -NoNewWindow -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$DeployPath\Start-aDBAApp.ps1", '-SqlInstance', $SqlInstance, '-ConfigPath', $secretFile, '-ApproverPath', $approvers, '-ClientAddressHeader', 'X-Forwarded-For'
    try {
        Assert-That (Wait-Until -Seconds 60 { try { (Invoke-WebRequest "$page/healthz").StatusCode -eq 200 } catch { $false } }) 'the approvals page starts in Windows PowerShell 5.1'
        $wrong = Invoke-WebRequest "$page/signin" -Method Post -Body @{ name = 'asmith'; password = 'wrong' } -SkipHttpErrorCheck
        Assert-That ($wrong.StatusCode -eq 401) 'and refuses a wrong password'
        $guess = @{ Uri = "$page/signin"; Method = 'Post'; Headers = @{ 'X-Forwarded-For' = '10.0.0.7, 10.9.9.9' }; Body = @{ name = 'asmith'; password = 'wrong' }; SkipHttpErrorCheck = $true }
        1..5 | ForEach-Object { Invoke-WebRequest @guess | Out-Null }
        Assert-That ((Invoke-WebRequest @guess).StatusCode -eq 429) 'and locks an address behind a proxy after five wrong passwords'
        $landing = Invoke-WebRequest "$page/signin" -Method Post -Body @{ name = 'asmith'; password = $password } -SessionVariable session
        Assert-That ($landing.Content -match 'Health score') 'signs an approver in from another address and shows the health page'
        foreach ($path in 'activity', 'settings', 'changes/new', 'changes/new?action=index_rebuild') {
            Assert-That ((Invoke-WebRequest "$page/$path" -WebSession $session -SkipHttpErrorCheck).StatusCode -eq 200) "and shows /$path"
        }
        $list = Invoke-WebRequest "$page/changes" -WebSession $session
        Assert-That ($list.Content -match 'name="nonce" value="([^"]+)"') 'and the changes page'
        Invoke-WebRequest "$page/approvals/decide" -Method Post -WebSession $session -Body @{ approval_id = $approvalId; decision = 'deny'; confirm = '1'; nonce = $Matches[1] } | Out-Null
        Assert-That ((Invoke-Db "SELECT CONCAT(status, N' ', approver) FROM adba.approval WHERE approval_id = $approvalId") -eq 'rejected approver:asmith') 'and records who decided'
    }
    finally { Stop-Process -Id $endpoint.Id -Force -ErrorAction SilentlyContinue }

    # The first minute after a restart, which a failover is as well.
    Restart-Service -Name $ServiceName -Force
    Start-Service -Name $AgentServiceName
    Assert-That (Wait-Until { try { (Invoke-Db -Query 'SELECT 1') -eq 1 } catch { $false } }) 'SQL Server and Agent restart'
    Invoke-Db 'EXEC dbo.usp_sqlwatch_logger_performance;' | Out-Null
    Assert-That ((Invoke-Db "SELECT COUNT(*) FROM dbo.sqlwatch_logger_perf_os_performance_counters WHERE snapshot_time >= (SELECT DATEADD(SECOND, -1, DATEADD(MINUTE, DATEDIFF(MINUTE, GETDATE(), GETUTCDATE()), sqlserver_start_time)) FROM sys.dm_os_sys_info)") -gt 0) 'counters are collected in the first minute after a restart'

    $startError = ''
    $needed = "aDBA - Collectors", "aDBA - ProcessChecks", "aDBA - RemediationWorker", "aDBA - BaselineRefresh", "aDBA - Escalation", "aDBA - Digest", "aDBA - MetadataRefresh", "aDBA - Housekeeping", "aDBA - RestoreTest"
    foreach ($job in $needed) {
        # A job that its schedule has just started is as good as one started here.
        # Agent refuses every request until it has finished starting.
        $started = Wait-Until -Seconds 60 {
            try { Invoke-Db -Database 'msdb' -Query "EXEC dbo.sp_start_job @job_name = N'$job';" | Out-Null; $true }
            catch { $script:startError = $_.Exception.Message; $startError -match 'already (running|has a pending request)|already been requested' }
        }
        if (-not $started) { throw "FAILED: could not start $job. $startError" }
    }
    $done = Wait-Until -Seconds 120 {
        (Invoke-Db -Database 'msdb' -Query "SELECT COUNT(*) FROM dbo.sysjobs j WHERE j.name LIKE N'aDBA%' AND NOT EXISTS (SELECT 1 FROM dbo.sysjobhistory h WHERE h.job_id = j.job_id AND h.step_id = 0)") -eq 0
    }
    if (-not $done) {
        Write-Host "Never finished: $(Invoke-Db -Database 'msdb' -Query "SELECT STRING_AGG(j.name, N', ') FROM dbo.sysjobs j WHERE j.name LIKE N'aDBA%' AND NOT EXISTS (SELECT 1 FROM dbo.sysjobhistory h WHERE h.job_id = j.job_id AND h.step_id = 0)")"
    }
    Assert-That $done 'every aDBA job has run'
    $failed = Get-FailedStep
    if ($failed) { Write-Host $failed }
    Assert-That (-not $failed) 'and no step failed'
    $logged = [string](Invoke-Db "SELECT STRING_AGG(CONCAT(CONVERT(nvarchar(max), event_time, 121), N' ', process_name, N': ', process_message, N' [', ERROR_NUMBER, N' in ', ERROR_PROCEDURE, N' line ', ERROR_LINE, N'] ', ERROR_MESSAGE), NCHAR(10)) FROM dbo.sqlwatch_app_log WHERE process_message_type = 'ERROR'")
    if ($logged) { Write-Host $logged }
    Assert-That (-not $logged) 'and nothing was logged as an error'
    Write-Host 'ALL WINDOWS CASES PASSED'
}
finally { Stop-FakeNotifyServer -Server $fake }
