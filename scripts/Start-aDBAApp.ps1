<#
.SYNOPSIS
    The aDBA app: one place to see health, decide on changes, see what aDBA did and set it up.

.DESCRIPTION
    A small web server for one SQL Server instance. Start it, then open http://localhost:8615/.

      * Health    score, findings with what aDBA is doing about each, and every database's backups
      * Changes   requests waiting for a decision, what is scheduled, what finished; ask for a change
      * Activity  what aDBA did, who decided, who changed a setting
      * Settings  what aDBA may do by itself, windows, checks, alerts, limits, accepted risks

    People sign in with accounts from Set-aDBAApprover.ps1. Until there is one, nobody can. Every
    decision and every changed setting is recorded with the person's name.

    It also answers the links in alert messages (/decide?d=approve|deny|ack&t=<token>). There the
    link is the credential: a signed, single-use, time-limited token. Opening one decides nothing,
    because mail scanners open links; the button on the page does.

    Every change is made by a stored procedure in the aDBA database, which checks it again:
    adba.usp_approval_decide for decisions and the list in aDBAAppData.psm1 for the rest.

    SQL LOGIN. Give the account that runs this only these rights: the roles adba_reader,
    adba_approver and adba_operator in the aDBA database, VIEW SERVER STATE, and SELECT on
    msdb.dbo.backupset, msdb.dbo.sysjobs and msdb.dbo.sysjobhistory. Without adba_operator the Settings page can be read but not changed.

    SECURITY:
      * The database only ever sees SHA2_256(token). No token, hash, key, password or session
        id is written to a page or the log.
      * A decision made here mints a token in memory at the moment of confirmation, so there is
        one decision path. If the process dies between writing the hash and deciding, the
        request stays pending and can be decided again.
      * Sign-in, roles, sessions and lockout: aDBAApproverAuth.psm1. Forms carry a single-use
        nonce tied to the session, and the session cookie is HttpOnly and SameSite=Lax.
      * Put a reverse proxy with TLS in front before anyone reaches this from another machine,
        and set approval.baseUrl to the https address: the cookie is then marked Secure.
        A warning is printed when the listener is reachable from elsewhere without https.
      * The signing key for emailed links comes from the local secret store (env /
        notify.secrets.json). Without one the app still works, and no emailed link does.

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
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'ReportUrl', Justification = 'Accepted so that existing scheduled tasks keep working.')]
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

    # Refuse every connection that does not come from this machine. For a reverse proxy on this
    # machine that passes on the host name the visitor used (Tailscale serve, Caddy): the listener
    # answers only to the name in -Prefix, so it then has to be http://+:8615/, which other
    # machines can reach too.
    [switch]$LocalProxyOnly,

    # No longer used: the app has its own health page.
    [string]$ReportUrl,

    # Ephemeral mint-on-POST TTL for decisions made in the app (minutes). Deliberately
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
Import-Module (Join-Path $PSScriptRoot 'aDBAAppData.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBAAppPages.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBAApproverAuth.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'aDBASql.psm1') -Force
Set-aDBACertificateTrust -TrustServerCertificate $TrustServerCertificate

if ([string]::IsNullOrWhiteSpace($SqlInstance)) { $SqlInstance = $env:COMPUTERNAME }

$secrets = Get-aDBANotifySecrets -ConfigPath $ConfigPath
$signingKey = $secrets.HmacSigningKey
if ([string]::IsNullOrWhiteSpace($signingKey)) {
    # A key nobody else has: decisions in the app work, and every emailed link is refused.
    $keyBytes = [byte[]]::new(48)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($keyBytes) } finally { $rng.Dispose() }
    $signingKey = [Convert]::ToBase64String($keyBytes)
    Write-Warning 'No signing key in the notification secrets, so links in alert messages will not work. Decisions in the app do.'
}

$script:aDBAConnStr = Get-aDBAConnectionString -SqlInstance $SqlInstance -Database $Database `
    -SqlCredential $SqlCredential -ApplicationName 'aDBA-approve'
$approverFile = Get-aDBAApproverPath -Path $ApproverPath
$baseUrlIsHttps = ([string]$secrets.ApprovalBaseUrl) -match '^(?i)https://'

function Invoke-DecideProc {
    param([byte[]]$TokenHash, [string]$Decision, [string]$Approver = 'magic-link', [string]$Note)
    $conn = [System.Data.SqlClient.SqlConnection]::new($script:aDBAConnStr)
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = 'adba.usp_approval_decide'
        $cmd.CommandType = [System.Data.CommandType]::StoredProcedure
        [void]$cmd.Parameters.AddWithValue('@token_hash', $TokenHash)
        [void]$cmd.Parameters.AddWithValue('@decision', $Decision)
        [void]$cmd.Parameters.AddWithValue('@approver', $Approver)
        $cmd.Parameters.Add('@note', [System.Data.SqlDbType]::NVarChar, 1000).Value = $(if ($Note) { $Note } else { [System.DBNull]::Value })
        $pResult = $cmd.Parameters.Add('@result', [System.Data.SqlDbType]::NVarChar, 24); $pResult.Direction = 'Output'
        $pAid    = $cmd.Parameters.Add('@approval_id', [System.Data.SqlDbType]::BigInt);  $pAid.Direction = 'Output'
        $pWaits  = $cmd.Parameters.Add('@waits_for_window', [System.Data.SqlDbType]::Bit); $pWaits.Direction = 'Output'
        $pNext   = $cmd.Parameters.Add('@next_window_utc', [System.Data.SqlDbType]::DateTime2); $pNext.Direction = 'Output'
        [void]$cmd.ExecuteNonQuery()
        return [pscustomobject]@{ Result = [string]$pResult.Value; MustWait = $pWaits.Value; NextWindowUtc = $pNext.Value }
    }
    finally { $conn.Dispose() }
}

# Decides from the app: mint a token, store its hash under the same pending-only
# guard the sender uses, then call the one decide procedure. If someone else decided first the
# guard matches no row and nothing is overwritten. There is no acknowledge here: an ack leaves
# the approval pending, so rotating the hash would break an emailed link that still works.
function Invoke-aDBADashboardDecision {
    param(
        [Parameter(Mandatory = $true)][long]$ApprovalId,
        [Parameter(Mandatory = $true)][ValidateSet('approve', 'deny')][string]$Decision,
        [Parameter(Mandatory = $true)][string]$Approver,
        [string]$Note
    )

    $minted = New-aDBAMagicLinkToken -ApprovalId $ApprovalId -SigningKey $signingKey -TtlMinutes $DashboardTokenTtlMinutes
    $hashBytes = [byte[]](Get-TokenHashBytes -Token $minted.Token)

    # The time limit is set by SQL Server's clock, which is also the one that checks it.
    $rowsAffected = Invoke-aDBASqlNonQueryLocal `
        -Query "UPDATE adba.approval SET token_hash = @h, expires_utc = DATEADD(MINUTE, @m, SYSUTCDATETIME()) WHERE approval_id = @id AND status = N'pending' AND expires_utc > SYSUTCDATETIME()" `
        -Params @{ h = $hashBytes; m = $DashboardTokenTtlMinutes; id = $ApprovalId }

    if ($rowsAffected -eq 0) {
        # Pending-guard tripped: someone else decided it between our re-read and this
        # write. Do NOT call the proc -- no hash was overwritten, nothing to undo.
        return [pscustomobject]@{ Result = 'already_decided'; MustWait = $null; NextWindowUtc = $null }
    }

    return Invoke-DecideProc -TokenHash $hashBytes -Decision $Decision -Approver "approver:$Approver" -Note $Note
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
    param($Response, [int]$Status, [string]$Title, [string]$Message, [switch]$NoBackLink, [string]$NavHtml)
    Write-HtmlPage -Response $Response -Status $Status -Html (
        ConvertTo-aDBAPortalMessagePage -Title $Title -Message $Message -NoBackLink:$NoBackLink -NavHtml $NavHtml)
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

function Test-aDBALocalAddress {
    param([Parameter(Mandatory = $true)][System.Net.IPAddress]$Address)
    if ($Address.IsIPv4MappedToIPv6) { $Address = $Address.MapToIPv4() }
    return [System.Net.IPAddress]::IsLoopback($Address)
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
        Write-Redirect -Response $Response -Location '/'
    }
    elseif ($check.Status -eq 'locked') {
        Write-HtmlPage -Response $Response -Status 429 -Html (ConvertTo-aDBAPortalSignInPage -ErrorText 'Too many failed attempts. Try again in 15 minutes.')
    }
    else {
        Write-HtmlPage -Response $Response -Status 401 -Html (ConvertTo-aDBAPortalSignInPage -ErrorText 'That name and password do not match.')
    }
}

# --- The app, for someone signed in ---------------------------------------------------------

# Shown once after a change was saved. The address carries only the word on the left.
$script:Messages = @{
    saved = 'Saved.'; nothing = 'Nothing was changed.'; window = 'The window is saved.'; quiet = 'The quiet period has started.'; quietend = 'The quiet period has ended.'
    accepted = 'The risk is accepted. It no longer counts until the date you chose.'; revoked = 'The finding counts again.'
    cancelled = 'The change is cancelled.'; toolate = 'It is too late to cancel: this change has already started or finished.'; requested = 'Your request is made. It now needs a decision.'
}
$script:HealthCache = $null
$script:SettingsPath = @{ mode = 'mode'; fixes = 'mode'; programs = 'mode'; checks = 'checks'; alerts = 'alerts'; values = 'values' }

function Get-AppContext {
    # What every page needs to know: who is asking, what they may do, and a fresh nonce.
    param([string]$User, [string]$SessionId, [string]$MessageCode, [string]$ErrorText)
    $row = (Invoke-aDBAPortalQuery -ConnectionString $script:aDBAConnStr -Query @'
SELECT pending = (SELECT COUNT(*) FROM adba.approval WHERE status = N'pending'),
       can_change = ISNULL(HAS_PERMS_BY_NAME(N'adba.usp_set_config', N'OBJECT', N'EXECUTE'), 0);
'@).Rows[0]
    return @{
        User = $User; IsAdmin = ((Get-aDBAApproverRole -Path $approverFile -Name $User) -eq 'admin'); CanChange = ([int]$row['can_change'] -eq 1)
        Pending = [int]$row['pending']; Nonce = New-aDBAPortalNonce -Context $SessionId
        Message = $(if ($MessageCode -and $script:Messages.ContainsKey($MessageCode)) { $script:Messages[$MessageCode] }); Error = $ErrorText
    }
}

function Get-HealthData {
    # The report reads the whole check history, so a page opened again within half a minute reuses it.
    if ($null -eq $script:HealthCache -or $script:HealthCache.Until -lt [datetime]::UtcNow) {
        $data = Get-aDBAAppHealth -ConnectionString $script:aDBAConnStr
        foreach ($w in $data.Warnings) { Write-Warning $w }
        $script:HealthCache = @{ Data = $data; Until = [datetime]::UtcNow.AddSeconds(30) }
    }
    return $script:HealthCache.Data
}

function Write-SettingsPage {
    param($Response, [hashtable]$App, [int]$Status = 200)
    Write-HtmlPage -Response $Response -Status $Status -Html (ConvertTo-aDBAAppSettingsPage -App $App -Settings (Get-aDBAAppSettings -ConnectionString $script:aDBAConnStr))
}

function Write-RequestPage {
    param($Response, [hashtable]$App, [string]$ActionCode, [hashtable]$Form = @{}, [int]$Status = 200)
    $db = $null
    if ($ActionCode) { $db = Get-aDBAAppDatabase -ConnectionString $script:aDBAConnStr }
    Write-HtmlPage -Response $Response -Status $Status -Html (ConvertTo-aDBAAppRequestPage -App $App -ActionCode $ActionCode -Database $db -Form $Form)
}

function Write-RiskPage {
    param($Response, [hashtable]$App, [string]$CheckId, [hashtable]$Form = @{}, [int]$Status = 200)
    [long]$id = 0
    $check = $null
    if ([long]::TryParse($CheckId, [ref]$id)) { $check = Get-aDBAAppCheck -ConnectionString $script:aDBAConnStr -CheckId $id }
    if ($null -eq $check -or $check.Rows.Count -eq 0) {
        Write-HtmlPage -Response $Response -Status 404 -Html (ConvertTo-aDBAAppMessagePage -App $App -Active 'Health' -Title 'Not found' -Message 'There is no such finding.')
        return
    }
    Write-HtmlPage -Response $Response -Status $Status -Html (ConvertTo-aDBAAppRiskPage -App $App -Check $check.Rows[0] -Form $Form)
}

function Invoke-AppGet {
    param($Request, $Response, [string]$Path, [string]$User, [string]$SessionId)
    $query = $Request.QueryString
    $app = Get-AppContext -User $User -SessionId $SessionId -MessageCode ([string]$query['ok'])
    switch ($Path) {
        '/' { Write-HtmlPage -Response $Response -Status 200 -Html (ConvertTo-aDBAAppHealthPage -App $app -Health (Get-HealthData)) }
        { $_ -in '/changes', '/approvals' } {
            Write-HtmlPage -Response $Response -Status 200 -Html (ConvertTo-aDBAAppChangesPage -App $app `
                -Pending (Get-aDBAPortalPendingApprovals -ConnectionString $script:aDBAConnStr) -Changes (Get-aDBAAppChanges -ConnectionString $script:aDBAConnStr))
        }
        '/changes/view' {
            [long]$id = 0
            $found = $null
            if ([long]::TryParse([string]$query['id'], [ref]$id)) { $found = Get-aDBAAppChange -ConnectionString $script:aDBAConnStr -ChangeId $id }
            if ($null -eq $found -or $null -eq $found.Change) {
                Write-HtmlPage -Response $Response -Status 404 -Html (ConvertTo-aDBAAppMessagePage -App $app -Active 'Changes' -Title 'Not found' -Message 'There is no such change.')
                return
            }
            $pending = $null
            if ($found.Change['approval_id'] -isnot [System.DBNull]) { $pending = Get-aDBAPortalApproval -ConnectionString $script:aDBAConnStr -ApprovalId $found.Change['approval_id'] }
            Write-HtmlPage -Response $Response -Status 200 -Html (ConvertTo-aDBAAppChangePage -App $app -Change $found.Change -Timeline $found.Timeline -Pending $pending)
        }
        '/changes/new' { Write-RequestPage -Response $Response -App $app -ActionCode ([string]$query['action']) -Form @{ backup_type = [string]$query['backup_type'] } }
        '/activity' {
            $days = 7; $kind = 'all'
            if ([string]$query['days'] -in '1', '7', '30', '365') { $days = [int]$query['days'] }
            if ([string]$query['kind'] -in 'fix', 'setting') { $kind = ([string]$query['kind']).ToLowerInvariant() }
            Write-HtmlPage -Response $Response -Status 200 -Html (ConvertTo-aDBAAppActivityPage -App $app -Days $days -Kind $kind `
                -Activity (Get-aDBAAppActivity -ConnectionString $script:aDBAConnStr -Days $days -Kind $kind))
        }
        '/settings' { Write-SettingsPage -Response $Response -App $app }
        '/risk' {
            if (-not $app.IsAdmin) { Write-NotAllowed -Response $Response -App $app; return }
            Write-RiskPage -Response $Response -App $app -CheckId ([string]$query['check'])
        }
    }
}

function Write-NotAllowed {
    param($Response, [hashtable]$App)
    Write-HtmlPage -Response $Response -Status 403 -Html (ConvertTo-aDBAAppMessagePage -App $App -Title 'Not allowed' -Message 'Only people with the admin role can do this.')
}

function Invoke-ApprovalDecide {
    param($Response, [hashtable]$Form, [string]$Approver, [string]$SessionId)
    [long]$approvalId = 0
    $decision = [string]$Form['decision']
    $nav = Get-aDBAAppNavHtml -App (Get-AppContext -User $Approver -SessionId $SessionId) -Active 'Changes'
    if (-not [long]::TryParse([string]$Form['approval_id'], [ref]$approvalId) -or $decision -cnotin @('approve', 'deny')) {
        Write-MessagePage -Response $Response -Status 400 -Title 'Invalid request' -Message 'Missing or bad parameters.' -NavHtml $nav
        return
    }
    if ([string]$Form['confirm'] -ne '1') {
        # Review only: a fresh read, no write and no token.
        $rows = Get-aDBAPortalApproval -ConnectionString $script:aDBAConnStr -ApprovalId $approvalId
        if ($rows.Rows.Count -eq 0) {
            Write-HtmlPage -Response $Response -Status 409 -Html (ConvertTo-aDBAPortalResultPage -Result 'already_decided' -NavHtml $nav)
            return
        }
        Write-HtmlPage -Response $Response -Status 200 -Html (
            ConvertTo-aDBAPortalConfirmPage -Row $rows.Rows[0] -Decision $decision -Nonce (New-aDBAPortalNonce -Context $SessionId) -NavHtml $nav)
        return
    }

    $note = [string]$Form['note']
    if ($note.Length -gt 1000) { $note = $note.Substring(0, 1000) }
    $outcome = Invoke-aDBADashboardDecision -ApprovalId $approvalId -Decision $decision -Approver $Approver -Note $note.Trim()
    Write-Host "  page decision=$decision approval_id=$approvalId result=$($outcome.Result) actor=approver:$Approver"
    $nav = Get-aDBAAppNavHtml -App (Get-AppContext -User $Approver -SessionId $SessionId) -Active 'Changes'   # one fewer waiting
    Write-HtmlPage -Response $Response -Status (Get-DecisionStatusCode -Result $outcome.Result) -Html (
        ConvertTo-aDBAPortalResultPage -Result $outcome.Result -MustWait $outcome.MustWait -NextWindowUtc $outcome.NextWindowUtc -NavHtml $nav)
}

function Invoke-ApprovalMany {
    # One decision about the requests ticked on the Changes page: first a page that lists them, then
    # each is decided on its own, through the same path and with the same checks as a single one.
    param($Response, [hashtable]$Form, [string]$Approver, [string]$SessionId)
    $app = Get-AppContext -User $Approver -SessionId $SessionId
    $decision = [string]$Form['decision']
    [long]$n = 0
    $picked = @(foreach ($k in $Form.Keys) { if ($k -clike 'pick:*' -and [long]::TryParse($k.Substring(5), [ref]$n)) { $n } })
    $rows = @()
    if ($picked.Count -gt 0) {
        $rows = @((Get-aDBAPortalPendingApprovals -ConnectionString $script:aDBAConnStr).Rows |
            Where-Object { $picked -contains [long]$_['approval_id'] -and [string]$_['action_code'] -notin 'repair_corruption', 'kill_blocker' })
    }
    if ($decision -cnotin 'approve', 'deny' -or $rows.Count -eq 0) {
        Write-HtmlPage -Response $Response -Status 400 -Html (ConvertTo-aDBAAppMessagePage -App $app -Active 'Changes' -Title 'Nothing selected' `
            -Message 'Nothing was decided. Select requests that are still waiting on the Changes page, then approve or deny them.')
        return
    }
    if ([string]$Form['confirm'] -ne '1') {
        Write-HtmlPage -Response $Response -Status 200 -Html (ConvertTo-aDBAPortalConfirmManyPage -Row $rows -Decision $decision -Nonce $app.Nonce -NavHtml (Get-aDBAAppNavHtml -App $app -Active 'Changes'))
        return
    }
    $note = [string]$Form['note']
    if ($note.Length -gt 1000) { $note = $note.Substring(0, 1000) }
    $done = 0
    foreach ($row in $rows) {
        $outcome = Invoke-aDBADashboardDecision -ApprovalId ([long]$row['approval_id']) -Decision $decision -Approver $Approver -Note $note.Trim()
        Write-Host "  page decision=$decision approval_id=$($row['approval_id']) result=$($outcome.Result) actor=approver:$Approver"
        if ($outcome.Result -in 'approved', 'rejected') { $done++ }
    }
    $word = 'approved'; if ($decision -eq 'deny') { $word = 'denied' }
    $text = "$done of $($picked.Count) requests $word."
    if ($done -lt $picked.Count) { $text += ' The others had already been decided or withdrawn.' }
    Write-HtmlPage -Response $Response -Status 200 -Html (ConvertTo-aDBAAppMessagePage -App (Get-AppContext -User $Approver -SessionId $SessionId) -Active 'Changes' -Title $(if ($decision -eq 'deny') { 'Denied' } else { 'Approved' }) -Message $text)
}

function Get-FormInteger {
    # A whole number from a form, or $null, so that a bad one gets the procedure's own message.
    param([object]$Text, [long]$Max = [int]::MaxValue)
    [long]$n = 0
    if ([long]::TryParse([string]$Text, [System.Globalization.NumberStyles]::AllowLeadingSign, [cultureinfo]::InvariantCulture, [ref]$n) -and [math]::Abs($n) -le $Max) { return $n }
    return $null
}

function Invoke-AsPerson {
    # Runs one of the app's procedures in the name of the person signed in, and logs that it did.
    param([string]$Procedure, [hashtable]$Values, [string]$User)
    $r = Invoke-aDBAAppProcedure -ConnectionString $script:aDBAConnStr -Procedure $Procedure -Values $Values -Actor "approver:$User"
    Write-Host "  $Procedure ok=$($r.Ok) actor=approver:$User"
    return $r
}

function Save-SettingGroup {
    # Saves the fields that differ from what the page showed. Returns how many, and the first refusal.
    param([hashtable]$Form, [string]$User)
    $group = [string]$Form['group']
    $saved = 0
    foreach ($key in @($Form.Keys | Where-Object { $_ -clike 'was:*' } | Sort-Object)) {
        $name = $key.Substring(4)
        $was = ([string]$Form[$key]).Replace("`r", '')
        $new = '0'      # a box that is not ticked is not sent
        if ($Form.ContainsKey("new:$name")) { $new = ([string]$Form["new:$name"]).Replace("`r", '') }
        elseif ($was -notin '0', '1') { continue }
        if ($new -ceq $was) { continue }
        $r = switch -CaseSensitive ($group) {
            'mode' { Invoke-AsPerson -Procedure 'usp_set_remediation_mode' -Values @{ mode = $new } -User $User }
            'fixes' { Invoke-AsPerson -Procedure 'usp_set_action' -Values @{ action_code = $name; setting = $new } -User $User }
            'programs' { Invoke-AsPerson -Procedure 'usp_set_allowed_programs' -Values @{ programs = $new } -User $User }
            'checks' { Invoke-AsPerson -Procedure 'usp_set_check' -Values @{ canon_ref = $name; enabled = ($new -eq '1') } -User $User }
            'alerts' {
                $channel, $tier = $name -split '\|'
                Invoke-AsPerson -Procedure 'usp_set_route' -Values @{ escalation_tier = $tier; channel = $channel; enabled = ($new -eq '1') } -User $User
            }
            'values' { Invoke-AsPerson -Procedure 'usp_set_config' -Values @{ setting_key = $name; value = $new } -User $User }
        }
        if ($null -eq $r) { break }
        if (-not $r.Ok) { return @{ Saved = $saved; Refused = $r.Message } }
        $saved++
    }
    return @{ Saved = $saved; Refused = $null }
}

function Invoke-AppPost {
    param($Request, $Response, [string]$Path, [string]$User, [string]$SessionId)
    $body = Read-RequestBody -Request $Request -MaxBytes 65536
    $form = if ($null -eq $body) { @{} } else { ConvertFrom-aDBAPortalForm -Body $body }
    if (-not (Test-aDBAPortalNonce -Nonce ([string]$form['nonce']) -Context $SessionId)) {
        Write-HtmlPage -Response $Response -Status 403 -Html (ConvertTo-aDBAAppMessagePage -App (Get-AppContext -User $User -SessionId $SessionId) -Title 'Form expired' `
            -Message 'Nothing was changed. This form was already used, or is more than an hour old. Open the page again and repeat your change.')
        return
    }
    # Every path below changes something. These need no more than an account; the rest need an admin.
    if ($Path -notin '/approvals/decide', '/approvals/many', '/changes/new', '/changes/cancel' -and (Get-aDBAApproverRole -Path $approverFile -Name $User) -ne 'admin') {
        Write-NotAllowed -Response $Response -App (Get-AppContext -User $User -SessionId $SessionId)
        return
    }
    $script:HealthCache = $null
    $refuse = { param($text) Get-AppContext -User $User -SessionId $SessionId -ErrorText $text }
    switch ($Path) {
        '/approvals/decide' { Invoke-ApprovalDecide -Response $Response -Form $form -Approver $User -SessionId $SessionId }
        '/approvals/many' { Invoke-ApprovalMany -Response $Response -Form $form -Approver $User -SessionId $SessionId }
        '/changes/new' {
            $values = @{ action_code = [string]$form['action']; reason = [string]$form['reason'] }
            foreach ($f in 'database_name', 'schema_name', 'object_name', 'index_name', 'file_name', 'backup_type') { if ([string]$form[$f]) { $values[$f] = [string]$form[$f] } }
            if ($form.ContainsKey('new_size_mb')) { $values['new_size_mb'] = Get-FormInteger $form['new_size_mb'] }
            if ([string]$form['run_now'] -eq '1') { $values['run_now'] = $true }
            $r = Invoke-AsPerson -Procedure 'usp_change_raise' -Values $values -User $User
            if ($r.Ok) { Write-Redirect -Response $Response -Location "/changes/view?id=$([long]$r.Output)&ok=requested" }
            else { Write-RequestPage -Response $Response -App (& $refuse $r.Message) -ActionCode ([string]$form['action']) -Form $form -Status 400 }
        }
        '/changes/cancel' {
            $id = Get-FormInteger $form['id'] ([long]::MaxValue)
            $r = Invoke-AsPerson -Procedure 'usp_change_cancel' -Values @{ change_id = $id; reason = [string]$form['reason'] } -User $User
            $code = 'toolate'; if ([string]$r.Output -eq 'cancelled') { $code = 'cancelled' }
            Write-Redirect -Response $Response -Location "/changes/view?id=$id&ok=$code"
        }
        '/risk/accept' {
            $r = Invoke-AsPerson -Procedure 'usp_risk_accept' -Values @{ check_id = (Get-FormInteger $form['check'] ([long]::MaxValue)); reason = [string]$form['reason']; days = (Get-FormInteger $form['days']) } -User $User
            if ($r.Ok) { Write-Redirect -Response $Response -Location '/?ok=accepted' }
            else { Write-RiskPage -Response $Response -App (& $refuse $r.Message) -CheckId ([string]$form['check']) -Form $form -Status 400 }
        }
        '/risk/revoke' {
            $r = Invoke-AsPerson -Procedure 'usp_risk_revoke' -Values @{ acceptance_id = (Get-FormInteger $form['id'] ([long]::MaxValue)) } -User $User
            if ($r.Ok) { Write-Redirect -Response $Response -Location '/settings?ok=revoked#risks' }
            else { Write-SettingsPage -Response $Response -App (& $refuse $r.Message) -Status 400 }
        }
        '/settings/save' {
            $r = Save-SettingGroup -Form $form -User $User
            if ($r.Refused) {
                $text = $r.Refused; if ($r.Saved -gt 0) { $text += " The $($r.Saved) change(s) before it are saved." }
                Write-SettingsPage -Response $Response -App (& $refuse $text) -Status 400
                return
            }
            $code = 'nothing'; if ($r.Saved -gt 0) { $code = 'saved' }
            Write-Redirect -Response $Response -Location "/settings?ok=$code#$($script:SettingsPath[[string]$form['group']])"
        }
        '/settings/window' {
            $mask = 0
            for ($d = 0; $d -lt 7; $d++) { if ([string]$form["day$d"] -eq '1') { $mask += (1 -shl $d) } }
            $values = @{ window_type = [string]$form['window_type']; days_of_week = $mask; enabled = ([string]$form['enabled'] -eq '1'); window_id = $null }
            if ([string]$form['window_id']) { $values['window_id'] = Get-FormInteger $form['window_id'] } else { $values['name'] = [string]$form['name'] }
            foreach ($f in 'start_time', 'end_time') {
                $t = [datetime]::MinValue; $values[$f] = $null
                if ([datetime]::TryParseExact([string]$form[$f], [string[]]@('HH:mm', 'HH:mm:ss'), [cultureinfo]::InvariantCulture, 'None', [ref]$t)) { $values[$f] = $t.TimeOfDay }
            }
            $badDate = $false
            foreach ($f in 'active_from_date', 'active_to_date') {
                $t = [datetime]::MinValue; $values[$f] = $null
                if (-not [string]$form[$f]) { continue }
                if ([datetime]::TryParseExact([string]$form[$f], 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, 'None', [ref]$t)) { $values[$f] = $t } else { $badDate = $true }
            }
            if ($badDate) { $r = @{ Ok = $false; Message = 'Enter dates as year-month-day.' } }
            else { $r = Invoke-AsPerson -Procedure 'usp_window_save' -Values $values -User $User }
            if ($r.Ok) { Write-Redirect -Response $Response -Location '/settings?ok=window#windows' }
            else { Write-SettingsPage -Response $Response -App (& $refuse $r.Message) -Status 400 }
        }
        '/settings/quiet' {
            if ([string]$form['do'] -eq 'stop') {
                [void](Invoke-AsPerson -Procedure 'usp_quiet_stop' -Values @{} -User $User)
                Write-Redirect -Response $Response -Location '/settings?ok=quietend#quiet'
                return
            }
            $minutes = Get-FormInteger $form['minutes'] 720
            $reason = ([string]$form['reason']).Trim()
            if (-not $minutes -or $minutes -lt 1 -or -not $reason) { Write-SettingsPage -Response $Response -App (& $refuse 'Choose how long, and say what it is for.') -Status 400; return }
            [void](Invoke-AsPerson -Procedure 'usp_quiet_start' -Values @{ minutes = $minutes; reason = $reason.Substring(0, [math]::Min(60, $reason.Length)) } -User $User)
            Write-Redirect -Response $Response -Location '/settings?ok=quiet#quiet'
        }
    }
}

function Write-SqlProblem {
    # Says what to do about the two setup problems a new install can have. Other errors stay generic.
    param($Response, [int]$Number, [string]$User)
    $app = @{ User = $User; Pending = 0; Message = $null; Error = $null }
    if ($Number -in 229, 230, 297, 300, 371, 916) {
        $code = "USE [$Database];`nALTER ROLE adba_reader ADD MEMBER [the login];`nALTER ROLE adba_approver ADD MEMBER [the login];`nALTER ROLE adba_operator ADD MEMBER [the login];`nUSE master;`nGRANT VIEW SERVER STATE TO [the login];"
        Write-HtmlPage -Response $Response -Status 500 -Html (ConvertTo-aDBAAppMessagePage -App $app -Title 'This page needs more rights' -Message 'The SQL login that runs this app may not read everything this page shows. An administrator of the SQL Server can fix it with:' -Code $code)
    }
    elseif ($Number -in 207, 208, 2812, 8144, 201) {
        Write-HtmlPage -Response $Response -Status 500 -Html (ConvertTo-aDBAAppMessagePage -App $app -Title 'The aDBA database is older than this app' -Message 'Install the same version of aDBA in the database, with Install-aDBA.ps1, and reload this page.')
    }
    else {
        Write-HtmlPage -Response $Response -Status 500 -Html (ConvertTo-aDBAAppMessagePage -App $app -Title 'Something went wrong' -Message 'The database did not answer as expected. The window where this app runs shows the reason. Try again in a minute.')
    }
}

function Invoke-EmailedLinkRoute {
    param($Request, $Response)
    $decision = $Request.QueryString['d']
    $token    = $Request.QueryString['t']
    if ([string]::IsNullOrWhiteSpace($token) -or $decision -notin @('approve', 'deny', 'ack')) {
        Write-MessagePage -Response $Response -Status 400 -Title 'Invalid request' -Message 'Missing or bad parameters.' -NoBackLink
        return
    }
    $check = Test-aDBAMagicLinkToken -Token $token -SigningKey $signingKey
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
    if ($route -notin $script:Routes) {
        Write-MessagePage -Response $Response -Status 404 -Title 'Not found' -Message 'No such page.' -NoBackLink
        return
    }

    # Everything below needs someone signed in.
    $cookie = $Request.Cookies['aDBA_session']
    $sessionId = if ($cookie) { [string]$cookie.Value } else { '' }
    $user = Get-aDBAApproverSession -Path $approverFile -SessionId $sessionId
    if ([string]::IsNullOrEmpty($user)) {
        Write-Redirect -Response $Response -Location '/signin'
        return
    }
    if ($route -eq 'POST /signout') {
        Remove-aDBAApproverSession -SessionId $sessionId
        Set-SessionCookie -Request $Request -Response $Response -Clear
        Write-Redirect -Response $Response -Location '/signin'
        return
    }
    try {
        if ($Request.HttpMethod -eq 'GET') { Invoke-AppGet -Request $Request -Response $Response -Path $path -User $user -SessionId $sessionId }
        else { Invoke-AppPost -Request $Request -Response $Response -Path $path -User $user -SessionId $sessionId }
    }
    catch {
        $e = $_.Exception
        while ($e -and $e -isnot [System.Data.SqlClient.SqlException]) { $e = $e.InnerException }
        if (-not $e) { throw }
        Write-Warning "$route failed: $($e.Message)"
        Write-SqlProblem -Response $Response -Number $e.Number -User $user
    }
}

$script:Routes = @(
    'GET /', 'GET /changes', 'GET /approvals', 'GET /changes/view', 'GET /changes/new', 'GET /activity', 'GET /settings', 'GET /risk',
    'POST /approvals/decide', 'POST /approvals/many', 'POST /changes/new', 'POST /changes/cancel', 'POST /risk/accept', 'POST /risk/revoke',
    'POST /settings/save', 'POST /settings/window', 'POST /settings/quiet', 'POST /signout')

$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add($Prefix)
$listener.Start()
Write-Host "aDBA is running. Open $Prefix (Ctrl-C to stop)"
if (-not $LocalProxyOnly -and $Prefix -notmatch '^(?i)(https://|http://(localhost|127\.0\.0\.1|\[::1\])[:/])' -and -not $baseUrlIsHttps) {
    Write-Warning 'This page can be reached from other machines without https, so passwords and links cross the network in clear text. Put a TLS reverse proxy in front and set approval.baseUrl to its https address.'
}
if (@(Get-aDBAApprover -Path $approverFile).Count -eq 0) {
    Write-Warning "Nobody can sign in yet. Add the first person: ./scripts/Set-aDBAApprover.ps1 -Name <name> -Role admin (accounts file: $approverFile)."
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
            if ($LocalProxyOnly -and -not (Test-aDBALocalAddress -Address $ctx.Request.RemoteEndPoint.Address)) {
                Write-MessagePage -Response $res -Status 403 -Title 'Not allowed' -Message 'Open aDBA at its https address.' -NoBackLink
                continue
            }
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
