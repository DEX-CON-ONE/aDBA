<#
.SYNOPSIS
    The parts of the central view (docs/central-view.md) that only Windows can show: the receiver
    answering HTTPS by itself, the scheduled Notify job sending a summary, and who can read the keys.

.DESCRIPTION
    DISPOSABLE MACHINE ONLY: it installs aDBA on two local SQL Server instances, trusts a self-signed
    certificate, and adds an HTTPS binding. Run it as an administrator, in
    PowerShell 7. It follows the guide's own steps. Throws on the first failed expectation.
#>
#Requires -Version 7.0
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSAvoidUsingPlainTextForPassword', 'SaPassword',
    Justification = 'CI passes the disposable-instance sa password as a plain string from an env var. Not a user-credential prompt.')]
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$CentralServer,
    [Parameter(Mandatory)] [string]$AgentServer,
    [Parameter(Mandatory)] [string]$SaPassword,
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path,
    [string]$DeployPath = 'C:\aDBA-central-test'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-Db {
    param([string]$Server, [string]$Query, [string]$Database = 'aDBA')
    $conn = [System.Data.SqlClient.SqlConnection]::new("Server=$Server;Database=$Database;Integrated Security=True;TrustServerCertificate=True;Pooling=False")
    $conn.Open()
    try { $cmd = $conn.CreateCommand(); $cmd.CommandText = $Query; $cmd.CommandTimeout = 300; return $cmd.ExecuteScalar() }
    finally { $conn.Dispose() }
}

function Assert-That {
    param([bool]$Condition, [string]$What)
    if (-not $Condition) { throw "FAILED: $What" }
    Write-Host "ok: $What"
}

function Get-Reader {
    <# Accounts that may read a file, as SIDs. #>
    param([string]$Path)
    @((Get-Acl -LiteralPath $Path).Access | Where-Object AccessControlType -EQ 'Allow' |
        ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique)
}

function Invoke-Job {
    <# Starts an Agent job, waits for it and returns 1 when it succeeded. #>
    param([string]$Server, [string]$Name)
    $last = "SELECT ISNULL(MAX(h.instance_id), 0) FROM dbo.sysjobhistory h JOIN dbo.sysjobs j ON j.job_id = h.job_id WHERE j.name = N'$Name' AND h.step_id = 0"
    # The schedule may start the job first, and Agent then refuses this start: any new run will do.
    $before = Invoke-Db $Server $last 'msdb'
    try { [void](Invoke-Db $Server "EXEC dbo.sp_start_job @job_name = N'$Name';" 'msdb') } catch { Write-Host "    $($_.Exception.Message)" }
    for ($i = 0; $i -lt 120; $i++) {
        $now = Invoke-Db $Server $last 'msdb'
        if ($now -gt $before) { return Invoke-Db $Server "SELECT run_status FROM dbo.sysjobhistory WHERE instance_id = $now" 'msdb' }
        Start-Sleep -Seconds 1
    }
    throw "The job $Name did not finish."
}

$machine = [Environment]::MachineName
$port = 8620
$prefix = "https://+:$port/"
$central = Join-Path $DeployPath 'central'
$agent = Join-Path $DeployPath 'agent'
$keyFile = Join-Path $central 'rollup.keys.json'
$receiver = $null
$cert = $null
try {
    & (Join-Path $RepoRoot 'tests/sql/Invoke-CentralViewTest.ps1') -CentralServer $CentralServer -AgentServer $AgentServer -SaPassword $SaPassword
    [void](Invoke-Db $CentralServer 'DELETE FROM adba.fleet_instance_state; DELETE FROM adba.fleet_score_day; DELETE FROM adba.rollup_inbox; DELETE FROM adba.instance;')

    foreach ($folder in $central, $agent) {
        New-Item -ItemType Directory -Force -Path $folder | Out-Null
        Copy-Item -Path (Join-Path $RepoRoot 'scripts/*') -Destination $folder -Recurse -Force
    }

    # ---- Who can read the keys -----------------------------------------------------------------
    $fleet = Join-Path $central 'Set-aDBAFleetServer.ps1'
    $given = "{ $(& $fleet -NewKey 'win-agent' -CentralUrl "https://${machine}:$port/rollup") }" | ConvertFrom-Json
    $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $allowed = @('S-1-5-18', 'S-1-5-32-544', $me) | Sort-Object -Unique
    Assert-That (-not (Compare-Object (Get-Reader $keyFile) $allowed)) 'only administrators, the system and the account that made the key can read the key file'
    # The guide: give the receiver's account read access, and later changes keep it.
    & icacls $keyFile /grant '*S-1-5-19:R' | Out-Null
    & $fleet -NewKey 'spare' | Out-Null
    Assert-That ((Get-Reader $keyFile) -contains 'S-1-5-19') 'a second key keeps the access given to the receiver account'
    Assert-That (-not (Compare-Object (Get-Reader $keyFile) ($allowed + 'S-1-5-19'))) 'and lets nobody else in'

    # ---- HTTPS without a proxy -----------------------------------------------------------------
    $cert = New-SelfSignedCertificate -DnsName $machine -CertStoreLocation Cert:\LocalMachine\My
    $root = [System.Security.Cryptography.X509Certificates.X509Store]::new('Root', 'LocalMachine')
    $root.Open('ReadWrite'); $root.Add($cert); $root.Close()
    & netsh http add sslcert ipport=0.0.0.0:$port certhash=$($cert.Thumbprint) appid='{4f0e4a53-5d8e-4a5c-9a63-0d8f4f3f7a10}' | Out-Host
    Assert-That ($LASTEXITCODE -eq 0) 'the certificate step in the guide works'
    & netsh http add urlacl url=$prefix user="$([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)" | Out-Host
    Assert-That ($LASTEXITCODE -eq 0) 'the address step in the guide works'

    $log = Join-Path $DeployPath 'receiver.log'
    $receiver = Start-Process -FilePath (Get-Command pwsh).Source -PassThru -RedirectStandardOutput $log -ArgumentList @(
        '-NoProfile', '-File', (Join-Path $central 'Start-aDBARollupReceiver.ps1'), '-SqlInstance', $CentralServer, '-Prefix', $prefix)
    $up = $false
    for ($i = 0; $i -lt 60 -and -not $up -and -not $receiver.HasExited; $i++) {
        try { $up = (Invoke-WebRequest "https://${machine}:$port/healthz" -TimeoutSec 3).StatusCode -eq 200 } catch { Start-Sleep -Milliseconds 500 }
    }
    if (-not $up) { Get-Content $log | Write-Host }
    Assert-That $up 'the receiver answers HTTPS with a certificate Windows trusts'

    # ---- The scheduled job sends ---------------------------------------------------------------
    @{ rollup = $given.rollup } | ConvertTo-Json | Set-Content -Path (Join-Path $agent 'notify.secrets.json') -Encoding utf8
    & (Join-Path $RepoRoot 'Install-aDBA.ps1') -SqlInstance $AgentServer -DetectionOnly -NodeRole agent -SenderScriptPath (Join-Path $agent 'Send-aDBANotifications.ps1')
    $name = Invoke-Db $AgentServer "SELECT CONVERT(varchar(32), SERVERPROPERTY('ServerName'))"
    foreach ($round in 'waits for approval', 'reports') {
        Assert-That ((Invoke-Job $AgentServer 'aDBA - Rollup') -eq 1) 'the Rollup job succeeds'
        Assert-That ((Invoke-Job $AgentServer 'aDBA - Notify') -eq 1) 'the Notify job succeeds'
        $status = Invoke-Db $CentralServer "SELECT monitoring_status FROM adba.vw_fleet_status WHERE sql_instance = '$name'"
        if ($round -eq 'waits for approval') {
            if ($status -ne 'pending_approval') {
                Get-Content $log | Write-Host
                Write-Host (Invoke-Db $AgentServer "SELECT TOP (1) message FROM dbo.sysjobhistory h JOIN dbo.sysjobs j ON j.job_id = h.job_id WHERE j.name = N'aDBA - Notify' AND h.step_id > 0 ORDER BY h.instance_id DESC" 'msdb')
            }
            Assert-That ($status -eq 'pending_approval') "$name $round, over HTTPS, sent by its own Agent job"
            & $fleet -SqlInstance $CentralServer -Approve $name -Confirm:$false
        }
        else { Assert-That ($status -eq 'reporting') "$name $round once approved" }
    }

    # ---- Removing it ---------------------------------------------------------------------------
    & $fleet -SqlInstance $CentralServer -Remove $name -Confirm:$false
    $keys = (Get-Content $keyFile -Raw | ConvertFrom-Json).keys.PSObject.Properties.Name
    Assert-That (($keys -join ',') -eq 'spare') 'removing the server removes its key and no other'
    Assert-That (-not (Compare-Object (Get-Reader $keyFile) ($allowed + 'S-1-5-19'))) 'and the key file keeps its permissions'
    Write-Host 'ALL WINDOWS CENTRAL VIEW CASES PASSED'
}
finally {
    if ($receiver -and -not $receiver.HasExited) { $receiver.Kill() }
    if ($cert) {
        & netsh http delete urlacl url=$prefix | Out-Null
        & netsh http delete sslcert ipport=0.0.0.0:$port | Out-Null
        Remove-Item -LiteralPath "Cert:\LocalMachine\Root\$($cert.Thumbprint)", "Cert:\LocalMachine\My\$($cert.Thumbprint)" -ErrorAction SilentlyContinue
    }
}
