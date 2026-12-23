<#
.SYNOPSIS
    Receives the summaries that servers send to the central aDBA server (ADR-003).

.DESCRIPTION
    A small HTTP listener that does one thing. For each POST /rollup it:
      1. checks the signature with that server's own key, and that it was sent in the last 5 minutes;
      2. hands the summary to adba.usp_rollup_receive, which decides whether that key may speak for
         that server and stores it.
    Anything else gets 404, except GET /healthz.

    It opens no connection to the servers that report, and they need no open port. Its SQL login
    needs only the database role adba_rollup_receiver, which can read nothing.

    HTTPS. Servers refuse to post over plain HTTP, except to the same machine. Either give Windows a
    certificate for the port and use an https:// prefix, or keep the default prefix and put a proxy
    that has a certificate in front. See docs/central-view.md.

    Keep it running: a Scheduled Task at start-up on Windows, systemd or a container on Linux. It
    reports that it is alive every minute, and the central server alerts when that stops.

.PARAMETER Prefix
    Address to listen on. Default http://localhost:8620/ (this machine only).

.PARAMETER SqlInstance
    The central SQL Server. Defaults to $env:ADBA_SQL_INSTANCE, then this computer.

.PARAMETER SqlCredential
    SQL login. Without it, ADBA_ROLLUP_SQL_USER / ADBA_ROLLUP_SQL_PASS are used when set, else
    Windows sign-in.

.PARAMETER TrustServerCertificate
    Accept a SQL Server certificate that this machine cannot verify (self-signed test servers).

.PARAMETER KeyFile
    The keys, written by Set-aDBAFleetServer.ps1. Read again when it changes; no restart needed.

.EXAMPLE
    ./scripts/Start-aDBARollupReceiver.ps1 -SqlInstance CENTRAL01
#>
[CmdletBinding()]
param(
    [string]$Prefix = 'http://localhost:8620/',
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,
    [string]$Database = 'aDBA',
    [System.Management.Automation.PSCredential]$SqlCredential,
    [switch]$TrustServerCertificate,
    [string]$KeyFile = (Join-Path $PSScriptRoot 'rollup.keys.json')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$maxBytes = 512KB

Import-Module (Join-Path $PSScriptRoot 'aDBASql.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBARollup.psm1') -Force
Set-aDBACertificateTrust -TrustServerCertificate $TrustServerCertificate

if ([string]::IsNullOrWhiteSpace($SqlInstance)) { $SqlInstance = [Environment]::MachineName }
if (-not $SqlCredential -and $env:ADBA_ROLLUP_SQL_USER) {
    $sqlPass = [System.Security.SecureString]::new()
    foreach ($ch in ([string]$env:ADBA_ROLLUP_SQL_PASS).ToCharArray()) { $sqlPass.AppendChar($ch) }
    $SqlCredential = [System.Management.Automation.PSCredential]::new($env:ADBA_ROLLUP_SQL_USER, $sqlPass)
}
$sql = @{ SqlInstance = $SqlInstance; Database = $Database }
if ($SqlCredential) { $sql.SqlCredential = $SqlCredential }

$script:Keys = @{}
$script:KeyFileTime = $null
function Update-KeyList {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Refreshes an in-memory copy.')]
    param([string]$Path)
    $time = if (Test-Path -LiteralPath $Path) { (Get-Item -LiteralPath $Path).LastWriteTimeUtc } else { [datetime]::MinValue }
    if ($time -eq $script:KeyFileTime) { return }
    try {
        $script:Keys = Read-aDBARollupKeyFile -Path $Path
        $script:KeyFileTime = $time
        Write-Host "Keys loaded: $($script:Keys.get_Count())"
    }
    catch {
        # A key that was just removed must not go on working, so no key works until the file is readable.
        if ($script:Keys.get_Count() -gt 0 -or $null -eq $script:KeyFileTime) { Write-Warning "Refusing every summary: $Path could not be read ($($_.Exception.Message)). This account needs read access to it." }
        $script:Keys = @{}
        $script:KeyFileTime = [datetime]::MaxValue
    }
}

function Write-Reply {
    <# Answers. -Abort also drops the connection, for a request whose body was not read. #>
    [CmdletBinding()]
    param([System.Net.HttpListenerResponse]$Response, [int]$Status, [string]$Result, [string]$Detail, [switch]$Abort)
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Compress -InputObject ([ordered]@{ result = $Result; detail = $Detail })))
    $Response.StatusCode = $Status
    $Response.ContentType = 'application/json; charset=utf-8'
    $Response.ContentLength64 = $bytes.Length
    if ($Abort) { $Response.KeepAlive = $false }
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    if ($Abort) { $Response.OutputStream.Flush(); $Response.Abort() } else { $Response.OutputStream.Close() }
}

function Start-Request {
    <# Answers what needs no body. Returns the body being read for a summary that may be genuine, else nothing. #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Handles one network request.')]
    param([System.Net.HttpListenerContext]$Context)
    $req = $Context.Request; $res = $Context.Response
    $path = $req.Url.AbsolutePath
    if ($path -eq '/healthz' -and $req.HttpMethod -eq 'GET') {
        if ([datetime]::UtcNow - $script:DatabaseSeen -lt [timespan]::FromMinutes(3)) { Write-Reply $res 200 'ok' '' -Abort:$req.HasEntityBody }
        else { Write-Reply $res 503 'unavailable' 'The central database is not available.' -Abort:$req.HasEntityBody }
        return
    }
    if ($path -ne '/rollup' -or $req.HttpMethod -ne 'POST') { Write-Reply $res 404 'not_found' '' -Abort:$req.HasEntityBody; return }
    if ($req.ContentLength64 -le 0) { Write-Reply $res 411 'rejected_payload' 'Content-Length is required.' -Abort; return }
    # Without a known key name and a signature nothing is read, so a stranger cannot tie this up.
    $keyId = $req.Headers['X-aDBA-Key-Id']
    if (-not $keyId -or -not $script:Keys.ContainsKey($keyId) -or [string]$req.Headers['X-aDBA-Signature'] -notmatch '^sha256=[0-9a-f]{64}$') {
        Write-Warning "Refused a request from $($req.RemoteEndPoint.Address): no known key or no signature."
        Write-Reply $res 401 'rejected_signature' 'The key or signature is not valid.' -Abort
        return
    }
    if ($req.ContentLength64 -gt $maxBytes) { Write-Reply $res 413 'rejected_payload' 'The summary is too large.' -Abort; return }
    $body = [System.IO.MemoryStream]::new()
    return [pscustomobject]@{ Context = $Context; Body = $body; Task = $req.InputStream.CopyToAsync($body); Deadline = [datetime]::UtcNow.AddSeconds(10) }
}

function Complete-Request {
    <# Checks and stores a summary whose body has arrived. #>
    [CmdletBinding()]
    param([pscustomobject]$Read)
    $req = $Read.Context.Request; $res = $Read.Context.Response
    $body = $null
    if ($Read.Task.Status -eq 'RanToCompletion' -and $Read.Body.Length -eq $req.ContentLength64) {
        try { $body = [System.Text.UTF8Encoding]::new($false, $true).GetString($Read.Body.ToArray()) } catch { Write-Verbose 'Not UTF-8.' }
    }
    if (-not $body) { Write-Reply $res 400 'rejected_payload' 'The body could not be read.' -Abort; return }

    $keyId = $req.Headers['X-aDBA-Key-Id']
    $check = Test-aDBARollupSignature -KeyId $keyId -Timestamp $req.Headers['X-aDBA-Timestamp'] -Signature $req.Headers['X-aDBA-Signature'] -Body $body -Keys $script:Keys
    if ($check -eq 'invalid') {
        Write-Warning "Refused a request from $($req.RemoteEndPoint.Address): the signature does not match."
        Write-Reply $res 401 'rejected_signature' 'The key or signature is not valid.'
        return
    }
    if ($check -eq 'clock') {
        Write-Warning "Refused key '$keyId': its clock differs from this server's by more than 5 minutes."
        Write-Reply $res 401 'rejected_clock' 'The clocks of the two servers differ by more than 5 minutes.'
        return
    }

    $row = Invoke-aDBASqlQuery @sql -QueryTimeoutSeconds 30 -SqlParameters @{ k = $keyId; p = $body } -Query @'
DECLARE @r NVARCHAR (24), @d NVARCHAR (400);
EXEC adba.usp_rollup_receive @key_id = @k, @payload = @p, @result = @r OUTPUT, @detail = @d OUTPUT;
SELECT result = @r, detail = @d;
'@
    $status = switch ($row.result) { 'accepted' { 200 } 'duplicate' { 200 } 'pending_approval' { 202 } 'rejected_identity' { 403 } default { 400 } }
    if ($row.result -ne 'accepted') { Write-Warning "Key '$keyId': $($row.result). $($row.detail)" }
    Write-Reply $res $status $row.result ([string]$row.detail)
}

$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add($Prefix)
$listener.Start()
Write-Host "aDBA summary receiver listening on $Prefix for $SqlInstance/$Database (Ctrl-C to stop)"

$script:DatabaseSeen = [datetime]::MinValue
$nextHeartbeat = [datetime]::MinValue
$pending = $null
$reading = [System.Collections.Generic.List[object]]::new()   # requests whose body is still arriving
$maxReading = 32

function Invoke-Safely {
    <# Runs one step of a request. A failure is answered and logged, and never stops the receiver. #>
    [CmdletBinding()]
    param([scriptblock]$Step, [System.Net.HttpListenerContext]$Context)
    try { & $Step }
    catch {
        Write-Warning "Request failed: $($_.Exception.Message)"
        # The sender keeps its summary and tries again. Details stay in this log.
        try { Write-Reply $Context.Response 503 'unavailable' 'The central server cannot store summaries at the moment.' -Abort }
        catch { $Context.Response.Abort() }
    }
}

try {
    while ($listener.IsListening) {
        if ([datetime]::UtcNow -ge $nextHeartbeat) {
            $nextHeartbeat = [datetime]::UtcNow.AddSeconds(60)
            try { [void](Invoke-aDBASqlNonQuery @sql -QueryTimeoutSeconds 15 -Query 'EXEC adba.usp_rollup_receiver_heartbeat;'); $script:DatabaseSeen = [datetime]::UtcNow }
            catch { Write-Warning "The central database is not available: $($_.Exception.Message)" }
        }
        Update-KeyList -Path $KeyFile
        if ($null -eq $pending) { $pending = $listener.GetContextAsync() }
        $tasks = [System.Threading.Tasks.Task[]](@($pending) + @($reading | ForEach-Object { $_.Task }))
        [void][System.Threading.Tasks.Task]::WaitAny($tasks, 1000)

        # Bodies arrive side by side, so a slow client holds up nobody else.
        foreach ($read in $reading.ToArray()) {
            if ($read.Task.IsCompleted) {
                [void]$reading.Remove($read)
                Invoke-Safely -Context $read.Context -Step { Complete-Request -Read $read }
            }
            elseif ([datetime]::UtcNow -ge $read.Deadline) {
                [void]$reading.Remove($read)
                $read.Context.Response.Abort()
            }
        }
        if ($pending.IsCompleted) {
            $context = $pending.Result
            $pending = $null
            $new = Invoke-Safely -Context $context -Step { Start-Request -Context $context }
            if ($new) {
                if ($reading.Count -ge $maxReading) { $reading[0].Context.Response.Abort(); $reading.RemoveAt(0) }
                $reading.Add($new)
            }
        }
    }
}
finally { $listener.Close() }
