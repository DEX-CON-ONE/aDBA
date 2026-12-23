<#
.SYNOPSIS
    Runs the central view (docs/central-view.md) across real SQL Server instances: installs a
    central server and its agents, sends real summaries through the real sender and receiver, and
    stops things to see who notices.

.DESCRIPTION
    DISPOSABLE INSTANCES ONLY: it installs aDBA, empties the central tables, takes the central
    database offline for a moment and creates a login. Nothing leaves the machine. Throws on the
    first failed expectation.

    Time is moved by changing stored times, so nothing here waits for a real 15 minutes. The two
    Agent jobs it stands in for are disabled first, so they cannot run in the middle of a case.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSAvoidUsingPlainTextForPassword', 'SaPassword',
    Justification = 'CI passes the disposable-instance sa password as a plain string from an env var. Not a user-credential prompt.')]
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$CentralServer,
    [Parameter(Mandatory)] [string[]]$AgentServer,
    [Parameter(Mandatory)] [string]$SaPassword,
    [string]$DatabaseName = 'aDBA',
    [string]$SqlPackagePath,
    [switch]$SkipInstall,
    # Keeps the pages it renders here, for someone who wants to look at them.
    [string]$PageDirectory,
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$pwsh = (Get-Command pwsh).Source
$scripts = Join-Path $RepoRoot 'scripts'
Import-Module (Join-Path $scripts 'aDBARollup.psm1') -Force
$work = Join-Path ([System.IO.Path]::GetTempPath()) "adba-central-$PID"
[void](New-Item -ItemType Directory -Path $work)
$keyFile = Join-Path $work 'rollup.keys.json'
$secure = [System.Security.SecureString]::new()
foreach ($ch in $SaPassword.ToCharArray()) { $secure.AppendChar($ch) }
$sa = [System.Management.Automation.PSCredential]::new('sa', $secure)

function Invoke-Db {
    param([string]$Server, [string]$Query, [string]$Database = $DatabaseName, [string]$User = 'sa', [string]$Pass = $SaPassword)
    $conn = [System.Data.SqlClient.SqlConnection]::new("Server=$Server;Database=$Database;User ID=$User;Password=$Pass;TrustServerCertificate=True;Pooling=False")
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand(); $cmd.CommandText = $Query; $cmd.CommandTimeout = 300
        return $cmd.ExecuteScalar()
    }
    finally { $conn.Dispose() }
}

function Assert-That {
    param([bool]$Condition, [string]$What)
    if (-not $Condition) {
        Write-Host '--- receiver log ---'
        Get-ChildItem $work -Filter 'receiver*.log' | Sort-Object LastWriteTimeUtc | Get-Content | Select-Object -Last 15 | Write-Host
        Write-Host '--- last arrivals ---'
        Write-Host (Invoke-Db $CentralServer 'SELECT (SELECT TOP (8) received_utc, key_id, sql_instance, result, detail FROM adba.rollup_inbox ORDER BY received_utc DESC FOR JSON PATH)')
        Write-Host '--- summaries waiting, and central alerts ---'
        foreach ($s in $AgentServer) { Write-Host (Invoke-Db $s "SELECT (SELECT TOP (3) created_utc, claimed_utc, exec_status, last_error FROM adba.outbound_message WHERE channel = N'ROLLUP' ORDER BY outbound_id DESC FOR JSON PATH)") }
        Write-Host (Invoke-Db $CentralServer "SELECT (SELECT TOP (3) action_exec FROM dbo.sqlwatch_meta_action_queue WHERE action_exec LIKE '%fleet:%' FOR JSON PATH)")
        throw "FAILED: $What"
    }
    Write-Host "ok: $What"
}

function Assert-Equal {
    param($Actual, $Expected, [string]$What)
    if ("$Actual" -cne "$Expected") { $What += " (expected '$Expected', got '$Actual')" }
    Assert-That ("$Actual" -ceq "$Expected") $What
}

function Invoke-Fleet {
    <# Set-aDBAFleetServer.ps1 against the central server. #>
    param([hashtable]$With)
    & (Join-Path $scripts 'Set-aDBAFleetServer.ps1') -SqlInstance $CentralServer -Database $DatabaseName -SqlCredential $sa -KeyFile $keyFile @With -Confirm:$false 6>$null 3>$null
}

function Start-Receiver {
    $log = Join-Path $work "receiver-$([guid]::NewGuid().ToString('N')).log"
    $p = Start-Process -FilePath $pwsh -PassThru -RedirectStandardOutput $log -ArgumentList @('-NoProfile', '-File', (Join-Path $scripts 'Start-aDBARollupReceiver.ps1'),
        '-Prefix', "http://localhost:$port/", '-SqlInstance', $CentralServer, '-Database', $DatabaseName, '-KeyFile', $keyFile)
    for ($i = 0; $i -lt 150; $i++) {
        try { if ((Invoke-WebRequest "http://localhost:$port/healthz" -TimeoutSec 2).StatusCode -eq 200) { return $p } } catch { Start-Sleep -Milliseconds 200 }
        if ($p.HasExited) { break }
    }
    throw "The receiver did not start: $(Get-Content $log -Raw)"
}

function Send-Summary {
    <# What the Rollup job and then the sender do on one server. #>
    param([hashtable]$Agent, [switch]$SenderOnly, [string]$Url = "http://localhost:$port/rollup", [string]$Key = $Agent.Key)
    if (-not $SenderOnly) { [void](Invoke-Db $Agent.Server 'EXEC adba.usp_rollup_emit;') }
    $env:ADBA_ROLLUP_URL = $Url; $env:ADBA_ROLLUP_KEY_ID = $Agent.KeyId; $env:ADBA_ROLLUP_KEY = $Key
    & $pwsh -NoProfile -File (Join-Path $scripts 'Send-aDBANotifications.ps1') -SqlInstance $Agent.Server -Database $DatabaseName -RollupOnly *>&1 | Out-String
}

function Send-Raw {
    <# One hand-made request. Returns the status and the result word. #>
    param([string]$Body, [string]$KeyId, [string]$Key, [long]$At = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(), [string]$Signature)
    if (-not $Signature) { $Signature = Get-aDBARollupSignature -KeyId $KeyId -Timestamp $At -Body $Body -Key $Key }
    $r = Invoke-WebRequest "http://localhost:$port/rollup" -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($Body)) -ContentType 'application/json' -SkipHttpErrorCheck `
        -Headers @{ 'X-aDBA-Key-Id' = $KeyId; 'X-aDBA-Timestamp' = "$At"; 'X-aDBA-Signature' = $Signature }
    return "$($r.StatusCode) $(($r.Content | ConvertFrom-Json).result)"
}

function Get-Status { param([hashtable]$Agent) Invoke-Db $CentralServer "SELECT monitoring_status FROM adba.vw_fleet_status WHERE sql_instance = '$($Agent.Name)'" }
function Invoke-Watch {
    <# Runs the watch and returns how many alerts it raised, optionally only those about one thing. #>
    param([string]$About = '%')
    $About = $About.Replace('\', '%')   # JSON doubles the backslash of a named instance
    [void](Invoke-Db $CentralServer "DELETE FROM dbo.sqlwatch_meta_action_queue WHERE action_exec LIKE '%fleet:%'; EXEC adba.usp_fleet_watch;")
    return Invoke-Db $CentralServer "SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec LIKE '%fleet:$About%'"
}
function Set-Silent { param([hashtable]$Agent, [int]$Minutes) [void](Invoke-Db $CentralServer "UPDATE adba.instance SET last_heartbeat_utc = DATEADD(MINUTE, -$Minutes, SYSUTCDATETIME()) WHERE sql_instance = '$($Agent.Name)'") }
function Set-Config { param([string]$Key, [string]$SqlValue) [void](Invoke-Db $CentralServer "UPDATE adba.config SET config_value = $SqlValue WHERE config_key = N'$Key'") }

$receiver = $null
$saved = @{}
try {
    foreach ($name in 'ADBA_ROLLUP_URL', 'ADBA_ROLLUP_KEY_ID', 'ADBA_ROLLUP_KEY', 'ADBA_ROLLUP_ALLOW_HTTP', 'ADBA_ROLLUP_SQL_USER', 'ADBA_ROLLUP_SQL_PASS', 'ADBA_NOTIFY_SQL_USER', 'ADBA_NOTIFY_SQL_PASS') {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $null)
    }

    # ---- Install -------------------------------------------------------------------------------
    if (-not $SkipInstall) {
        $targets = @(@{ Server = $CentralServer; Role = 'central' }) + @($AgentServer | ForEach-Object { @{ Server = $_; Role = 'agent' } })
        $targets | ForEach-Object -Parallel {
            $more = @{}; if ($using:SqlPackagePath) { $more.SqlPackagePath = $using:SqlPackagePath }
            & (Join-Path $using:RepoRoot 'Install-aDBA.ps1') -SqlInstance $_.Server -Database $using:DatabaseName -SqlCredential $using:sa -DetectionOnly -LeastPrivilege -NodeRole $_.Role @more *> (Join-Path $using:work "install-$($_.Role)-$([guid]::NewGuid()).log")
        } -ThrottleLimit 3
    }
    $jobs = "SELECT STRING_AGG(CONVERT(nvarchar(max), name), ',') WITHIN GROUP (ORDER BY name) FROM msdb.dbo.sysjobs WHERE name IN (N'aDBA - Rollup', N'aDBA - FleetWatch')"
    Assert-Equal (Invoke-Db $CentralServer $jobs) 'aDBA - FleetWatch,aDBA - Rollup' 'the central server has both central-view jobs'
    foreach ($s in $AgentServer) { Assert-Equal (Invoke-Db $s $jobs) 'aDBA - Rollup' "agent $s has only the job that sends" }

    # On Windows the Notify job runs the sender every minute. It would take a summary that this test is about to send.
    foreach ($s in @($CentralServer) + $AgentServer) {
        [void](Invoke-Db $s "DECLARE @j sysname; DECLARE c CURSOR LOCAL FOR SELECT name FROM msdb.dbo.sysjobs WHERE name IN (N'aDBA - Rollup', N'aDBA - FleetWatch', N'aDBA - Notify'); OPEN c; FETCH NEXT FROM c INTO @j; WHILE @@FETCH_STATUS = 0 BEGIN EXEC msdb.dbo.sp_update_job @job_name = @j, @enabled = 0; FETCH NEXT FROM c INTO @j; END;")
        [void](Invoke-Db $s "DELETE FROM adba.outbound_message WHERE channel = N'ROLLUP'; EXEC dbo.usp_sqlwatch_internal_process_checks;")
    }
    [void](Invoke-Db $CentralServer @'
DELETE FROM adba.fleet_instance_state; DELETE FROM adba.fleet_score_day; DELETE FROM adba.rollup_inbox; DELETE FROM adba.instance;
DELETE FROM adba.config WHERE config_key LIKE N'rollup_receiver[_]%';
'@)

    # The sender has only its own role on each server that reports.
    $env:ADBA_NOTIFY_SQL_USER = 'adba_sender_test'; $env:ADBA_NOTIFY_SQL_PASS = 'Sx1!' + [guid]::NewGuid().ToString('N')
    foreach ($s in $AgentServer) {
        [void](Invoke-Db $s @"
IF SUSER_ID(N'adba_sender_test') IS NULL CREATE LOGIN adba_sender_test WITH PASSWORD = N'$env:ADBA_NOTIFY_SQL_PASS', CHECK_POLICY = OFF;
ELSE ALTER LOGIN adba_sender_test WITH PASSWORD = N'$env:ADBA_NOTIFY_SQL_PASS';
IF USER_ID(N'adba_sender_test') IS NULL CREATE USER adba_sender_test FOR LOGIN adba_sender_test;
ALTER ROLE adba_sender ADD MEMBER adba_sender_test;
"@)
    }

    # The receiver's own login: it may hand summaries in and do nothing else.
    $receiverPass = 'Rx1!' + [guid]::NewGuid().ToString('N')
    [void](Invoke-Db $CentralServer @"
IF SUSER_ID(N'adba_receiver_test') IS NULL CREATE LOGIN adba_receiver_test WITH PASSWORD = N'$receiverPass', CHECK_POLICY = OFF;
ELSE ALTER LOGIN adba_receiver_test WITH PASSWORD = N'$receiverPass';
IF USER_ID(N'adba_receiver_test') IS NULL CREATE USER adba_receiver_test FOR LOGIN adba_receiver_test;
ALTER ROLE adba_rollup_receiver ADD MEMBER adba_receiver_test;
"@)
    $env:ADBA_ROLLUP_SQL_USER = 'adba_receiver_test'; $env:ADBA_ROLLUP_SQL_PASS = $receiverPass
    $denied = 0
    foreach ($query in 'SELECT COUNT(*) FROM adba.instance', 'SELECT COUNT(*) FROM adba.fleet_instance_state', 'SELECT COUNT(*) FROM adba.config', 'EXEC adba.usp_fleet_watch') {
        try { [void](Invoke-Db $CentralServer $query -User 'adba_receiver_test' -Pass $receiverPass) } catch { $denied++ }
    }
    Assert-Equal $denied 4 'the receiver login cannot read the central tables or run anything else'

    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()

    # ---- Adding servers ------------------------------------------------------------------------
    $n = 0
    $agents = @(foreach ($s in $AgentServer) {
        $n++
        $given = "{ $(Invoke-Fleet @{ NewKey = "agent-$n"; CentralUrl = "http://localhost:$port/rollup" }) }" | ConvertFrom-Json
        @{ Server = $s; Name = [string](Invoke-Db $s "SELECT CONVERT(varchar(32), SERVERPROPERTY('ServerName'))"); KeyId = $given.rollup.keyId; Key = $given.rollup.key }
    })
    $first = $agents[0]
    $central = @{ Server = $CentralServer; Name = [string](Invoke-Db $CentralServer "SELECT CONVERT(varchar(32), SERVERPROPERTY('ServerName'))") }
    $receiver = Start-Receiver

    foreach ($a in $agents) { [void](Send-Summary $a) }
    Assert-Equal (Invoke-Db $CentralServer "SELECT COUNT(*) FROM adba.vw_fleet_status WHERE monitoring_status = N'pending_approval'") $agents.Count 'every new server waits for approval'
    Assert-Equal (Invoke-Db $CentralServer 'SELECT COUNT(*) FROM adba.fleet_instance_state') 0 'and nothing it says is stored yet'
    Assert-Equal (Invoke-Watch) 0 'and it raises no alert'
    foreach ($a in $agents) { Invoke-Fleet @{ Approve = $a.Name } | Out-Null; [void](Send-Summary $a) }
    [void](Invoke-Db $CentralServer 'EXEC adba.usp_rollup_emit;')
    Assert-Equal (Invoke-Db $CentralServer "SELECT COUNT(*) FROM adba.vw_fleet_status WHERE monitoring_status = N'reporting' AND health_score IS NOT NULL") ($agents.Count + 1) 'once approved, every server reports, the central one included'
    Assert-Equal @(Invoke-Fleet @{}).Count ($agents.Count + 1) 'and the command lists them'
    foreach ($a in $agents) {
        $own = Invoke-Db $a.Server @'
DECLARE @s nvarchar(max); EXEC adba.usp_rollup_emit @debug = 1, @summary = @s OUTPUT;
SELECT CONCAT(JSON_VALUE(@s, '$.score.health_score'), '/', JSON_VALUE(@s, '$.score.critical_count'), '/', (SELECT COUNT(*) FROM OPENJSON(@s, '$.findings')))
'@
        $there = Invoke-Db $CentralServer "SELECT CONCAT(health_score, '/', critical_count, '/', (SELECT COUNT(*) FROM adba.vw_fleet_finding f WHERE f.sql_instance = v.sql_instance)) FROM adba.vw_fleet_status v WHERE sql_instance = '$($a.Name)'"
        Assert-Equal $there $own "$($a.Name) shows the same score, criticals and findings centrally as on itself"
        Assert-Equal (Invoke-Db $a.Server "SELECT COUNT(*) FROM adba.outbound_message WHERE channel = N'ROLLUP' AND exec_status = N'sent'") 2 'and marks its summaries sent'
    }

    # ---- Requests that must not get in ---------------------------------------------------------
    $body = [string](Invoke-Db $first.Server 'DECLARE @s nvarchar(max); EXEC adba.usp_rollup_emit @debug = 1, @summary = @s OUTPUT; SELECT @s')
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $heartbeat = "SELECT CONVERT(varchar(30), last_heartbeat_utc, 126) FROM adba.instance WHERE sql_instance = '$($first.Name)'"
    $before = Invoke-Db $CentralServer $heartbeat
    Assert-Equal (Send-Raw $body $first.KeyId 'not the key') '401 rejected_signature' 'a wrong key is refused'
    Assert-Equal (Send-Raw $body 'nobody' $first.Key) '401 rejected_signature' 'an unknown key name is refused the same way'
    Assert-Equal (Send-Raw $body 'local' 'unknown') '401 rejected_signature' 'the name reserved for the central server is refused'
    $signature = Get-aDBARollupSignature -KeyId $first.KeyId -Timestamp $now -Body $body -Key $first.Key
    Assert-Equal (Send-Raw ($body -replace '"health_score":\d+', '"health_score":100 ') $first.KeyId '' $now $signature) '401 rejected_signature' 'a changed summary is refused'
    Assert-Equal (Send-Raw $body $first.KeyId $first.Key ($now - 400)) '401 rejected_clock' 'an old request is refused'
    Assert-Equal (Send-Raw ($body -replace '"sql_instance":"[^"]+"', "`"sql_instance`":`"$($central.Name)`"") $first.KeyId $first.Key) '403 rejected_identity' 'a server cannot report as the central server'
    Assert-Equal (Send-Raw ($body -replace '"sql_instance":"[^"]+"', '"sql_instance":"SOMEONE"') $first.KeyId $first.Key) '403 rejected_identity' 'one key cannot register a second server'
    if ($agents.Count -gt 1) {
        Assert-Equal (Send-Raw ($body -replace '"sql_instance":"[^"]+"', "`"sql_instance`":`"$($agents[1].Name)`"") $first.KeyId $first.Key) '403 rejected_identity' 'one server cannot report as another'
    }
    Assert-Equal (Send-Raw '{"schema":1}' $first.KeyId $first.Key) '400 rejected_payload' 'a summary without its essentials is refused'
    Assert-Equal (Send-Raw 'not json' $first.KeyId $first.Key) '400 rejected_payload' 'and so is something else entirely'
    Assert-Equal (Send-Raw ($body -replace '"schema":1', '"schema":2') $first.KeyId $first.Key) '400 rejected_payload' 'and a newer format'
    Assert-Equal (Send-Raw ($body -replace '"generated_utc":"\d{4}', '"generated_utc":"2199') $first.KeyId $first.Key) '400 rejected_payload' 'and a summary from the future'
    Assert-Equal (Send-Raw ('x' * 600KB) $first.KeyId $first.Key) '413 rejected_payload' 'and one that is too large'
    Assert-Equal (Invoke-Db $CentralServer $heartbeat) $before 'none of these counted as a sign of life'
    Assert-Equal (Send-Raw $body $first.KeyId $first.Key) '200 accepted' 'the untouched summary is accepted'
    $before = Invoke-Db $CentralServer $heartbeat
    Assert-Equal (Send-Raw $body $first.KeyId $first.Key) '200 duplicate' 'the same one again is a duplicate'
    Assert-Equal (Invoke-Db $CentralServer $heartbeat) $before 'which is not a sign of life either'

    # ---- A summary that is signed but odd ------------------------------------------------------
    $newer = { param($text, $seconds) $text -replace '"generated_utc":"[^"]+"', "`"generated_utc`":`"$([datetime]::UtcNow.AddSeconds($seconds).ToString('yyyy-MM-ddTHH:mm:ss.fff'))`"" }
    $oddPages = Join-Path $work 'odd'
    $odd = & $newer ($body -replace '"findings":\[', '"findings":[{"last_evaluated_utc":"nope","check_value":"zz"},') 1
    Assert-Equal (Send-Raw $odd $first.KeyId $first.Key) '200 accepted' 'a summary with odd details is accepted'
    Assert-That ((Invoke-Db $CentralServer 'SELECT COUNT(CONVERT(varchar(30), last_evaluated_utc)) FROM adba.vw_fleet_finding') -gt 0) 'and does not break the findings of the other servers'
    & (Join-Path $scripts 'Export-aDBAFleetReport.ps1') -CentralInstance $CentralServer -Database $DatabaseName -SqlCredential $sa -OutputDirectory $oddPages 3>$null | Out-Null
    $oddIndex = Get-Content (Join-Path $oddPages 'index.html') -Raw
    Assert-That ($oddIndex -match 'last summary could not be read' -and $oddIndex -match [regex]::Escape($central.Name)) 'the page is still written, and says which summary it could not read'
    Assert-Equal (Send-Raw (& $newer ($body -replace '"host_name":"[^"]*"', '"host_name":"a\u001b[2Jb"') 2) $first.KeyId $first.Key) '400 rejected_payload' 'control characters in a name are refused'
    Start-Sleep -Seconds 2
    [void](Send-Summary $first)

    # ---- Slow and hostile clients --------------------------------------------------------------
    $slow = @(foreach ($head in @("POST /rollup HTTP/1.1`r`nHost: localhost:$port`r`nX-aDBA-Key-Id: $($first.KeyId)`r`nX-aDBA-Signature: sha256=$('0' * 64)`r`nContent-Length: 5000`r`n`r`nx",
                "POST /rollup HTTP/1.1`r`nHost: localhost:$port`r`nContent-Length: 5000`r`n`r`nx", "POST /nothing HTTP/1.1`r`nHost: localhost:$port`r`nContent-Length: 5000`r`n`r`nx")) {
        for ($i = 0; $i -lt 15; $i++) {
            $c = [System.Net.Sockets.TcpClient]::new('localhost', $port)
            $bytes = [Text.Encoding]::ASCII.GetBytes($head); $c.GetStream().Write($bytes, 0, $bytes.Length); $c
        }
    })
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Assert-Equal (Invoke-WebRequest "http://localhost:$port/healthz" -TimeoutSec 20 -SkipHttpErrorCheck).StatusCode 200 '45 clients that never finish do not stop the receiver'
    Assert-That ($watch.Elapsed.TotalSeconds -lt 5) "or slow it down ($([int]$watch.Elapsed.TotalMilliseconds) ms)"
    foreach ($c in $slow) { $c.Dispose() }

    $stall = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $stall.Start()
    $stalled = Start-ThreadJob -ScriptBlock {
        $c = ($using:stall).AcceptTcpClient(); $s = $c.GetStream(); $b = [byte[]]::new(65536); [void]$s.Read($b, 0, $b.Length)
        $h = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 100`r`n`r`n{"); $s.Write($h, 0, $h.Length); $s.Flush()
        Start-Sleep -Seconds 60
    }
    $watch.Restart()
    [void](Send-Summary $first -Url "http://localhost:$($stall.LocalEndpoint.Port)/rollup")
    Assert-That ($watch.Elapsed.TotalSeconds -lt 25) 'a central server that stops in the middle of its answer does not hold up the sender'
    Assert-Equal (Invoke-Db $first.Server "SELECT COUNT(*) FROM adba.outbound_message WHERE channel = N'ROLLUP' AND exec_status = N'pending' AND last_error LIKE N'%15 seconds%'") 1 'and the summary waits for another try'
    $stall.Stop(); Stop-Job $stalled; Remove-Job $stalled -Force

    # ---- A server stops reporting --------------------------------------------------------------
    $stop = "$($first.Name):"
    Assert-Equal (Invoke-Watch) 0 'no alert while everything reports'
    Set-Silent $first 16
    Assert-Equal (Invoke-Watch) 0 'nor for a quiet server just after the receiver started'
    Set-Config 'rollup_receiver_resumed_utc' 'CONVERT(nvarchar(30), DATEADD(MINUTE, -60, SYSUTCDATETIME()), 126)'
    Set-Silent $first 14
    Assert-Equal (Get-Status $first) 'reporting' '14 quiet minutes are within the limit'
    Set-Silent $first 16
    Assert-Equal (Get-Status $first) 'stopped' 'after 16 the server counts as stopped'
    Assert-Equal (Invoke-Watch $stop) 1 'and the watch raises one alert'
    $queued = Invoke-Db $CentralServer "SELECT TOP (1) action_exec FROM dbo.sqlwatch_meta_action_queue WHERE action_exec LIKE '%fleet:$($stop.Replace('\', '%'))%'"
    Assert-That ($queued -match '"severity":"Critical"' -and $queued -match 'has stopped reporting') 'it is Critical and says what happened'
    [void](Invoke-Db $CentralServer 'EXEC adba.usp_process_notifications;')
    Assert-That ((Invoke-Db $CentralServer "SELECT COUNT(*) FROM adba.outbound_message WHERE channel <> N'ROLLUP' AND rendered_payload LIKE N'%$($first.Name.Replace('\', '%')) has stopped reporting%' AND created_utc > DATEADD(MINUTE, -1, SYSUTCDATETIME())") -ge 1) 'and it reaches the normal alert channels'
    $incident = "SELECT COUNT(*) FROM adba.incident WHERE sql_instance = '$($first.Name)' AND status = N'{0}'"
    Assert-Equal (Invoke-Db $CentralServer ($incident -f 'open')) 1 'an incident is open'
    Assert-Equal (Invoke-Watch $stop) 0 'the next watch does not repeat it'
    [void](Invoke-Db $CentralServer "UPDATE adba.instance SET last_alert_utc = DATEADD(MINUTE, -241, SYSUTCDATETIME()) WHERE sql_instance = '$($first.Name)'")
    Assert-Equal (Invoke-Watch $stop) 1 'after four hours it reminds'

    if ($PageDirectory) {
        & (Join-Path $scripts 'Export-aDBAFleetReport.ps1') -CentralInstance $CentralServer -Database $DatabaseName -SqlCredential $sa -OutputDirectory $PageDirectory | Out-Null
    }
    $pages = Join-Path $work 'pages'
    Invoke-Fleet @{ Edit = $first.Name; DisplayName = '<b>Orders & billing</b>' } | Out-Null
    & (Join-Path $scripts 'Export-aDBAFleetReport.ps1') -CentralInstance $CentralServer -Database $DatabaseName -SqlCredential $sa -OutputDirectory $pages | Out-Null
    Assert-Equal $LASTEXITCODE 1 'the page export reports a stopped server in its exit code'
    $index = Get-Content (Join-Path $pages 'index.html') -Raw
    Assert-That ($index -match '&lt;b&gt;Orders &amp; billing&lt;/b&gt;' -and $index -notmatch '<b>Orders') 'names from a server cannot inject markup into the page'
    Assert-That ($index -match '(?i)stopped reporting') 'the page says that it has stopped'
    Assert-Equal @(Get-ChildItem $pages -Filter '*.html').Count ($agents.Count + 2) 'and every server has its own page'
    Invoke-Fleet @{ Edit = $first.Name; DisplayName = '' } | Out-Null

    [void](Send-Summary $first)
    Assert-Equal (Get-Status $first) 'reporting' 'its next summary brings it back'
    Assert-Equal (Invoke-Watch "$stop%:back") 1 'with one notice that it is back'
    Assert-Equal (Invoke-Db $CentralServer ($incident -f 'open')) 0 'and the incident is closed'
    Assert-Equal (Invoke-Watch) 0 'and then silence'

    Invoke-Fleet @{ Mute = $first.Name; Hours = 1 } | Out-Null
    Set-Silent $first 60
    Assert-Equal (Invoke-Watch $stop) 0 'a server muted for planned work raises nothing'
    Assert-Equal (Get-Status $first) 'stopped' 'but still shows as stopped'
    Invoke-Fleet @{ Mute = $first.Name; Hours = 0 } | Out-Null
    Assert-Equal (Invoke-Watch $stop) 1 'when the mute ends and it is still down, the alert comes'
    [void](Send-Summary $first); [void](Invoke-Watch)

    # ---- A server reports, but its checks have stopped ----------------------------------------
    $stale = $body -replace '"last_check_utc":"[^"]+"', '"last_check_utc":"2026-01-01T00:00:00"' -replace '"generated_utc":"[^"]+"', "`"generated_utc`":`"$([datetime]::UtcNow.AddSeconds(2).ToString('yyyy-MM-ddTHH:mm:ss.fff'))`""
    Assert-Equal (Send-Raw $stale $first.KeyId $first.Key) '200 accepted' 'a summary with old check times is accepted'
    Assert-Equal (Get-Status $first) 'checks_stopped' 'and the server is shown as not checking'
    Assert-Equal (Invoke-Watch $stop) 1 'which raises its own alert'
    Start-Sleep -Seconds 3
    [void](Send-Summary $first)
    Assert-Equal (Invoke-Watch "$stop%:back") 1 'and a notice when the checks run again'

    # ---- The central server's own trouble ------------------------------------------------------
    $receiver.Kill(); $receiver.WaitForExit()
    [void](Send-Summary $first)
    $queue = "SELECT COUNT(*) FROM adba.outbound_message WHERE channel = N'ROLLUP' AND exec_status = N'pending'"
    Assert-Equal (Invoke-Db $first.Server $queue) 1 'with the receiver down, the summary waits on the server'
    [void](Invoke-Db $first.Server 'EXEC adba.usp_rollup_emit; EXEC adba.usp_rollup_emit;')
    Assert-Equal (Invoke-Db $first.Server $queue) 1 'and newer ones replace it instead of piling up'
    foreach ($a in $agents) { Set-Silent $a 30 }
    Set-Config 'rollup_receiver_last_seen_utc' 'CONVERT(nvarchar(30), DATEADD(MINUTE, -30, SYSUTCDATETIME()), 126)'
    Assert-Equal (Invoke-Watch) 1 'one alert'
    Assert-Equal (Invoke-Db $CentralServer "SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec LIKE '%fleet:receiver:%'") 1 'about the receiver, and none that blames a server'
    $receiver = Start-Receiver
    for ($i = 0; $i -lt 50 -and (Invoke-Db $CentralServer "SELECT DATEDIFF(SECOND, TRY_CONVERT(datetime2, config_value, 126), SYSUTCDATETIME()) FROM adba.config WHERE config_key = N'rollup_receiver_last_seen_utc'") -gt 30; $i++) { Start-Sleep -Milliseconds 200 }
    Assert-Equal (Invoke-Watch 'receiver:%:back') 1 'once it is back there is a notice'
    Assert-Equal (Invoke-Watch) 0 'and the servers get time to report again'
    Set-Config 'rollup_receiver_resumed_utc' 'CONVERT(nvarchar(30), DATEADD(MINUTE, -16, SYSUTCDATETIME()), 126)'
    if ($agents.Count -gt 1) {
        Assert-Equal (Invoke-Watch) 1 'servers that are all still silent then make one alert'
        Assert-Equal (Invoke-Db $CentralServer "SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec LIKE '%fleet:path:%'") 1 'which points at the way to the receiver, not at each server'
        Assert-Equal (Invoke-Watch) 0 'and is not repeated'
    }
    foreach ($a in $agents) { [void](Invoke-Db $a.Server "UPDATE adba.outbound_message SET next_attempt_utc = NULL WHERE channel = N'ROLLUP'"); [void](Send-Summary $a) }
    if ($agents.Count -gt 1) { Assert-Equal (Invoke-Watch 'path:%:back') 1 'with one notice when they get through again' }
    Set-Config 'rollup_receiver_resumed_utc' 'CONVERT(nvarchar(30), DATEADD(MINUTE, -60, SYSUTCDATETIME()), 126)'
    Assert-Equal (Invoke-Watch) 0 'and nothing more'

    [void](Invoke-Db $CentralServer "ALTER DATABASE [$DatabaseName] SET OFFLINE WITH ROLLBACK IMMEDIATE" -Database 'master')
    try { [void](Send-Summary $first) } finally { [void](Invoke-Db $CentralServer "ALTER DATABASE [$DatabaseName] SET ONLINE" -Database 'master') }
    Assert-Equal (Invoke-Db $first.Server $queue) 1 'with the central database down, the summary waits too'
    # After a failed sign-in .NET answers from memory for a few seconds, so allow it some tries.
    for ($i = 0; $i -lt 10 -and (Invoke-Db $first.Server $queue) -gt 0; $i++) {
        if ($i -gt 0) { Start-Sleep -Seconds 2 }
        [void](Invoke-Db $first.Server "UPDATE adba.outbound_message SET next_attempt_utc = NULL WHERE channel = N'ROLLUP'")
        [void](Send-Summary $first -SenderOnly)
    }
    Assert-Equal (Invoke-Db $first.Server $queue) 0 'and arrives once it is up, without a restart of the receiver'

    # ---- The sender's own rules ----------------------------------------------------------------
    [void](Send-Summary $first -Url 'http://central.example.test/rollup')
    Assert-That ([string](Invoke-Db $first.Server "SELECT TOP (1) last_error FROM adba.outbound_message WHERE channel = N'ROLLUP' ORDER BY created_utc DESC") -match '(?i)https') 'the sender refuses to post over plain HTTP to another machine'
    $out = Send-Summary $first -Key 'wrong'
    Assert-That (-not $out.Contains($first.Key)) 'a refused summary does not print the key'

    # ---- Central server renamed ----------------------------------------------------------------
    [void](Invoke-Db $CentralServer "DELETE FROM adba.fleet_instance_state WHERE sql_instance = '$($central.Name)'; DELETE FROM adba.fleet_score_day WHERE sql_instance = '$($central.Name)'; UPDATE adba.instance SET sql_instance = 'OLDNAME' WHERE hmac_key_id = 'local'")
    $said = ''; try { [void](Invoke-Db $CentralServer 'EXEC adba.usp_rollup_emit;') } catch { $said = $_.Exception.Message }
    Assert-That ($said -match 'used to be called OLDNAME') 'a renamed central server says what to do'
    Invoke-Fleet @{ Remove = 'OLDNAME' } | Out-Null
    [void](Invoke-Db $CentralServer 'EXEC adba.usp_rollup_emit;')
    Assert-Equal (Get-Status $central) 'reporting' 'and reports again once the old name is removed'

    # ---- Removing a server ---------------------------------------------------------------------
    Invoke-Fleet @{ Remove = $first.Name } | Out-Null
    Start-Sleep -Milliseconds 1500
    [void](Send-Summary $first)
    Assert-Equal (Invoke-Db $CentralServer "SELECT COUNT(*) FROM adba.instance WHERE sql_instance = '$($first.Name)'") 0 'a removed server cannot add itself back'
    & (Join-Path $scripts 'Export-aDBAFleetReport.ps1') -CentralInstance $CentralServer -Database $DatabaseName -SqlCredential $sa -OutputDirectory $pages | Out-Null
    Assert-Equal @(Get-ChildItem $pages -Filter '*.html').Count ($agents.Count + 1) 'and its page is gone'
    Write-Host 'ALL CENTRAL VIEW CASES PASSED'
}
finally {
    if ($receiver -and -not $receiver.HasExited) { $receiver.Kill(); $receiver.WaitForExit() }   # Windows keeps its log locked until then
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    Remove-Item -LiteralPath $work -Recurse -Force
}
