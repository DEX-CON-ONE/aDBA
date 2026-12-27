<#
.SYNOPSIS
    aDBA signed notification sender (ADR-004 / ADR-007 / ADR-008 / ADR-010).

.DESCRIPTION
    The DUMB dispatcher end of the notification fabric. Runs as the 'aDBA - Notify' SQL Agent
    job step (or any scheduler). On each run it:

      1. Drains pending rows from adba.outbound_message (claimed atomically: pending->sending).
      2. For an APPROVAL row, MINTS a single-use, HMAC-signed, time-boxed magic-link token
         (Approve/Deny/Ack), writes ONLY the token HASH to adba.approval.token_hash, and
         substitutes the live URLs into the row's {{APPROVE_URL}} / {{DENY_URL}} / {{ACK_URL}}
         placeholders.
      3. Posts the rendered_payload to the channel:
            EMAIL   -> Microsoft 365 (Graph) when set up, otherwise SMTP (smtp4dev for the demo)
            TEAMS   -> Power Automate Workflows webhook (Adaptive Card)
            SLACK   -> incoming webhook (Block Kit)
            DISCORD -> incoming webhook (embed)
            PAGER   -> incoming webhook (events payload)
            ROLLUP  -> the central aDBA server: this server's summary, signed (ADR-003)
      4. Marks the row sent | failed (with retry/backoff) | skipped (no secret configured).

    Before draining, it runs adba.usp_close_stale_notifications: alerts that waited longer than
    adba.config 'notify_max_age_minutes' are closed and reported in one summary per channel, so
    a sender started after a long stop does not post the whole backlog.

    WHERE IT RUNS. On Windows the 'aDBA - Notify' Agent job runs it. SQL Server Agent on Linux
    and on Azure SQL Managed Instance cannot run a script from disk, so there run it from a
    scheduler, or keep it running with -LoopSeconds (container, systemd).

    SECRETS (ADR-010): SMTP host/port, each webhook URL, and the HMAC key are read from the
    LOCAL secret store ONLY (env / notify.secrets.json / DPAPI) via aDBANotifySecrets.psm1 —
    never from the DB or the repo. A channel whose secret is ABSENT is SKIPPED and logged, so
    missing Teams/Slack/Discord URLs never fail the run; Email works against smtp4dev.

    The DB connection uses Integrated Security by default (the Agent service / proxy account is
    the least-priv adba_reader+sender). For SQL authentication pass -SqlCredential, or set
    ADBA_NOTIFY_SQL_USER / ADBA_NOTIFY_SQL_PASS (or 'sql' in the secrets file).

.PARAMETER TrustServerCertificate
    Connect even when the server's certificate cannot be verified, for example a self-signed
    one. Connections are always encrypted, and the certificate is checked unless this is given
    or the server is this machine. Prefer installing a trusted certificate on the server.

.PARAMETER LoopSeconds
    Keep running and drain every this many seconds. 0 (default) = drain once and exit.

.PARAMETER TestMessage
    Send one test message to every configured channel, report each result, and exit. Exit code
    1 when a channel fails or none is configured. The queue is not touched.

.PARAMETER RollupOnly
    Send only this server's summary to the central server, and leave alerts in the queue. For a
    server whose alerts are delivered some other way, or not yet.

.NOTES
    Idempotent + durable: a row that fails is retried after 1, 2, 4 ... 60 minutes, up to
    -MaxRetries (about 4 hours by default); the magic-link token is minted ONCE per approval (re-sends reuse the hash row).
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,
    [string]$Database    = 'aDBA',
    [string]$ConfigPath,
    [System.Management.Automation.PSCredential]$SqlCredential,
    # Accept a certificate this machine cannot verify (self-signed test servers).
    [switch]$TrustServerCertificate,
    [int]$MaxItems   = 100,
    [int]$MaxRetries = 10,
    [ValidateRange(0, 3600)]
    [int]$LoopSeconds = 0,
    [switch]$TestMessage,
    [switch]$RollupOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'aDBANotifySecrets.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBAMagicLink.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBARollup.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBASql.psm1') -Force
Set-aDBACertificateTrust -TrustServerCertificate $TrustServerCertificate

if ([string]::IsNullOrWhiteSpace($SqlInstance)) {
    $SqlInstance = $env:COMPUTERNAME   # local default
}

$secrets = Get-aDBANotifySecrets -ConfigPath $ConfigPath
if (-not $SqlCredential -and $secrets.Sql.User) {
    $sqlPass = [System.Security.SecureString]::new()
    foreach ($ch in ([string]$secrets.Sql.Pass).ToCharArray()) { $sqlPass.AppendChar($ch) }
    $SqlCredential = [System.Management.Automation.PSCredential]::new([string]$secrets.Sql.User, $sqlPass)
}

# Connection string built ONCE. Default = Integrated Security (prod: the Agent proxy on the
# SQL host). -SqlCredential switches to SQL auth for off-host operation; the password is read
# inside this block only and is never echoed, logged, or passed on a command line.
$script:aDBAConnStr = Get-aDBAConnectionString -SqlInstance $SqlInstance -Database $Database -SqlCredential $SqlCredential -ApplicationName 'aDBA-notify'

# --- DB helpers (Integrated Security by default; -SqlCredential for SQL auth). -----------
function Invoke-aDBANonQuery {
    param([string]$Query, [hashtable]$Params)
    $conn = [System.Data.SqlClient.SqlConnection]::new($script:aDBAConnStr)
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand(); $cmd.CommandText = $Query
        if ($Params) { foreach ($k in $Params.Keys) { [void]$cmd.Parameters.AddWithValue($k, $Params[$k]) } }
        return $cmd.ExecuteNonQuery()
    }
    finally { $conn.Dispose() }
}

function Invoke-aDBAQuery {
    param([string]$Query, [hashtable]$Params)
    $conn = [System.Data.SqlClient.SqlConnection]::new($script:aDBAConnStr)
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand(); $cmd.CommandText = $Query
        if ($Params) { foreach ($k in $Params.Keys) { [void]$cmd.Parameters.AddWithValue($k, $Params[$k]) } }
        $adapter = [System.Data.SqlClient.SqlDataAdapter]::new($cmd)
        $dt = [System.Data.DataTable]::new(); [void]$adapter.Fill($dt)
        # Leading comma is load-bearing: returning a DataTable bare lets PowerShell ENUMERATE
        # it into DataRow[]/a single DataRow, and callers' .Rows accesses crash.
        return , $dt
    }
    finally { $conn.Dispose() }
}

# --- Email through Microsoft 365: an app sign-in, then one HTTPS call. ---------------------
$script:GraphToken = $null

function Get-GraphToken {
    $g = $secrets.Graph
    if ($script:GraphToken -and $script:GraphToken.Expires -gt [datetime]::UtcNow) { return $script:GraphToken.Value }
    if ([string]::IsNullOrWhiteSpace($g.ClientId) -or [string]::IsNullOrWhiteSpace($g.ClientSecret)) {
        throw "Microsoft 365 email needs tenantId, clientId and clientSecret in the local secret store ('graph')."
    }
    $reply = Invoke-RestMethod -Method Post -TimeoutSec 30 -ContentType 'application/x-www-form-urlencoded' `
        -Uri "$(([string]$g.LoginUrl).TrimEnd('/'))/$([uri]::EscapeDataString([string]$g.TenantId))/oauth2/v2.0/token" -Body @{
            grant_type = 'client_credentials'; client_id = $g.ClientId; client_secret = $g.ClientSecret
            scope = 'https://graph.microsoft.com/.default'
        }
    # Renewed five minutes early, so a token never runs out on the way.
    $script:GraphToken = @{ Value = [string]$reply.access_token; Expires = [datetime]::UtcNow.AddSeconds([int]$reply.expires_in - 300) }
    return $script:GraphToken.Value
}

function Send-GraphMail {
    param([string]$Subject, [string]$Html)
    $to = @(([string]$secrets.Smtp.To) -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ } |
        ForEach-Object { @{ emailAddress = @{ address = $_ } } })
    if ($to.Count -eq 0) { throw 'No address to send to: set smtp.to in the local secret store.' }
    $body = @{ message = @{ subject = $Subject; body = @{ contentType = 'HTML'; content = $Html }; toRecipients = $to }; saveToSentItems = $false } |
        ConvertTo-Json -Depth 6 -Compress
    $uri = "$(([string]$secrets.Graph.ApiUrl).TrimEnd('/'))/v1.0/users/$([uri]::EscapeDataString([string]$secrets.Smtp.From))/sendMail"
    # As bytes: Windows PowerShell would send a string as Latin-1.
    try {
        Invoke-RestMethod -Method Post -Uri $uri -TimeoutSec 30 -ContentType 'application/json; charset=utf-8' `
            -Headers @{ Authorization = "Bearer $(Get-GraphToken)" } -Body ([Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
    }
    catch { $script:GraphToken = $null; throw }   # the permission may just have been changed
}

# --- Channel posters. Each returns $true on success, throws on a hard failure. -----------
function Send-EmailRow {
    param([string]$Payload)
    if (-not (Test-aDBAEmailConfigured -Secrets $secrets)) {
        return @{ Status = 'skipped'; Error = 'Email is not configured in local secret store' }
    }
    $obj = $Payload | ConvertFrom-Json
    # Only this machine knows the address of the app, so reports arrive with a placeholder.
    $obj.html = ([string]$obj.html).Replace('{{APP_URL}}', ([string]$secrets.ApprovalBaseUrl).TrimEnd('/'))
    if (-not [string]::IsNullOrWhiteSpace($secrets.Graph.TenantId)) { Send-GraphMail -Subject $obj.subject -Html $obj.html; return @{ Status = 'sent'; Error = $null } }
    $mail = [System.Net.Mail.MailMessage]::new()
    $mail.From = [System.Net.Mail.MailAddress]::new($secrets.Smtp.From)
    $mail.To.Add(([string]$secrets.Smtp.To).Replace(';', ','))
    $mail.Subject = $obj.subject
    $mail.Body = $obj.html
    $mail.IsBodyHtml = $true
    $smtp = [System.Net.Mail.SmtpClient]::new($secrets.Smtp.Host, $secrets.Smtp.Port)
    $smtp.EnableSsl = [bool]$secrets.Smtp.UseSsl
    $smtp.Timeout = 30000
    if (-not [string]::IsNullOrWhiteSpace($secrets.Smtp.User)) {
        $smtp.Credentials = [System.Net.NetworkCredential]::new($secrets.Smtp.User, $secrets.Smtp.Pass)
    }
    try { $smtp.Send($mail); return @{ Status = 'sent'; Error = $null } }
    finally { $smtp.Dispose(); $mail.Dispose() }
}

function Send-WebhookRow {
    param([string]$Channel, [string]$Payload)
    $url = Get-aDBAChannelWebhook -Secrets $secrets -Channel $Channel
    if ([string]::IsNullOrWhiteSpace($url)) {
        return @{ Status = 'skipped'; Error = "$Channel webhook not configured in local secret store" }
    }
    Invoke-RestMethod -Uri $url -Method Post -ContentType 'application/json' -Body $Payload -TimeoutSec 30 | Out-Null
    return @{ Status = 'sent'; Error = $null }
}

# --- Magic-link substitution for an APPROVAL row. Rotates the token on every (re)send for a
# --- still-pending approval and overwrites the stored hash; writes only the hash, never the token.
function Resolve-MagicLinks {
    param([long]$ApprovalId, [string]$Payload)
    if ($Payload -notmatch '\{\{(APPROVE|DENY|ACK)_URL\}\}') { return $Payload }  # nothing to mint

    # Without a token the buttons open the approval page. It must be a real URL: Slack and Teams
    # reject a message whose button holds anything else.
    $noLink = [string]$secrets.ApprovalBaseUrl

    if ([string]::IsNullOrWhiteSpace($secrets.HmacSigningKey)) {
        # Deliver the request anyway: it must not go unseen because one-click links are not set up.
        Write-Warning "  Approval $ApprovalId is sent without one-click links: no HMAC signing key in the local secret store."
        return $Payload.Replace('{{APPROVE_URL}}', $noLink).Replace('{{DENY_URL}}', $noLink).Replace('{{ACK_URL}}', $noLink)
    }

    # Only (re)arm a STILL-PENDING approval. A decided / consumed / expired / rejected approval is
    # never re-armed -- its buttons open the approval page so we don't emit a dead or misleading link.
    $appr = Invoke-aDBAQuery -Query 'SELECT status FROM adba.approval WHERE approval_id = @id' `
        -Params @{ '@id' = $ApprovalId }
    $isPending = ($appr.Rows.Count -gt 0) -and ([string]$appr.Rows[0]['status'] -eq 'pending')
    if (-not $isPending) {
        return $Payload.Replace('{{APPROVE_URL}}', $noLink).Replace('{{DENY_URL}}', $noLink).Replace('{{ACK_URL}}', $noLink)
    }

    # ROTATE on every (re)send: mint a fresh token and overwrite the stored hash unconditionally so
    # the embedded token always hashes to adba.approval.token_hash. The raw token is unrecoverable
    # by design (only the hash is stored), so a prior hash could never match a re-sent link -- hence
    # rotation rather than reuse keeps retries/re-sends live. Token never reaches the DB.
    # ONE mint per approval per DRAIN RUN: later channel rows for the same approval reuse the
    # SAME links. Without this, each channel row re-mints and ROTATES the stored hash, so the
    # row processed last silently invalidates every link already delivered by earlier rows
    # (found live: a skipped, unconfigured TEAMS row killed the link the EMAIL had delivered).
    # Rotation across separate runs (a genuine re-send) is preserved -- the cache is per-run.
    if ($script:MintCache.ContainsKey($ApprovalId)) {
        $u = $script:MintCache[$ApprovalId]
        return $Payload.Replace('{{APPROVE_URL}}', $u.A).Replace('{{DENY_URL}}', $u.D).Replace('{{ACK_URL}}', $u.K)
    }
    $minted = New-aDBAMagicLinkToken -ApprovalId $ApprovalId -SigningKey $secrets.HmacSigningKey `
        -TtlMinutes $secrets.TokenTtlMinutes
    $hashBytes = [byte[]](Get-TokenHashBytes -Token $minted.Token)
    Invoke-aDBANonQuery -Query @'
UPDATE adba.approval SET token_hash = @h, expires_utc = @e
WHERE approval_id = @id AND status = N'pending'
'@ -Params @{ '@h' = $hashBytes; '@e' = $minted.ExpiresUtc; '@id' = $ApprovalId } | Out-Null

    $base = $secrets.ApprovalBaseUrl.TrimEnd('/')
    $approve = "$base/decide?d=approve&t=$($minted.Token)"
    $deny    = "$base/decide?d=deny&t=$($minted.Token)"
    $ack     = "$base/decide?d=ack&t=$($minted.Token)"

    # Literal (ordinal) replacement for all three placeholders -- consistent, and immune to any
    # regex/$-substitution surprises regardless of token contents.
    $script:MintCache[$ApprovalId] = @{ A = $approve; D = $deny; K = $ack }
    return $Payload.Replace('{{APPROVE_URL}}', $approve).Replace('{{DENY_URL}}', $deny).Replace('{{ACK_URL}}', $ack)
}

$script:MintCache = @{}

function Send-aDBATestMessage {
    # One message per configured channel, straight from here: proves host, port, credentials and URL.
    $subject = "[Test] aDBA notifications from $SqlInstance"
    $body = "This is a test message from aDBA. If you can read it, this channel works."
    $ok = 0; $bad = 0
    foreach ($channel in 'EMAIL', 'TEAMS', 'SLACK', 'DISCORD', 'PAGER') {
        $configured = if ($channel -eq 'EMAIL') { if (Test-aDBAEmailConfigured -Secrets $secrets) { 'yes' } } else { Get-aDBAChannelWebhook -Secrets $secrets -Channel $channel }
        if ([string]::IsNullOrWhiteSpace($configured)) { Write-Host "  [skip] $channel - not configured"; continue }
        try {
            $payload = [string](Invoke-aDBAQuery -Query @'
SELECT rendered_payload FROM adba.ufn_render_channel_payload(@c, N'Info', @s, @b, NULL, NULL, NULL, N'aDBA|TEST')
'@ -Params @{ '@c' = $channel; '@s' = $subject; '@b' = $body }).Rows[0]['rendered_payload']
            if ($channel -eq 'EMAIL') { Send-EmailRow -Payload $payload | Out-Null }
            else { Send-WebhookRow -Channel $channel -Payload $payload | Out-Null }
            $ok++; Write-Host "  [sent] $channel"
        }
        catch { $bad++; Write-Warning "  [fail] $channel - $($_.Exception.Message)" }
    }
    Write-Host "aDBA test message: sent=$ok failed=$bad"
    return ($bad -eq 0 -and $ok -gt 0)
}

# --- Drain loop --------------------------------------------------------------------------
# Atomically claim a batch of pending rows (pending -> sending), oldest first, skipping
# ROLLUP (sent by Invoke-aDBARollupDrain), rows past the retry ceiling and rows waiting for their next try.
# Most severe first, so a page never waits behind a batch of warnings.
$claim = @"
;WITH nxt AS (
    SELECT TOP (@max) * FROM adba.outbound_message WITH (READPAST, UPDLOCK, ROWLOCK)
    -- digest_batch rows carry NO rendered_payload until adba.usp_build_digest rolls them up
    -- into a rendered digest row; claiming them here just burns retries on 'no payload'.
    WHERE exec_status = N'pending' AND channel <> N'ROLLUP' AND digest_batch IS NULL
      AND retry_count < @maxretry
      AND (next_attempt_utc IS NULL OR next_attempt_utc <= SYSUTCDATETIME())
    ORDER BY CASE escalation_tier WHEN N'Emergency' THEN 1 WHEN N'Critical' THEN 2 WHEN N'Warning' THEN 3 ELSE 4 END,
             created_utc ASC )
UPDATE nxt SET exec_status = N'sending', claimed_utc = SYSUTCDATETIME()
OUTPUT inserted.outbound_id, inserted.channel, inserted.approval_id, inserted.rendered_payload;
"@

function Send-RollupRow {
    param([string]$Payload)
    $r = $secrets.Rollup
    if ([string]::IsNullOrWhiteSpace($r.Url) -or [string]::IsNullOrWhiteSpace($r.KeyId) -or [string]::IsNullOrWhiteSpace($r.Key)) {
        return @{ Status = 'skipped'; Error = "The central server is not set up in the local secret store ('rollup': url, keyId, key)." }
    }
    if (-not (Test-aDBARollupUrl -Url $r.Url -AllowHttp $r.AllowHttp)) { throw 'The central server address must start with https://.' }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    # HttpClient, because its deadline covers the reply too. Invoke-WebRequest waits for ever on a
    # server that starts to answer and stops, and this server's own alerts are sent after this.
    Add-Type -AssemblyName System.Net.Http
    $handler = [System.Net.Http.HttpClientHandler]::new(); $handler.AllowAutoRedirect = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [timespan]::FromSeconds(15)
    $client.MaxResponseContentBufferSize = 64KB
    $request = [System.Net.Http.HttpRequestMessage]::new('POST', [uri]$r.Url)
    try {
        $request.Content = [System.Net.Http.StringContent]::new($Payload, [Text.Encoding]::UTF8, 'application/json')
        [void]$request.Headers.TryAddWithoutValidation('X-aDBA-Key-Id', [string]$r.KeyId)
        [void]$request.Headers.TryAddWithoutValidation('X-aDBA-Timestamp', [string]$now)
        [void]$request.Headers.TryAddWithoutValidation('X-aDBA-Signature', (Get-aDBARollupSignature -KeyId $r.KeyId -Timestamp $now -Body $Payload -Key $r.Key))
        try { $response = $client.SendAsync($request).GetAwaiter().GetResult() }
        catch [System.OperationCanceledException] { throw 'The central server did not answer within 15 seconds.' }
        $status = [int]$response.StatusCode
        $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    }
    finally { $request.Dispose(); $client.Dispose() }
    $reply = $null
    try { $reply = $text | ConvertFrom-Json } catch { Write-Verbose 'The reply is not JSON.' }
    $detail = if ($reply -and $reply.PSObject.Properties['detail']) { [string]$reply.detail } else { '' }
    # Only the receiver's own answer counts: a login page or proxy in the way can also say 200.
    $result = if ($reply -and $reply.PSObject.Properties['result']) { [string]$reply.result } else { '' }
    if ($result -notin 'accepted', 'duplicate', 'pending_approval') { throw "The central server answered $status. $detail".Trim() }
    return @{ Status = 'sent'; Error = $null; Note = $detail }
}

function Invoke-aDBARollupDrain {
    # At most one summary is waiting (adba.usp_rollup_emit replaces unsent ones), and it goes before
    # the alerts: a slow mail server must not make this server look dead.
    $rows = Invoke-aDBAQuery -Query @'
UPDATE TOP (1) adba.outbound_message WITH (READPAST, UPDLOCK, ROWLOCK)
   SET exec_status = N'sending', claimed_utc = SYSUTCDATETIME()
OUTPUT inserted.outbound_id, inserted.rendered_payload
 WHERE channel = N'ROLLUP' AND exec_status = N'pending' AND dedup_key LIKE N'%|ROLLUP|SUMMARY'
   AND (next_attempt_utc IS NULL OR next_attempt_utc <= SYSUTCDATETIME())
'@
    foreach ($row in $rows.Rows) {
        $id = [long]$row['outbound_id']
        try { $result = Send-RollupRow -Payload ([string]$row['rendered_payload']) }
        catch { $result = @{ Status = 'pending'; Error = $_.Exception.Message } }
        Invoke-aDBANonQuery -Query @'
UPDATE adba.outbound_message
   SET exec_status = @s, last_error = @e, sent_utc = CASE WHEN @s = N'sent' THEN SYSUTCDATETIME() END,
       retry_count += CASE WHEN @s = N'pending' THEN 1 ELSE 0 END,
       next_attempt_utc = CASE WHEN @s = N'pending' THEN DATEADD(MINUTE, 1, SYSUTCDATETIME()) END
 WHERE outbound_id = @id
'@ -Params @{ '@id' = $id; '@s' = $result.Status; '@e' = $(if ($result.Error) { $result.Error } else { [System.DBNull]::Value }) } | Out-Null
        if ($result.Status -eq 'sent') { Write-Host "  [sent] #$id summary to the central server. $($result.Note)" }
        elseif ($result.Status -eq 'skipped') { Write-Host "  [skip] #$id summary - $($result.Error)" }
        else { Write-Warning "  [fail] #$id summary - $($result.Error)" }
    }
}

function Invoke-aDBASenderRun {
    param([int]$BatchSize, [int]$RetryLimit, [bool]$SummaryOnly)
    # A failure on the way to the central server never holds back this server's own alerts.
    try { Invoke-aDBARollupDrain }
    catch { if ($SummaryOnly) { throw }; Write-Warning "aDBA summary: $($_.Exception.Message)" }
    if (-not $SummaryOnly) { Invoke-aDBADrain -BatchSize $BatchSize -RetryLimit $RetryLimit }
}

function Invoke-aDBADrain {
    param([int]$BatchSize, [int]$RetryLimit)
    $script:MintCache = @{}
    Write-Host "aDBA Notify sender: draining adba.outbound_message on $SqlInstance/$Database"
    Invoke-aDBANonQuery -Query @'
EXEC adba.usp_close_stale_notifications;
EXEC adba.usp_notify_sender_heartbeat;
'@ | Out-Null

    $rows = Invoke-aDBAQuery -Query $claim -Params @{ '@max' = $BatchSize; '@maxretry' = $RetryLimit }

    $sent = 0; $skipped = 0; $failed = 0
    foreach ($row in $rows.Rows) {
        $id       = [long]$row['outbound_id']
        $channel  = [string]$row['channel']
        $payload  = if ($row['rendered_payload'] -is [System.DBNull]) { $null } else { [string]$row['rendered_payload'] }
        $approval = if ($row['approval_id'] -is [System.DBNull]) { $null } else { [long]$row['approval_id'] }

        try {
            if ([string]::IsNullOrWhiteSpace($payload)) {
                throw "outbound row $id has no rendered_payload"
            }
            # PRE-MINT skip: an unconfigured channel must never reach Resolve-MagicLinks -- minting
            # for a row that cannot post would rotate the approval token for nothing.
            $chanU = $channel.ToUpperInvariant()
            $notConfigured = switch ($chanU) {
                'EMAIL' { -not (Test-aDBAEmailConfigured -Secrets $secrets) }
                default { [string]::IsNullOrWhiteSpace((Get-aDBAChannelWebhook -Secrets $secrets -Channel $chanU)) }
            }
            if ($notConfigured) {
                Invoke-aDBANonQuery -Query 'UPDATE adba.outbound_message SET exec_status=N''skipped'', last_error=@e WHERE outbound_id=@id' -Params @{ '@id' = $id; '@e' = "$chanU not configured in local secret store (pre-mint skip)" } | Out-Null
                $skipped++
                Write-Host "  [skip] #$id $channel - not configured (no mint)"
                continue
            }
            if ($null -ne $approval) {
                $payload = Resolve-MagicLinks -ApprovalId $approval -Payload $payload
            }

            $result = switch ($channel.ToUpperInvariant()) {
                'EMAIL'   { Send-EmailRow   -Payload $payload }
                'PAGER'   { Send-WebhookRow -Channel $channel -Payload $payload }
                'TEAMS'   { Send-WebhookRow -Channel $channel -Payload $payload }
                'SLACK'   { Send-WebhookRow -Channel $channel -Payload $payload }
                'DISCORD' { Send-WebhookRow -Channel $channel -Payload $payload }
                default   { @{ Status = 'skipped'; Error = "channel $channel not handled by sender" } }
            }

            if ($result.Status -eq 'sent') {
                Invoke-aDBANonQuery -Query 'UPDATE adba.outbound_message SET exec_status=N''sent'', sent_utc=SYSUTCDATETIME() WHERE outbound_id=@id' -Params @{ '@id' = $id } | Out-Null
                $sent++
                Write-Host "  [sent] #$id $channel"
            }
            elseif ($result.Status -eq 'skipped') {
                Invoke-aDBANonQuery -Query 'UPDATE adba.outbound_message SET exec_status=N''skipped'', last_error=@e WHERE outbound_id=@id' -Params @{ '@id' = $id; '@e' = $result.Error } | Out-Null
                $skipped++
                Write-Host "  [skip] #$id $channel — $($result.Error)"
            }
        }
        catch {
            # Durable retry: increment retry_count; back to pending unless ceiling reached.
            $msg = $_.Exception.Message
            Invoke-aDBANonQuery -Query @'
UPDATE adba.outbound_message
   SET retry_count = retry_count + 1,
       last_error  = @e,
       next_attempt_utc = DATEADD(MINUTE, CASE WHEN retry_count >= 6 THEN 60 ELSE POWER(2, retry_count) END, SYSUTCDATETIME()),
       exec_status = CASE WHEN retry_count + 1 >= @maxretry THEN N'failed' ELSE N'pending' END
 WHERE outbound_id = @id
'@ -Params @{ '@id' = $id; '@e' = $msg; '@maxretry' = $RetryLimit } | Out-Null
            $failed++
            Write-Warning "  [fail] #$id $channel — $msg"
        }
    }

    Write-Host "aDBA Notify sender: sent=$sent skipped=$skipped failed=$failed (claimed=$($rows.Rows.Count))"
}

if ($TestMessage) {
    if (Send-aDBATestMessage) { exit 0 } else { exit 1 }
}

if ($LoopSeconds -eq 0) {
    Invoke-aDBASenderRun -BatchSize $MaxItems -RetryLimit $MaxRetries -SummaryOnly $RollupOnly
}
else {
    while ($true) {
        # A restarting server or a network fault must not end the loop.
        try { Invoke-aDBASenderRun -BatchSize $MaxItems -RetryLimit $MaxRetries -SummaryOnly $RollupOnly }
        catch { Write-Warning "aDBA Notify sender: $($_.Exception.Message)" }
        Start-Sleep -Seconds $LoopSeconds
    }
}
