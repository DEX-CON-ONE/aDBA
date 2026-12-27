<#
.SYNOPSIS
    Runs scripts/Send-aDBANotifications.ps1 against a real database and a fake mail and chat
    server on this machine, and checks what arrives.

.DESCRIPTION
    DISPOSABLE INSTANCE ONLY: it empties the notification tables of the database it is given.
    Nothing leaves the machine. Throws on the first failed expectation.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSAvoidUsingPlainTextForPassword', 'SaPassword',
    Justification = 'CI passes the disposable-instance sa password as a plain string from an env var. Not a user-credential prompt.')]
# PSReviewUnusedParameter does not follow a parameter into the function that uses it.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'SaPassword')]
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$ServerName,
    [Parameter(Mandatory)] [string]$SaPassword,
    [string]$DatabaseName = 'aDBA_citest',
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$senderScript = Join-Path $RepoRoot 'scripts/Send-aDBANotifications.ps1'
$pwsh = (Get-Process -Id $PID).Path

function Invoke-Db {
    param([string]$Query)
    $conn = [System.Data.SqlClient.SqlConnection]::new("Server=$ServerName;Database=$DatabaseName;User ID=sa;Password=$SaPassword;TrustServerCertificate=True")
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand(); $cmd.CommandText = $Query
        return $cmd.ExecuteScalar()
    }
    finally { $conn.Dispose() }
}

function Assert-That {
    param([bool]$Condition, [string]$What)
    if (-not $Condition) { throw "FAILED: $What. Received: $($received.ToArray() | ConvertTo-Json -Depth 4)" }
    Write-Host "ok: $What"
}

function Get-Received {
    param([string]$Kind)
    # The comma keeps it an array: a single unrolled item would report its own Count.
    return , @($received.ToArray() | Where-Object { $_.Kind -eq $Kind })
}

function Clear-Queue {
    $received.Clear()
    Invoke-Db 'DELETE FROM adba.outbound_message; DELETE FROM dbo.sqlwatch_meta_action_queue;' | Out-Null
}

Import-Module (Join-Path $PSScriptRoot 'FakeNotifyServer.psm1') -Force
$fake = Start-FakeNotifyServer
$received = $fake.Received

$insert = @'
DECLARE @i varchar(32) = CONVERT(varchar(32), SERVERPROPERTY('ServerName'));
INSERT INTO adba.outbound_message (sql_instance, channel, severity, escalation_tier, approval_id, canon_ref, dedup_key, subject, rendered_payload, exec_status, created_utc)
SELECT @i, v.channel, N'Critical', N'Critical', {0}, 'B2', CONCAT(N'{1}', n.n), N'{1}',
       (SELECT rendered_payload FROM adba.ufn_render_channel_payload(v.channel, N'Critical', N'{1}', N'body', {2}, N'k')),
       N'pending', DATEADD(HOUR, -{3}, SYSUTCDATETIME())
FROM (VALUES {4}) v(channel) CROSS JOIN (SELECT TOP ({5}) n = ROW_NUMBER() OVER (ORDER BY (SELECT 1)) FROM sys.all_columns) n;
'@
$noLinks = 'NULL, NULL, NULL'
$links = "N'{{APPROVE_URL}}', N'{{DENY_URL}}', N'{{ACK_URL}}'"

$senderLogin = 'aDBA_sender_only'
$senderPassword = 'aA1!' + [guid]::NewGuid().ToString('N')
$loop = $null
$saved = @{}
try {
    # The sender runs with the adba_sender role only, as docs/notification-fabric-impl.md advises.
    Invoke-Db ("IF SUSER_ID('$senderLogin') IS NULL CREATE LOGIN [$senderLogin] WITH PASSWORD = N'$senderPassword'; ELSE ALTER LOGIN [$senderLogin] WITH PASSWORD = N'$senderPassword'; " +
        "DROP USER IF EXISTS [$senderLogin]; CREATE USER [$senderLogin] FOR LOGIN [$senderLogin]; ALTER ROLE adba_sender ADD MEMBER [$senderLogin];") | Out-Null

    $settings = @{
        ADBA_NOTIFY_SQL_USER = $senderLogin; ADBA_NOTIFY_SQL_PASS = $senderPassword
        ADBA_NOTIFY_SMTP_HOST = '127.0.0.1'; ADBA_NOTIFY_SMTP_PORT = "$($fake.SmtpPort)"; ADBA_NOTIFY_SMTP_USESSL = 'false'
        ADBA_NOTIFY_SMTP_FROM = 'adba@example.test'; ADBA_NOTIFY_SMTP_TO = 'dba@example.test'
        ADBA_NOTIFY_WEBHOOK_SLACK = "http://127.0.0.1:$($fake.HttpPort)/slack"
        ADBA_NOTIFY_WEBHOOK_PAGER = "http://127.0.0.1:$($fake.HttpPort)/down"
        ADBA_NOTIFY_WEBHOOK_TEAMS = $null; ADBA_NOTIFY_WEBHOOK_DISCORD = $null; ADBA_NOTIFY_HMAC_KEY = $null
        ADBA_NOTIFY_APPROVAL_BASEURL = 'http://approvals.example.test'
        ADBA_NOTIFY_GRAPH_TENANT_ID = $null; ADBA_NOTIFY_GRAPH_CLIENT_ID = 'app-id'; ADBA_NOTIFY_GRAPH_CLIENT_SECRET = 'app&secret'
        ADBA_NOTIFY_GRAPH_LOGIN_URL = "http://127.0.0.1:$($fake.HttpPort)"; ADBA_NOTIFY_GRAPH_API_URL = "http://127.0.0.1:$($fake.HttpPort)"
    }
    foreach ($name in $settings.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $settings[$name])
    }
    $run = @('-NoProfile', '-File', $senderScript, '-SqlInstance', $ServerName, '-Database', $DatabaseName)

    Clear-Queue
    & $pwsh @run -TestMessage | Out-Null
    Assert-That ($LASTEXITCODE -eq 1) 'the test message reports a broken channel in its exit code'
    Assert-That ((Get-Received 'mail').Count -eq 1 -and (Get-Received '/slack').Count -eq 1) 'and reaches the working channels'

    # 300 old alerts on two channels, and one current alert.
    Clear-Queue
    Invoke-Db ($insert -f 'NULL', 'old', $noLinks, 9, "(N'EMAIL'), (N'SLACK')", 300) | Out-Null
    Invoke-Db ($insert -f 'NULL', 'fresh', $noLinks, 0, "(N'EMAIL')", 1) | Out-Null
    & $pwsh @run | Out-Null
    $mail = Get-Received 'mail'; $chat = Get-Received '/slack'
    Assert-That ($mail.Count -eq 2 -and $chat.Count -eq 1) 'a backlog of 300 alerts arrives as one message per channel, beside the current alert'
    Assert-That (@($mail | Where-Object { $_.Body -match '300 alert\(s\)' }).Count -eq 1) 'and the message says how many were closed'

    $received.Clear()
    & $pwsh @run | Out-Null
    Assert-That ($received.Count -eq 0) 'the next run sends nothing again'

    # The morning report, then the same through Microsoft 365.
    Clear-Queue
    Invoke-Db 'EXEC adba.usp_build_digest' | Out-Null
    & $pwsh @run | Out-Null
    $mail = Get-Received 'mail'
    Assert-That ($mail.Count -eq 1 -and $mail[0].Body -match 'Health score' -and $mail[0].Body -match 'href="http://approvals\.example\.test/"' -and $mail[0].Body -notmatch '\{\{') 'the morning report arrives with links to the app'
    Clear-Queue
    Invoke-Db 'EXEC adba.usp_build_digest' | Out-Null
    $env:ADBA_NOTIFY_GRAPH_TENANT_ID = 'tenant-id'; $env:ADBA_NOTIFY_SMTP_TO = 'dba@example.test, oncall@example.test'
    & $pwsh @run | Out-Null
    $token = Get-Received '/tenant-id/oauth2/v2.0/token'; $sent = Get-Received '/v1.0/users/adba%40example.test/sendMail'
    Assert-That ($token.Count -eq 1 -and $token[0].Body -match 'client_secret=app%26secret' -and $sent.Count -eq 1 -and $sent[0].Auth -eq 'Bearer fake-token') 'with Microsoft 365 set up, the sender signs in and sends as the mailbox'
    $message = $sent[0].Body | ConvertFrom-Json
    Assert-That ($message.message.body.content -match 'Health score' -and $message.message.toRecipients.Count -eq 2 -and (Get-Received 'mail').Count -eq 0) 'to every reader, and not through SMTP as well'
    $env:ADBA_NOTIFY_GRAPH_TENANT_ID = ''; $env:ADBA_NOTIFY_SMTP_TO = 'dba@example.test'

    # A broken webhook and one that is not configured.
    Clear-Queue
    Invoke-Db ($insert -f 'NULL', 'page', $noLinks, 0, "(N'PAGER'), (N'TEAMS')", 1) | Out-Null
    & $pwsh @run *>&1 | Out-Null
    & $pwsh @run *>&1 | Out-Null
    Assert-That ((Get-Received '/down').Count -eq 1) 'a failed message waits before it is tried again'
    Assert-That ((Invoke-Db "SELECT COUNT(*) FROM adba.outbound_message WHERE channel = N'PAGER' AND exec_status = N'pending' AND retry_count = 1 AND next_attempt_utc > SYSUTCDATETIME() AND last_error IS NOT NULL") -eq 1) 'and stays queued with its error'
    Assert-That ((Invoke-Db "SELECT COUNT(*) FROM adba.outbound_message WHERE channel = N'TEAMS' AND exec_status = N'skipped'") -eq 1) 'a channel that is not configured is skipped'
    Invoke-Db "UPDATE adba.outbound_message SET retry_count = 9, next_attempt_utc = NULL WHERE channel = N'PAGER'" | Out-Null
    & $pwsh @run *>&1 | Out-Null
    Assert-That ((Invoke-Db "SELECT COUNT(*) FROM adba.outbound_message WHERE channel = N'PAGER' AND exec_status = N'failed'") -eq 1) 'the tenth failure is the last'

    # An approval, without and with a signing key.
    $approval = Invoke-Db @'
INSERT INTO adba.incident (sql_instance, severity, summary, status) VALUES (CONVERT(varchar(32), SERVERPROPERTY('ServerName')), N'Critical', N'sender test', N'open');
DECLARE @inc bigint = SCOPE_IDENTITY();
INSERT INTO adba.approval (incident_id, action_code, status, expires_utc) VALUES (@inc, N'grow_file', N'pending', DATEADD(HOUR, 1, SYSUTCDATETIME()));
SELECT CONVERT(bigint, SCOPE_IDENTITY());
'@
    Clear-Queue
    Invoke-Db ($insert -f $approval, 'approve', $links, 0, "(N'EMAIL')", 1) | Out-Null
    & $pwsh @run *>&1 | Out-Null
    $mail = Get-Received 'mail'
    Assert-That ($mail.Count -eq 1 -and $mail[0].Body -match 'approvals\.example\.test' -and $mail[0].Body -notmatch '\{\{|decide\?') 'an approval without a signing key is delivered with a link to the approval page'

    $env:ADBA_NOTIFY_HMAC_KEY = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N')
    Clear-Queue
    Invoke-Db ($insert -f $approval, 'approve', $links, 0, "(N'EMAIL')", 1) | Out-Null
    & $pwsh @run *>&1 | Out-Null
    $mail = Get-Received 'mail'
    $token = if ($mail.Count -eq 1 -and $mail[0].Body -match 'd=approve(?:&amp;|&)t=([\w\-.]+)') { $Matches[1] } else { '' }
    $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($token)))
    Assert-That ($token -ne '' -and (Invoke-Db "SELECT CONVERT(varchar(64), token_hash, 2) FROM adba.approval WHERE approval_id = $approval") -eq $hash) 'with a key it carries a one-click link, and only the hash is stored'

    # Kept running beside the server.
    Clear-Queue
    $loopLog = [System.IO.Path]::GetTempFileName()
    $loop = Start-Process -FilePath $pwsh -ArgumentList ($run + @('-LoopSeconds', '1')) -PassThru -RedirectStandardOutput $loopLog
    for ($n = 1; $n -le 2; $n++) {
        Invoke-Db ($insert -f 'NULL', "loop$n", $noLinks, 0, "(N'SLACK')", 1) | Out-Null
        for ($i = 0; $i -lt 200 -and (Get-Received '/slack').Count -lt $n; $i++) { Start-Sleep -Milliseconds 100 }
    }
    if ((Get-Received '/slack').Count -ne 2) {
        Write-Host "Sender exited: $($loop.HasExited). Its output:"
        Get-Content -Path $loopLog | Write-Host
        Write-Host "Fake server: $($fake.Job.State) $(Receive-Job $fake.Job 2>&1)"
        Write-Host (Invoke-Db "SELECT STRING_AGG(CONCAT(subject, N' ', exec_status, N' ', retry_count, N' ', last_error), N'; ') FROM adba.outbound_message")
    }
    Assert-That ((Get-Received '/slack').Count -eq 2 -and -not $loop.HasExited) 'with -LoopSeconds it keeps sending'
    Assert-That ((Invoke-Db "SELECT DATEDIFF(SECOND, TRY_CONVERT(datetime2, config_value, 126), SYSUTCDATETIME()) FROM adba.config WHERE config_key = N'notify_sender_last_run_utc'") -lt 60) 'and records when it last ran'
    Write-Host 'ALL SENDER CASES PASSED'
}
finally {
    if ($loop -and -not $loop.HasExited) { $loop.Kill() }
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    Stop-FakeNotifyServer -Server $fake
}
