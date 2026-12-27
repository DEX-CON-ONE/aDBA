<#
.SYNOPSIS
    aDBA minimal magic-link approval endpoint (ADR-008 / ADR-010).

.DESCRIPTION
    A small HTTP listener that lets a person decide an APPROVAL-tier fix, in two ways:

      * Emailed links (/decide?d=approve|deny|ack&t=<token>). The link is the credential:
        a signed, single-use, time-limited token. GET shows what will happen and decides
        nothing, because mail scanners open links; the button on that page POSTs the decision.
      * The approvals page (/approvals), for named approvers who sign in. Add them with
        Set-aDBAApprover.ps1; until there is one, nobody can sign in. It lists everything
        pending, asks for confirmation, and records the decision as approver:<name>.

    Both end in adba.usp_approval_decide, which enforces single use and expiry and queues an
    approved fix. An approved fix that needs a maintenance window waits for one.

    SECURITY:
      * The database only ever sees SHA2_256(token). No token, hash, key, password or session
        id is written to a page or the log.
      * The approvals page mints a token in memory at the moment of confirmation, so there is
        one decision path. If the process dies between writing the hash and deciding, the
        request stays pending and can be decided again.
      * Sign-in, session and lockout rules: aDBAApproverAuth.psm1. Forms carry a single-use
        nonce tied to the session, and the session cookie is HttpOnly and SameSite=Lax.
      * Put a reverse proxy with TLS in front before anyone reaches this from another machine,
        and set approval.baseUrl to the https address: the cookie is then marked Secure.
        A warning is printed when the listener is reachable from elsewhere without https.
      * The signing key comes from the local secret store (env / notify.secrets.json).

    Run as a Windows Service / Scheduled Task (see docs/notification-fabric-impl.md). Stop
    with Ctrl-C / service stop.
#>
[CmdletBinding()]
# $Database / $SqlInstance are consumed inside the nested Invoke-DecideProc helper via the
# connection string; $DashboardTokenTtlMinutes is consumed inside the nested
# Invoke-aDBADashboardDecision helper. PSReviewUnusedParameter does not follow
# nested-function closures, so these suppressions are correct (the parameters ARE used).
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Database')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'DashboardTokenTtlMinutes')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'ReportUrl')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'ClientAddressHeader')]
param(
    [string]$Prefix      = 'http://localhost:8615/',
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,
    [string]$Database    = 'aDBA',
    [string]$ConfigPath,
    [System.Management.Automation.PSCredential]$SqlCredential,

    # Accept a certificate this machine cannot verify (self-signed test servers).
    [switch]$TrustServerCertificate,

    # Approver accounts. Default: ADBA_APPROVERS_PATH, else approvers.json beside this script.
    [string]$ApproverPath,

    # Behind a reverse proxy: the header in which the proxy adds the visitor's address, normally
    # X-Forwarded-For. Failed sign-ins then lock that address and not everybody. Leave it out when
    # there is no proxy, because a visitor could then send any address.
    [string]$ClientAddressHeader,

    # Optional: absolute URL of this instance's health report (the fleet dashboard
    # <slug>.html) -- rendered as the per-approval "Evidence / full report" link on the
    # /approvals list page. Omit to render no link.
    [string]$ReportUrl,

    # Ephemeral mint-on-POST TTL for the dashboard decide flow (minutes). Deliberately
    # short: the token exists only for the instant between minting and the immediate
    # adba.usp_approval_decide call, then it is discarded. NOT the same TTL as emailed
    # links (Send-aDBANotifications.ps1's TokenTtlMinutes secret), which are unaffected.
    [int]$DashboardTokenTtlMinutes = 2
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'aDBANotifySecrets.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBAMagicLink.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBAApprovalPortal.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBAApproverAuth.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBASql.psm1') -Force
Set-aDBACertificateTrust -TrustServerCertificate $TrustServerCertificate

if ([string]::IsNullOrWhiteSpace($SqlInstance)) { $SqlInstance = $env:COMPUTERNAME }

$secrets = Get-aDBANotifySecrets -ConfigPath $ConfigPath
if ([string]::IsNullOrWhiteSpace($secrets.HmacSigningKey)) {
    throw "Approval endpoint cannot start: HMAC signing key absent from the local secret store."
}

$script:aDBAConnStr = Get-aDBAConnectionString -SqlInstance $SqlInstance -Database $Database `
    -SqlCredential $SqlCredential -ApplicationName 'aDBA-approve'
$approverFile = Get-aDBAApproverPath -Path $ApproverPath
$baseUrlIsHttps = ([string]$secrets.ApprovalBaseUrl) -match '^(?i)https://'

function Invoke-DecideProc {
    param([byte[]]$TokenHash, [string]$Decision, [string]$Approver = 'magic-link')
    $conn = [System.Data.SqlClient.SqlConnection]::new($script:aDBAConnStr)
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = 'adba.usp_approval_decide'
        $cmd.CommandType = [System.Data.CommandType]::StoredProcedure
        [void]$cmd.Parameters.AddWithValue('@token_hash', $TokenHash)
        [void]$cmd.Parameters.AddWithValue('@decision', $Decision)
        [void]$cmd.Parameters.AddWithValue('@approver', $Approver)
        $pResult = $cmd.Parameters.Add('@result', [System.Data.SqlDbType]::NVarChar, 24); $pResult.Direction = 'Output'
        $pAid    = $cmd.Parameters.Add('@approval_id', [System.Data.SqlDbType]::BigInt);  $pAid.Direction = 'Output'
        $pWaits  = $cmd.Parameters.Add('@waits_for_window', [System.Data.SqlDbType]::Bit); $pWaits.Direction = 'Output'
        $pNext   = $cmd.Parameters.Add('@next_window_utc', [System.Data.SqlDbType]::DateTime2); $pNext.Direction = 'Output'
        [void]$cmd.ExecuteNonQuery()
        return [pscustomobject]@{ Result = [string]$pResult.Value; MustWait = $pWaits.Value; NextWindowUtc = $pNext.Value }
    }
    finally { $conn.Dispose() }
}

# Decides from the approvals page: mint a token, store its hash under the same pending-only
# guard the sender uses, then call the one decide procedure. If someone else decided first the
# guard matches no row and nothing is overwritten. There is no acknowledge here: an ack leaves
# the approval pending, so rotating the hash would break an emailed link that still works.
function Invoke-aDBADashboardDecision {
    param(
        [Parameter(Mandatory = $true)][long]$ApprovalId,
        [Parameter(Mandatory = $true)][ValidateSet('approve', 'deny')][string]$Decision,
        [Parameter(Mandatory = $true)][string]$Approver
    )

    $minted = New-aDBAMagicLinkToken -ApprovalId $ApprovalId -SigningKey $secrets.HmacSigningKey -TtlMinutes $DashboardTokenTtlMinutes
    $hashBytes = [byte[]](Get-TokenHashBytes -Token $minted.Token)

    $rowsAffected = Invoke-aDBASqlNonQueryLocal `
        -Query "UPDATE adba.approval SET token_hash = @h, expires_utc = @e WHERE approval_id = @id AND status = N'pending' AND expires_utc > SYSUTCDATETIME()" `
        -Params @{ h = $hashBytes; e = $minted.ExpiresUtc; id = $ApprovalId }

    if ($rowsAffected -eq 0) {
        # Pending-guard tripped: someone else decided it between our re-read and this
        # write. Do NOT call the proc -- no hash was overwritten, nothing to undo.
        return [pscustomobject]@{ Result = 'already_decided'; MustWait = $null; NextWindowUtc = $null }
    }

    return Invoke-DecideProc -TokenHash $hashBytes -Decision $Decision -Approver "approver:$Approver"
}

function Invoke-aDBASqlNonQueryLocal {
    param([string]$Query, [hashtable]$Params)
    $conn = [System.Data.SqlClient.SqlConnection]::new($script:aDBAConnStr)
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Query
        foreach ($k in $Params.Keys) { [void]$cmd.Parameters.AddWithValue("@$k", $Params[$k]) }
        return $cmd.ExecuteNonQuery()
    }
    finally { $conn.Dispose() }
}

function Write-HtmlPage {
    param($Response, [int]$Status, [string]$Html)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Html)
    $Response.StatusCode = $Status
    $Response.ContentType = 'text/html; charset=utf-8'
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Response.OutputStream.Close()
}

function Write-MessagePage {
    param($Response, [int]$Status, [string]$Title, [string]$Message, [switch]$NoBackLink)
    Write-HtmlPage -Response $Response -Status $Status -Html (
        ConvertTo-aDBAPortalMessagePage -Title $Title -Message $Message -NoBackLink:$NoBackLink)
}

function Write-Redirect {
    # 303: the browser follows with GET, so a reload never repeats a POST.
    param($Response, [string]$Location)
    $Response.StatusCode = 303
    $Response.Headers.Add('Location', $Location)
    $Response.ContentLength64 = 0
    $Response.Close()
}

function Read-RequestBody {
    # Returns the form body, or $null when it is too large or too slow. One request is served
    # at a time, so neither may hold the listener up.
    param($Request, [int]$MaxBytes = 4096, [int]$TimeoutMs = 2000)
    if ($Request.ContentLength64 -gt $MaxBytes) { return $null }
    $buffer = [byte[]]::new($MaxBytes + 1)
    $used = 0
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    while ($used -lt $buffer.Length) {
        $left = $TimeoutMs - [int]$clock.ElapsedMilliseconds
        if ($left -le 0) { return $null }
        $read = $Request.InputStream.ReadAsync($buffer, $used, $buffer.Length - $used)
        if (-not $read.Wait($left)) { return $null }
        if ($read.Result -eq 0) { return [Text.Encoding]::UTF8.GetString($buffer, 0, $used) }
        $used += $read.Result
    }
    return $null
}

function Set-SessionCookie {
    param($Request, $Response, [string]$Value, [switch]$Clear)
    $cookie = "aDBA_session=$Value; Path=/; HttpOnly; SameSite=Lax"
    if ($baseUrlIsHttps -or $Request.IsSecureConnection) { $cookie += '; Secure' }
    if ($Clear) { $cookie += '; Max-Age=0' }
    $Response.Headers.Add('Set-Cookie', $cookie)
}

function Get-DecisionStatusCode {
    param([string]$Result)
    switch ($Result) {
        { $_ -in 'approved', 'rejected', 'acknowledged' } { return 200 }
        'already_decided' { return 409 }
        default { return 403 }
    }
}

# --- Routes -----------------------------------------------------------------------------

function Invoke-SignInRoute {
    param($Request, $Response)
    if (@(Get-aDBAApprover -Path $approverFile).Count -eq 0) {
        Write-HtmlPage -Response $Response -Status 503 -Html (ConvertTo-aDBAPortalSignInPage -NoAccounts)
        return
    }
    if ($Request.HttpMethod -eq 'GET') {
        Write-HtmlPage -Response $Response -Status 200 -Html (ConvertTo-aDBAPortalSignInPage)
        return
    }
    $body = Read-RequestBody -Request $Request
    if ($null -eq $body) {
        Write-HtmlPage -Response $Response -Status 400 -Html (ConvertTo-aDBAPortalSignInPage -ErrorText 'The request was too large or too slow.')
        return
    }
    $form = ConvertFrom-aDBAPortalForm -Body $body
    $address = [string]$Request.RemoteEndPoint.Address
    if ($ClientAddressHeader) {
        $address = Get-aDBAClientAddress -RemoteAddress $address -HeaderValue $Request.Headers[$ClientAddressHeader]
    }
    $check = Test-aDBAApproverSignIn -Path $approverFile -Name ([string]$form['name']) -Password ([string]$form['password']) -RemoteAddress $address
    # The name is what someone typed, possibly a password in the wrong box, so it is not logged.
    Write-Host "  sign-in $($check.Status) from $address"
    if ($check.Status -eq 'ok') {
        Set-SessionCookie -Request $Request -Response $Response -Value (New-aDBAApproverSession -Path $approverFile -Name $check.Name)
        Write-Redirect -Response $Response -Location '/approvals'
    }
    elseif ($check.Status -eq 'locked') {
        Write-HtmlPage -Response $Response -Status 429 -Html (ConvertTo-aDBAPortalSignInPage -ErrorText 'Too many failed attempts. Try again in 15 minutes.')
    }
    else {
        Write-HtmlPage -Response $Response -Status 401 -Html (ConvertTo-aDBAPortalSignInPage -ErrorText 'That name and password do not match.')
    }
}

function Invoke-ApprovalListRoute {
    param($Response, [string]$Approver, [string]$SessionId)
    $page = @{
        Rows        = Get-aDBAPortalPendingApprovals -ConnectionString $script:aDBAConnStr
        WaitingRows = Get-aDBAPortalWaitingFix -ConnectionString $script:aDBAConnStr
        SqlInstance = $SqlInstance
        Database    = $Database
        Nonce       = New-aDBAPortalNonce -Context $SessionId
        Approver    = $Approver
        ReportUrl   = $ReportUrl
    }
    Write-HtmlPage -Response $Response -Status 200 -Html (ConvertTo-aDBAPortalListPage @page)
}

function Invoke-ApprovalDecideRoute {
    param($Request, $Response, [string]$Approver, [string]$SessionId)
    $body = Read-RequestBody -Request $Request
    $form = if ($null -eq $body) { @{} } else { ConvertFrom-aDBAPortalForm -Body $body }
    [long]$approvalId = 0
    $decision = [string]$form['decision']
    if (-not [long]::TryParse([string]$form['approval_id'], [ref]$approvalId) -or $decision -notin @('approve', 'deny')) {
        Write-MessagePage -Response $Response -Status 400 -Title 'Invalid request' -Message 'Missing or bad parameters.'
        return
    }
    if (-not (Test-aDBAPortalNonce -Nonce ([string]$form['nonce']) -Context $SessionId)) {
        Write-MessagePage -Response $Response -Status 403 -Title 'Form expired' -Message 'This form has expired. Go back and reload the approvals page.'
        return
    }

    if ([string]$form['confirm'] -ne '1') {
        # Review only: a fresh read, no write and no token.
        $rows = Get-aDBAPortalApproval -ConnectionString $script:aDBAConnStr -ApprovalId $approvalId
        if ($rows.Rows.Count -eq 0) {
            Write-HtmlPage -Response $Response -Status 409 -Html (ConvertTo-aDBAPortalResultPage -Result 'already_decided')
            return
        }
        Write-HtmlPage -Response $Response -Status 200 -Html (
            ConvertTo-aDBAPortalConfirmPage -Row $rows.Rows[0] -Decision $decision -Nonce (New-aDBAPortalNonce -Context $SessionId))
        return
    }

    $outcome = Invoke-aDBADashboardDecision -ApprovalId $approvalId -Decision $decision -Approver $Approver
    Write-Host "  page decision=$decision approval_id=$approvalId result=$($outcome.Result) actor=approver:$Approver"
    Write-HtmlPage -Response $Response -Status (Get-DecisionStatusCode -Result $outcome.Result) -Html (
        ConvertTo-aDBAPortalResultPage -Result $outcome.Result -MustWait $outcome.MustWait -NextWindowUtc $outcome.NextWindowUtc)
}

function Invoke-EmailedLinkRoute {
    param($Request, $Response)
    $decision = $Request.QueryString['d']
    $token    = $Request.QueryString['t']
    if ([string]::IsNullOrWhiteSpace($token) -or $decision -notin @('approve', 'deny', 'ack')) {
        Write-MessagePage -Response $Response -Status 400 -Title 'Invalid request' -Message 'Missing or bad parameters.' -NoBackLink
        return
    }
    $check = Test-aDBAMagicLinkToken -Token $token -SigningKey $secrets.HmacSigningKey
    $invalid = $null -eq $check -or -not $check.Valid
    $rows = $null
    if (-not $invalid -and $Request.HttpMethod -eq 'GET') {
        # A newer message for the same request replaces the link in the older one.
        $rows = Get-aDBAPortalApproval -ConnectionString $script:aDBAConnStr -ApprovalId $check.ApprovalId
        $invalid = $rows.Rows.Count -gt 0 -and
            [Convert]::ToBase64String([byte[]](Get-TokenHashBytes -Token $token)) -ne
            $(if ($rows.Rows[0]['token_hash'] -is [byte[]]) { [Convert]::ToBase64String($rows.Rows[0]['token_hash']) })
    }
    if ($invalid) {
        # One answer for every reason, so the page cannot be used to test a forged link.
        Write-HtmlPage -Response $Response -Status 403 -Html (ConvertTo-aDBAPortalResultPage -Result 'not_found' -EmailedLink)
        return
    }

    if ($Request.HttpMethod -eq 'GET') {
        if ($rows.Rows.Count -eq 0) {
            Write-HtmlPage -Response $Response -Status 409 -Html (ConvertTo-aDBAPortalResultPage -Result 'already_decided' -EmailedLink)
            return
        }
        Write-HtmlPage -Response $Response -Status 200 -Html (ConvertTo-aDBAPortalConfirmPage -Row $rows.Rows[0] -Decision $decision)
        return
    }

    $outcome = Invoke-DecideProc -TokenHash ([byte[]](Get-TokenHashBytes -Token $token)) -Decision $decision
    Write-Host "  link decision=$decision approval_id=$($check.ApprovalId) result=$($outcome.Result)"
    Write-HtmlPage -Response $Response -Status (Get-DecisionStatusCode -Result $outcome.Result) -Html (
        ConvertTo-aDBAPortalResultPage -Result $outcome.Result -MustWait $outcome.MustWait -NextWindowUtc $outcome.NextWindowUtc -EmailedLink)
}

function Invoke-Route {
    param($Request, $Response)
    $path = $Request.Url.AbsolutePath.ToLowerInvariant()
    $route = "$($Request.HttpMethod) $path"

    # A browser says when a form was sent by another site. No form here is meant to be.
    if ($Request.HttpMethod -eq 'POST' -and $Request.Headers['Sec-Fetch-Site'] -in @('cross-site', 'same-site')) {
        Write-MessagePage -Response $Response -Status 403 -Title 'Invalid request' -Message 'This form was sent from another site.' -NoBackLink
        return
    }

    if ($route -eq 'GET /healthz') {
        Write-MessagePage -Response $Response -Status 200 -Title 'OK' -Message 'Endpoint healthy.' -NoBackLink
        return
    }
    if ($route -in @('GET /decide', 'POST /decide')) {
        Invoke-EmailedLinkRoute -Request $Request -Response $Response
        return
    }
    if ($route -in @('GET /signin', 'POST /signin')) {
        Invoke-SignInRoute -Request $Request -Response $Response
        return
    }
    if ($route -notin @('GET /approvals', 'POST /approvals/decide', 'POST /signout')) {
        Write-MessagePage -Response $Response -Status 404 -Title 'Not found' -Message 'No such resource.' -NoBackLink
        return
    }

    # Everything below needs a signed-in approver.
    $cookie = $Request.Cookies['aDBA_session']
    $sessionId = if ($cookie) { [string]$cookie.Value } else { '' }
    $approver = Get-aDBAApproverSession -Path $approverFile -SessionId $sessionId
    if ([string]::IsNullOrEmpty($approver)) {
        Write-Redirect -Response $Response -Location '/signin'
        return
    }
    switch ($route) {
        'GET /approvals' { Invoke-ApprovalListRoute -Response $Response -Approver $approver -SessionId $sessionId }
        'POST /approvals/decide' { Invoke-ApprovalDecideRoute -Request $Request -Response $Response -Approver $approver -SessionId $sessionId }
        'POST /signout' {
            Remove-aDBAApproverSession -SessionId $sessionId
            Set-SessionCookie -Request $Request -Response $Response -Clear
            Write-Redirect -Response $Response -Location '/signin'
        }
    }
}

$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add($Prefix)
$listener.Start()
Write-Host "aDBA approval endpoint listening on $Prefix (Ctrl-C to stop)"
if ($Prefix -notmatch '^(?i)(https://|http://(localhost|127\.0\.0\.1|\[::1\])[:/])' -and -not $baseUrlIsHttps) {
    Write-Warning 'This page can be reached from other machines without https, so passwords and links cross the network in clear text. Put a TLS reverse proxy in front and set approval.baseUrl to its https address.'
}
if (@(Get-aDBAApprover -Path $approverFile).Count -eq 0) {
    Write-Warning "Nobody can sign in to the approvals page yet. Add an approver with Set-aDBAApprover.ps1 (accounts file: $approverFile). Emailed links work without one."
}

try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        $res = $ctx.Response
        $res.KeepAlive = $false   # or .NET waits for the rest of a slow request before the next one
        try {
            $res.Headers.Add('Cache-Control', 'no-store')
            $res.Headers.Add('X-Content-Type-Options', 'nosniff')
            $res.Headers.Add('Referrer-Policy', 'no-referrer')   # a link's address holds its token
            $res.Headers.Add('Content-Security-Policy',
                "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
            Invoke-Route -Request $ctx.Request -Response $res
        }
        catch {
            Write-Warning "request error: $($_.Exception.Message)"
            try { Write-MessagePage -Response $res -Status 500 -Title 'Error' -Message 'Internal error.' -NoBackLink }
            catch { Write-Verbose "failed to write error page: $($_.Exception.Message)" }
        }
    }
}
finally {
    $listener.Stop()
    $listener.Close()
}
