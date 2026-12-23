<#
.SYNOPSIS
    aDBA browser-approvals portal helpers &mdash; form parsing, single-use nonces,
    a read-only pending-approvals query, and self-contained HTML renderers.

.DESCRIPTION
    Pure/testable building blocks for Start-aDBAApprovalEndpoint.ps1's pages. This module holds NO DB
    connection state of its own (the caller supplies a connection string) and mints
    NO tokens (that stays in aDBAMagicLink.psm1 / the endpoint's mint-on-POST sequence)
    &mdash; this module only renders what the endpoint decides to show, and validates the
    lightweight double-submit nonce that guards the confirm step.

    SECURITY / DESIGN NOTES:
      * Every dynamic value rendered into HTML goes through Get-PortalHtmlText
        ([System.Net.WebUtility]::HtmlEncode) &mdash; instance-originated strings
        (incident summaries, trigger_ref, params JSON, error text) are never trusted.
      * Access control is the sign-in (aDBAApproverAuth.psm1). Each nonce belongs to one
        signed-in session, so a form is good once, for the person it was shown to. The
        store is in memory, capped, and evicts the oldest entry first.
      * Query helper matches the endpoint's existing driver: System.Data.SqlClient
        (NOT Microsoft.Data.SqlClient).
#>

Set-StrictMode -Version Latest

# Module-scoped single-use nonce store: "context|nonce" -> expiry (UTC). ::new() per the repo's
# generics gotcha (never New-Object for generic collections).
$script:NonceStore = [System.Collections.Generic.Dictionary[string, datetime]]::new()
$script:NonceStoreCap = 500
$script:NonceTtlMinutes = 15

function Get-PortalHtmlText {
    <#
    .SYNOPSIS
        HTML-encodes a value for safe interpolation (internal helper).
    .DESCRIPTION
        $null becomes ''. Everything else is converted to [string] then encoded via
        [System.Net.WebUtility]::HtmlEncode (never System.Web.HttpUtility &mdash; keeps the
        module dependency-free). Every instance-originated string rendered by this
        module MUST go through this function.
    .PARAMETER Value
        The value to encode.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([object]$Value)
    if ($null -eq $Value) { return '' }
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function ConvertFrom-aDBAPortalForm {
    <#
    .SYNOPSIS
        Parses an application/x-www-form-urlencoded body into a hashtable.
    .DESCRIPTION
        Manual parse: split on '&', then split each pair on the FIRST '=' only, then
        URL-decode both sides with [System.Net.WebUtility]::UrlDecode() (never
        System.Web.HttpUtility &mdash; keeps this module free of the System.Web assembly).
        An empty/whitespace body returns an empty hashtable. A pair with no '=' is
        treated as a key with an empty string value. Duplicate keys: last one wins.
    .PARAMETER Body
        The raw request body text.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$Body)

    $result = @{}
    if ([string]::IsNullOrWhiteSpace($Body)) { return $result }

    foreach ($pair in $Body -split '&') {
        if ([string]::IsNullOrEmpty($pair)) { continue }
        $eq = $pair.IndexOf('=')
        if ($eq -lt 0) {
            $key = [System.Net.WebUtility]::UrlDecode($pair)
            $result[$key] = ''
        }
        else {
            $key = [System.Net.WebUtility]::UrlDecode($pair.Substring(0, $eq))
            $val = [System.Net.WebUtility]::UrlDecode($pair.Substring($eq + 1))
            $result[$key] = $val
        }
    }
    return $result
}

function New-aDBAPortalNonce {
    <#
    .SYNOPSIS
        Mints a single-use, time-boxed nonce for the confirm-step double-submit guard.
    .DESCRIPTION
        16 random bytes via RandomNumberGenerator::Fill, base64url-encoded (same
        Trim/Replace transform as aDBAMagicLink.psm1's ConvertTo-Base64Url). Stored in
        the module-scoped nonce dictionary with a 15-minute TTL. On every mint, expired
        entries are pruned first; the store is then hard-capped at 500 entries (oldest
        expiry evicted first) so an unattended page-refresh loop cannot grow memory
        unbounded. This is in-memory, non-destructive, single-process state &mdash; no
        ShouldProcess ceremony needed (the repo's PSSA gate already excludes
        PSUseShouldProcessForStateChangingFunctions globally).
    .PARAMETER Context
        What the nonce belongs to: the caller's session id. Only the same context can use it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][string]$Context)

    Remove-aDBAPortalExpiredNonce

    if ($script:NonceStore.Count -ge $script:NonceStoreCap) {
        # Evict oldest-expiry entries until there is room for the new one.
        $toEvict = $script:NonceStore.Count - $script:NonceStoreCap + 1
        $oldest = $script:NonceStore.GetEnumerator() | Sort-Object -Property Value | Select-Object -First $toEvict
        foreach ($entry in $oldest) { [void]$script:NonceStore.Remove($entry.Key) }
    }

    $bytes = [byte[]]::new(16)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $nonce = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    $script:NonceStore["$Context|$nonce"] = [datetime]::UtcNow.AddMinutes($script:NonceTtlMinutes)
    return $nonce
}

function Remove-aDBAPortalExpiredNonce {
    <#
    .SYNOPSIS
        Prunes expired entries from the module-scoped nonce store (internal helper).
    #>
    [CmdletBinding()]
    param()
    $now = [datetime]::UtcNow
    $expired = $script:NonceStore.GetEnumerator() | Where-Object { $_.Value -le $now } | ForEach-Object { $_.Key }
    foreach ($key in $expired) { [void]$script:NonceStore.Remove($key) }
}

function Test-aDBAPortalNonce {
    <#
    .SYNOPSIS
        Validates and CONSUMES a nonce (single-use).
    .DESCRIPTION
        Valid = present in the store AND not expired. On a valid nonce it is removed
        from the store immediately (single-use: a second call with the same nonce
        returns $false). Missing / expired / already-consumed all return $false with
        no distinguishing detail &mdash; the caller renders one generic "form expired,
        reload the page" response; this is not a secret-guessing surface so there is
        no timing-oracle concern, but keeping the message generic is simplest and
        matches the endpoint's existing no-oracle style on /decide.
    .PARAMETER Nonce
        The nonce presented by the form submission.
    .PARAMETER Context
        The session id the form came from.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Nonce, [Parameter(Mandatory = $true)][string]$Context)

    if ([string]::IsNullOrWhiteSpace($Nonce)) { return $false }

    Remove-aDBAPortalExpiredNonce

    $key = "$Context|$Nonce"
    if (-not $script:NonceStore.ContainsKey($key)) { return $false }

    $expiry = $script:NonceStore[$key]
    [void]$script:NonceStore.Remove($key)   # single-use: remove on this validation attempt

    return ($expiry -gt [datetime]::UtcNow)
}

function Invoke-aDBAPortalQuery {
    <#
    .SYNOPSIS
        Runs a parameterised SELECT and returns the result as a DataTable.
    .DESCRIPTION
        Matches the endpoint's existing driver stack (System.Data.SqlClient, NOT
        Microsoft.Data.SqlClient). Opens and disposes its own connection per call &mdash;
        this is a low-frequency, human-driven page render, not a hot path. Returns
        with the load-bearing leading comma (repo DataTable-unroll gotcha): without
        it PowerShell enumerates the DataTable's rows on return and the caller gets
        an Object[] instead of the table.
    .PARAMETER ConnectionString
        SqlClient connection string.
    .PARAMETER Query
        Parameterised T-SQL SELECT text.
    .PARAMETER Params
        Hashtable of parameter name (without leading @) -> value.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ConnectionString,
        [Parameter(Mandatory = $true)][string]$Query,
        [hashtable]$Params
    )

    $conn = [System.Data.SqlClient.SqlConnection]::new($ConnectionString)
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Query
        if ($Params) {
            foreach ($k in $Params.Keys) {
                $val = $Params[$k]
                if ($null -eq $val) { $val = [System.DBNull]::Value }
                [void]$cmd.Parameters.AddWithValue("@$k", $val)
            }
        }
        $adapter = [System.Data.SqlClient.SqlDataAdapter]::new($cmd)
        $dt = [System.Data.DataTable]::new()
        [void]$adapter.Fill($dt)
        # The leading comma is load-bearing -- see .DESCRIPTION.
        return , $dt
    }
    finally { $conn.Dispose() }
}

# The pending-approvals query (read-only, parameterised). This is result set 4 of
# adba.usp_health_report (sql/Programmability/adba.usp_health_report.sql:212-227)
# widened with action-catalog display context and the dispatcher's persisted target
# (recovered from dbo.sqlwatch_meta_action_queue exactly as adba.usp_approval_decide
# itself recovers it, sql/Programmability/adba.usp_approval_decide.sql:132-139), plus
# a prior-run investigation aid from adba.remediation_audit. Kept INLINE here rather
# than as a new proc -- this PR is deliberately zero-new-SQL-surface; a future
# usp_approval_pending_detail proc can absorb this when the finding-detail PR lands
# (tracked drift risk: this text must be kept in sync with usp_health_report result
# set 4 semantics until then).
$script:PendingApprovalsQuery = @'
SELECT
    approval_id       = a.approval_id,
    incident_id       = a.incident_id,
    action_code       = a.action_code,
    requested_utc     = a.requested_utc,
    expires_utc       = a.expires_utc,
    token_hash        = a.token_hash,
    waiting_minutes   = DATEDIFF(MINUTE, a.requested_utc, SYSUTCDATETIME()),
    incident_summary  = i.summary,
    incident_severity = i.severity,
    incident_opened   = i.opened_utc,
    display_name      = ac.display_name,
    tier              = ac.tier,
    is_reversible     = ac.is_reversible,
    rollback_capture  = ac.rollback_capture,
    requires_window   = ac.requires_window,
    service_impact    = ac.service_impact,
    change_class      = ac.change_class,
    trigger_ref       = q.trigger_ref,
    params_json       = q.params_json,
    prior_runs        = h.prior_runs,
    prior_last_outcome = h.last_outcome,
    prior_last_utc    = h.last_utc,
    must_wait         = w.must_wait,
    next_window_utc   = w.next_open_utc
FROM adba.approval a
LEFT JOIN adba.incident i        ON i.incident_id = a.incident_id
LEFT JOIN adba.action_catalog ac ON ac.action_code = a.action_code
OUTER APPLY (
    -- The dispatcher persisted the exact detected target on the ADBA_NOTIFY descriptor;
    -- same recovery usp_approval_decide itself uses (adba.usp_approval_decide.sql:132-139).
    SELECT TOP (1)
        trigger_ref = JSON_VALUE(mq.action_exec, N'$.trigger_ref'),
        params_json = JSON_QUERY(mq.action_exec, N'$.params')
    FROM dbo.sqlwatch_meta_action_queue mq
    WHERE mq.action_exec_type = N'ADBA_NOTIFY'
      AND JSON_VALUE(mq.action_exec, N'$.approval_id') = CONVERT(NVARCHAR(20), a.approval_id)
    ORDER BY mq.queue_item_id DESC
) q
OUTER APPLY (
    -- Investigation aid: what happened the last time this exact action ran on this target.
    SELECT prior_runs   = COUNT(*),
           last_outcome = MAX(CASE WHEN ra.started_utc = mx.mx_utc THEN ra.outcome END),
           last_utc     = MAX(mx.mx_utc)
    FROM adba.remediation_audit ra
    CROSS JOIN (SELECT mx_utc = MAX(ra2.started_utc)
                FROM adba.remediation_audit ra2
                WHERE ra2.action_code = a.action_code
                  AND (q.trigger_ref IS NULL OR ra2.trigger_ref = q.trigger_ref)) mx
    WHERE ra.action_code = a.action_code
      AND (q.trigger_ref IS NULL OR ra.trigger_ref = q.trigger_ref)
) h
-- When an approval would run: the same rule the worker applies, on the descriptor
-- adba.usp_approval_decide would queue.
CROSS APPLY adba.ufn_approved_action_wait(
    (SELECT action_code = a.action_code, approval_id = a.approval_id, params = JSON_QUERY(q.params_json)
     FOR JSON PATH, WITHOUT_ARRAY_WRAPPER),
    ISNULL(i.sql_instance, @@SERVERNAME), CONVERT(DATETIME2(0), SYSDATETIME())) w
WHERE a.status = N'pending'
{0}
ORDER BY a.requested_utc ASC;
'@

function Get-aDBAPortalPendingApprovals {
    <#
    .SYNOPSIS
        Returns every pending approval (read-only) for the list page.
    .PARAMETER ConnectionString
        SqlClient connection string.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ConnectionString)

    $query = $script:PendingApprovalsQuery -f ''
    return , (Invoke-aDBAPortalQuery -ConnectionString $ConnectionString -Query $query)
}

function Get-aDBAPortalApproval {
    <#
    .SYNOPSIS
        Returns a single pending approval by id (fresh re-read for the confirm step).
    .DESCRIPTION
        Same shape/columns as Get-aDBAPortalPendingApprovals, filtered to one
        approval_id. Zero rows means the approval is not pending (already decided,
        or never existed) &mdash; the caller renders the "already decided" page.
    .PARAMETER ConnectionString
        SqlClient connection string.
    .PARAMETER ApprovalId
        The approval_id to re-read.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ConnectionString,
        [Parameter(Mandatory = $true)][long]$ApprovalId
    )

    $query = $script:PendingApprovalsQuery -f 'AND a.approval_id = @approval_id'
    return , (Invoke-aDBAPortalQuery -ConnectionString $ConnectionString -Query $query -Params @{ approval_id = $ApprovalId })
}

function Get-aDBAPortalWaitingFix {
    <#
    .SYNOPSIS
        Returns approved fixes that are waiting for their maintenance window (read-only).
    .PARAMETER ConnectionString
        SqlClient connection string.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ConnectionString)

    $query = @'
SELECT display_name    = ISNULL(ac.display_name, d.action_code),
       trigger_ref     = d.trigger_ref,
       approver        = a.approver,
       decided_utc     = a.decided_utc,
       next_window_utc = w.next_open_utc
FROM dbo.sqlwatch_meta_action_queue q
CROSS APPLY adba.ufn_approved_action_wait(q.action_exec, q.sql_instance, CONVERT(DATETIME2(0), SYSDATETIME())) w
CROSS APPLY (SELECT action_code = JSON_VALUE(q.action_exec, N'$.action_code'),
                    trigger_ref = JSON_VALUE(q.action_exec, N'$.trigger_ref'),
                    approval_id = TRY_CONVERT(BIGINT, JSON_VALUE(q.action_exec, N'$.approval_id'))) d
LEFT JOIN adba.approval a        ON a.approval_id = d.approval_id
LEFT JOIN adba.action_catalog ac ON ac.action_code = d.action_code
WHERE q.action_exec_type = N'ADBA_REMEDIATE'
  AND q.exec_status IS NULL
  AND w.must_wait = 1
  AND d.approval_id IS NOT NULL
ORDER BY q.queue_item_id ASC;
'@
    return , (Invoke-aDBAPortalQuery -ConnectionString $ConnectionString -Query $query)
}

function Get-PortalUtcText {
    <#
    .SYNOPSIS
        Formats a UTC time the same way on every machine, encoded (internal helper).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([object]$Value)
    if ($Value -is [datetime]) { return $Value.ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) + ' UTC' }
    return (Get-PortalHtmlText -Value $Value) + ' UTC'
}

function Get-PortalTimingHtml {
    <#
    .SYNOPSIS
        Says when a fix runs once it is approved (internal helper).
    .PARAMETER MustWait
        True when the fix has to wait for a maintenance window.
    .PARAMETER NextWindowUtc
        When that window opens; null or DBNull when none is scheduled.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([object]$MustWait, [object]$NextWindowUtc)
    if ("$MustWait" -notin @('True', '1')) { return 'It runs the next time the remediation job runs.' }
    if ($null -eq $NextWindowUtc -or $NextWindowUtc -is [System.DBNull]) {
        return 'It needs a maintenance window and none is scheduled, so it will not run until you add one.'
    }
    return 'It waits for the next maintenance window, which opens at <strong>' +
        (Get-PortalUtcText -Value $NextWindowUtc) + '</strong>.'
}

function Get-PortalParamsHtml {
    <#
    .SYNOPSIS
        Pretty-prints a params_json value as an encoded "key: value" list (internal helper).
    .DESCRIPTION
        Parses with ConvertFrom-Json inside a try/catch; on parse failure (or DBNull /
        blank), falls back to rendering the raw (encoded) string so nothing is silently
        dropped. Every key and value is HTML-encoded.
    .PARAMETER ParamsJson
        The raw params_json column value (may be $null / DBNull / a JSON object string).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([object]$ParamsJson)

    if ($null -eq $ParamsJson -or $ParamsJson -is [System.DBNull] -or [string]::IsNullOrWhiteSpace([string]$ParamsJson)) {
        return '<span class="naline">(no target parameters recorded)</span>'
    }
    $text = [string]$ParamsJson
    try {
        $obj = $text | ConvertFrom-Json -ErrorAction Stop
        $props = @($obj.PSObject.Properties | Where-Object { $null -ne $_.Value })
        if ($props.Count -eq 0) {
            return '<span class="naline">(no target parameters recorded)</span>'
        }
        $parts = foreach ($p in $props) {
            '<strong>' + (Get-PortalHtmlText -Value $p.Name) + ':</strong> ' + (Get-PortalHtmlText -Value $p.Value)
        }
        return ($parts -join '<br>')
    }
    catch {
        # Not parseable JSON -- render the raw (encoded) text rather than dropping it.
        return Get-PortalHtmlText -Value $text
    }
}

function Get-PortalPriorRunsHtml {
    <#
    .SYNOPSIS
        Renders the investigation-aid "ran N x on this target" line (internal helper).
    .PARAMETER Row
        A DataRow (or pscustomobject) with prior_runs / prior_last_outcome / prior_last_utc.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param($Row)

    $runs = $Row['prior_runs']
    if ($null -eq $runs -or $runs -is [System.DBNull] -or [int]$runs -eq 0) {
        return 'No prior run recorded for this action/target.'
    }
    $outcome = $Row['prior_last_outcome']
    $last = $Row['prior_last_utc']
    $outcomeText = if ($null -eq $outcome -or $outcome -is [System.DBNull]) { 'unknown' } else { [string]$outcome }
    $lastText = if ($null -eq $last -or $last -is [System.DBNull]) { 'an unknown time' } else { Get-PortalUtcText -Value $last }
    return ('Ran ' + (Get-PortalHtmlText -Value $runs) + '&times; on this target, last outcome ' +
        (Get-PortalHtmlText -Value $outcomeText) + ' at ' + $lastText + '.')
}

$script:PortalCss = @'
body { font-family: "Segoe UI", Arial, sans-serif; margin: 0; background: #f4f6f8; color: #222; }
.wrap { max-width: 900px; margin: 0 auto; padding: 24px 16px 48px 16px; }
.card { background: #fff; border-radius: 8px; box-shadow: 0 1px 3px rgba(0,0,0,0.12); padding: 18px 22px; margin-bottom: 16px; }
h1 { font-size: 21px; margin: 0 0 4px 0; }
h2 { font-size: 16px; margin: 22px 0 8px 0; }
.meta { color: #555; font-size: 13px; }
.who { background: #fff; border: 1px solid #dde3ea; border-radius: 8px; padding: 10px 16px; font-size: 13px; margin: 12px 0 18px 0; display: flex; justify-content: space-between; align-items: center; }
.signin { max-width: 380px; margin: 48px auto; }
.signin label { display: block; font-size: 13px; font-weight: 600; margin: 14px 0 4px 0; }
.signin input { width: 100%; box-sizing: border-box; font-size: 15px; padding: 9px 10px; border: 1px solid #8a97a6; border-radius: 6px; }
.signin button { width: 100%; margin-top: 18px; }
.error { background: #fdecea; border: 1px solid #e0a29b; color: #8c1d12; border-radius: 6px; padding: 9px 12px; font-size: 14px; }
button.plain { background: #fff; color: #1a5da8; border: 1px solid #1a5da8; border-radius: 6px; padding: 6px 14px; font-size: 13px; cursor: pointer; }
button:focus-visible, input:focus-visible, a:focus-visible { outline: 3px solid #7fb2ec; outline-offset: 2px; }
.finding { border-left: 6px solid #999; background: #fff; border-radius: 6px; box-shadow: 0 1px 2px rgba(0,0,0,0.10); padding: 14px 18px; margin-bottom: 14px; }
.sev-Emergency { border-left-color: #8e24aa; }
.sev-Critical { border-left-color: #c0392b; }
.sev-Warning { border-left-color: #b7791f; }
.sev-Info { border-left-color: #607d8b; }
.sevtag { display: inline-block; font-size: 11px; font-weight: 700; padding: 2px 8px; border-radius: 10px; color: #fff; vertical-align: middle; margin-right: 8px; }
.tag-Emergency { background: #8e24aa; }
.tag-Critical { background: #c0392b; }
.tag-Warning { background: #b7791f; }
.tag-Info { background: #607d8b; }
.actioncode { font-family: Consolas, monospace; color: #667; font-size: 12px; }
.mono { font-family: Consolas, monospace; font-size: 12px; }
.pill { display: inline-block; font-size: 11px; font-weight: 600; padding: 2px 8px; border-radius: 10px; background: #e2e8f0; color: #445; margin-right: 6px; }
.pill-warn { background: #fbe9c9; color: #7a4d00; }
.pill-ok { background: #d9f2df; color: #1e6b34; }
.naline { color: #5c6670; font-size: 13px; }
.paramsbox { background: #f7f9fb; border: 1px solid #e2e8f0; border-radius: 6px; padding: 8px 12px; font-size: 12px; margin: 8px 0; }
.forms { margin-top: 12px; }
form.inline { display: inline-block; margin-right: 8px; }
button.approve { background: #1e6b34; color: #fff; border: none; border-radius: 6px; padding: 8px 16px; font-size: 13px; cursor: pointer; }
button.deny { background: #fff; color: #b23; border: 1px solid #b23; border-radius: 6px; padding: 8px 16px; font-size: 13px; cursor: pointer; }
button.confirm { background: #1a5da8; color: #fff; border: none; border-radius: 6px; padding: 9px 20px; font-size: 14px; cursor: pointer; }
.footer { color: #5c6670; font-size: 12px; margin-top: 22px; }
.whatnow { background: #eef4fb; border: 1px solid #cbdcf0; border-radius: 8px; padding: 14px 18px; font-size: 14px; margin-bottom: 16px; }
.cancel { font-size: 13px; }
'@

function Get-PortalPageShell {
    <#
    .SYNOPSIS
        Wraps a body fragment in the shared self-contained HTML/CSS shell (internal helper).
    .PARAMETER Title
        Already-encoded page title.
    .PARAMETER BodyHtml
        Body fragment HTML.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Title,
        [Parameter(Mandatory = $true)][string]$BodyHtml
    )
    return '<!doctype html><html lang="en"><head><meta charset="utf-8">' +
        '<meta name="viewport" content="width=device-width, initial-scale=1">' +
        "<title>$Title</title><style>$script:PortalCss</style></head>" +
        "<body><div class=`"wrap`">$BodyHtml</div></body></html>"
}

function ConvertTo-aDBAPortalListPage {
    <#
    .SYNOPSIS
        Renders the GET /approvals list page.
    .DESCRIPTION
        Who is signed in, one card per pending-approval row with Approve/Deny forms, and
        (when supplied) an evidence link to the instance's full health report, then the
        approved fixes waiting for a maintenance window. Every dynamic value is HTML-encoded.
    .PARAMETER Rows
        DataTable (or DataRowCollection-bearing table) from Get-aDBAPortalPendingApprovals.
    .PARAMETER SqlInstance
        Instance name for the header.
    .PARAMETER Database
        Database name for the header.
    .PARAMETER Nonce
        The single shared nonce for this page render (one nonce per render &mdash; the FIRST
        submit consumes it; later submits from a stale page get the expired-form page).
    .PARAMETER Approver
        Name of the signed-in approver.
    .PARAMETER WaitingRows
        Optional DataTable from Get-aDBAPortalWaitingFix.
    .PARAMETER ReportUrl
        Optional absolute URL of this instance's full health report (evidence link).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]$Rows,
        [Parameter(Mandatory = $true)][string]$SqlInstance,
        [Parameter(Mandatory = $true)][string]$Database,
        [Parameter(Mandatory = $true)][string]$Nonce,
        [Parameter(Mandatory = $true)][string]$Approver,
        $WaitingRows,
        [string]$ReportUrl
    )

    $instanceEnc = Get-PortalHtmlText -Value $SqlInstance
    $dbEnc = Get-PortalHtmlText -Value $Database
    $nowUtc = Get-PortalUtcText -Value ([datetime]::UtcNow)

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("<h1>aDBA &mdash; Pending approvals ($instanceEnc/$dbEnc)</h1>")
    [void]$sb.Append("<p class=`"meta`">Generated $nowUtc</p>")

    $approverEnc = Get-PortalHtmlText -Value $Approver
    [void]$sb.Append("<div class=`"who`"><span>Signed in as <strong>$approverEnc</strong>. Your name is recorded with each decision.</span>" +
        '<form method="post" action="/signout"><button type="submit" class="plain">Sign out</button></form></div>')

    $rowCount = $Rows.Rows.Count
    if ($rowCount -eq 0) {
        [void]$sb.Append('<div class="card"><p class="naline">Nothing is waiting on a human decision.</p></div>')
    }
    else {
        foreach ($row in $Rows.Rows) {
            $sev = if ($row['incident_severity'] -is [System.DBNull]) { 'Info' } else { [string]$row['incident_severity'] }
            $approvalId = [string]$row['approval_id']
            $displayName = Get-PortalHtmlText -Value $row['display_name']
            $actionCode = Get-PortalHtmlText -Value $row['action_code']
            $summary = Get-PortalHtmlText -Value $row['incident_summary']
            $triggerRef = Get-PortalHtmlText -Value $row['trigger_ref']
            $requested = Get-PortalUtcText -Value $row['requested_utc']
            $waiting = Get-PortalHtmlText -Value $row['waiting_minutes']
            $expires = Get-PortalUtcText -Value $row['expires_utc']
            $isReversible = ($row['is_reversible'] -is [bool] -and $row['is_reversible']) -or ("$($row['is_reversible'])" -eq 'True')
            $rollback = Get-PortalHtmlText -Value $row['rollback_capture']
            $serviceImpact = Get-PortalHtmlText -Value $row['service_impact']
            $changeClass = Get-PortalHtmlText -Value $row['change_class']
            $requiresWindow = ($row['requires_window'] -is [bool] -and $row['requires_window']) -or ("$($row['requires_window'])" -eq 'True')
            $paramsHtml = Get-PortalParamsHtml -ParamsJson $row['params_json']
            $priorRunsHtml = Get-PortalPriorRunsHtml -Row $row

            [void]$sb.Append("<div class=`"finding sev-$sev`">")
            [void]$sb.Append("<h3><span class=`"sevtag tag-$sev`">$sev</span>$displayName <span class=`"actioncode`">($actionCode)</span></h3>")
            [void]$sb.Append("<p>$summary</p>")
            [void]$sb.Append("<p class=`"mono`">trigger: $triggerRef</p>")
            [void]$sb.Append("<div class=`"paramsbox`">$paramsHtml</div>")
            [void]$sb.Append("<p class=`"meta`">Requested $requested &middot; waiting $waiting min &middot; " +
                "emailed link expires $expires</p>")
            $timing = Get-PortalTimingHtml -MustWait $row['must_wait'] -NextWindowUtc $row['next_window_utc']
            [void]$sb.Append('<p class="naline">If approved, i' + $timing.Substring(1) + '</p>')
            if ($isReversible) {
                [void]$sb.Append("<p class=`"naline`">Reversible &mdash; $rollback</p>")
            }
            else {
                [void]$sb.Append('<p class="naline">NOT reversible.</p>')
            }
            [void]$sb.Append("<span class=`"pill`">$serviceImpact</span><span class=`"pill`">$changeClass</span>")
            if ($requiresWindow) { [void]$sb.Append('<span class="pill pill-warn">requires maintenance window</span>') }
            [void]$sb.Append("<p class=`"naline`">$priorRunsHtml</p>")
            if ($ReportUrl) {
                $reportUrlEnc = Get-PortalHtmlText -Value $ReportUrl
                [void]$sb.Append("<p><a href=`"$reportUrlEnc`">Evidence / full report &rarr;</a></p>")
            }

            $nonceEnc = Get-PortalHtmlText -Value $Nonce
            [void]$sb.Append('<div class="forms">')
            [void]$sb.Append("<form class=`"inline`" method=`"post`" action=`"/approvals/decide`">" +
                "<input type=`"hidden`" name=`"approval_id`" value=`"$approvalId`">" +
                '<input type="hidden" name="decision" value="approve">' +
                "<input type=`"hidden`" name=`"nonce`" value=`"$nonceEnc`">" +
                '<button type="submit" class="approve">Approve</button></form>')
            [void]$sb.Append("<form class=`"inline`" method=`"post`" action=`"/approvals/decide`">" +
                "<input type=`"hidden`" name=`"approval_id`" value=`"$approvalId`">" +
                '<input type="hidden" name="decision" value="deny">' +
                "<input type=`"hidden`" name=`"nonce`" value=`"$nonceEnc`">" +
                '<button type="submit" class="deny">Deny</button></form>')
            [void]$sb.Append('</div></div>')
        }
    }

    if ($WaitingRows -and $WaitingRows.Rows.Count -gt 0) {
        [void]$sb.Append('<h2>Approved, waiting for a maintenance window</h2><div class="card"><ul>')
        foreach ($row in $WaitingRows.Rows) {
            $when = if ($row['next_window_utc'] -is [System.DBNull]) { 'no window is scheduled' }
                    else { 'window opens ' + (Get-PortalUtcText -Value $row['next_window_utc']) }
            [void]$sb.Append('<li>' + (Get-PortalHtmlText -Value $row['display_name']) + ' on <span class="mono">' +
                (Get-PortalHtmlText -Value $row['trigger_ref']) + '</span>: ' + $when + '. Approved by ' +
                (Get-PortalHtmlText -Value $row['approver']) + ', ' + (Get-PortalUtcText -Value $row['decided_utc']) + '.</li>')
        }
        [void]$sb.Append('</ul></div>')
    }

    [void]$sb.Append('<p class="footer">To acknowledge an alert without deciding, use the link in the alert message.</p>')

    return Get-PortalPageShell -Title "aDBA &mdash; Pending approvals ($instanceEnc/$dbEnc)" -BodyHtml $sb.ToString()
}

function ConvertTo-aDBAPortalConfirmPage {
    <#
    .SYNOPSIS
        Renders the confirm step for one decision, from the approvals page or an emailed link.
    .DESCRIPTION
        States exactly what will happen. Nothing is decided by showing this page.
    .PARAMETER Row
        The pending-approval row (from Get-aDBAPortalApproval).
    .PARAMETER Decision
        'approve', 'deny' or, from an emailed link only, 'ack'.
    .PARAMETER Nonce
        A fresh single-use nonce for the submit. Omit for an emailed link: the form then has
        no action, so it posts back to the page's own address and the token in that address
        is never written into the page.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]$Row,
        [Parameter(Mandatory = $true)][ValidateSet('approve', 'deny', 'ack')][string]$Decision,
        [string]$Nonce
    )

    $approvalId = [string]$Row['approval_id']
    $displayName = Get-PortalHtmlText -Value $Row['display_name']
    $actionCode = Get-PortalHtmlText -Value $Row['action_code']
    $triggerRef = Get-PortalHtmlText -Value $Row['trigger_ref']
    $incidentId = Get-PortalHtmlText -Value $Row['incident_id']
    $isReversible = ($Row['is_reversible'] -is [bool] -and $Row['is_reversible']) -or ("$($Row['is_reversible'])" -eq 'True')
    $rollback = Get-PortalHtmlText -Value $Row['rollback_capture']
    $paramsHtml = Get-PortalParamsHtml -ParamsJson $Row['params_json']

    $decisionLabel = switch ($Decision) { 'approve' { 'Approve' } 'deny' { 'Deny' } 'ack' { 'Acknowledge' } }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("<h1>Confirm: $decisionLabel &mdash; $displayName</h1>")
    [void]$sb.Append('<div class="whatnow">')
    [void]$sb.Append('<p>' + (Get-PortalHtmlText -Value $Row['incident_summary']) + '</p>')
    if ($Decision -eq 'approve') {
        [void]$sb.Append("<p>aDBA will run <strong>$displayName</strong> " +
            "(<span class=`"actioncode`">$actionCode</span>) against <span class=`"mono`">$triggerRef</span> " +
            'with the parameters below. ' +
            (Get-PortalTimingHtml -MustWait $Row['must_wait'] -NextWindowUtc $Row['next_window_utc']) +
            " Incident #$incidentId will be closed and every emailed link for this request stops working.</p>")
        [void]$sb.Append("<div class=`"paramsbox`">$paramsHtml</div>")
        if ($isReversible) { [void]$sb.Append("<p class=`"naline`">Reversible &mdash; $rollback</p>") }
        else { [void]$sb.Append('<p class="naline">NOT reversible.</p>') }
    }
    elseif ($Decision -eq 'deny') {
        [void]$sb.Append("<p>The request will be rejected and incident #$incidentId closed. No action runs. " +
            'Every emailed link for this request stops working.</p>')
    }
    else {
        [void]$sb.Append('<p>This records that someone has seen the alert. It does not approve or deny the fix, ' +
            'which stays open for a decision.</p>')
    }
    [void]$sb.Append('</div>')

    if ($Nonce) {
        $nonceEnc = Get-PortalHtmlText -Value $Nonce
        [void]$sb.Append('<form method="post" action="/approvals/decide">' +
            "<input type=`"hidden`" name=`"approval_id`" value=`"$approvalId`">" +
            "<input type=`"hidden`" name=`"decision`" value=`"$Decision`">" +
            '<input type="hidden" name="confirm" value="1">' +
            "<input type=`"hidden`" name=`"nonce`" value=`"$nonceEnc`">" +
            "<button type=`"submit`" class=`"confirm`">Confirm $decisionLabel</button></form>")
        [void]$sb.Append('<p class="cancel"><a href="/approvals">Cancel &mdash; back to approvals</a></p>')
    }
    else {
        [void]$sb.Append("<form method=`"post`"><button type=`"submit`" class=`"confirm`">Confirm $decisionLabel</button></form>")
        [void]$sb.Append('<p class="cancel">To leave things as they are, close this page.</p>')
    }

    return Get-PortalPageShell -Title "Confirm $decisionLabel &mdash; $displayName" -BodyHtml $sb.ToString()
}

function ConvertTo-aDBAPortalResultPage {
    <#
    .SYNOPSIS
        Renders the result page after a decision.
    .PARAMETER Result
        The @result of adba.usp_approval_decide. Any unknown value is a generic rejection.
    .PARAMETER MustWait
        For 'approved': true when the fix waits for a maintenance window.
    .PARAMETER NextWindowUtc
        For 'approved': when that window opens, if one is scheduled.
    .PARAMETER EmailedLink
        Leave out the link back to the approvals page, which needs an account.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Result,
        [object]$MustWait,
        [object]$NextWindowUtc,
        [switch]$EmailedLink
    )

    switch ($Result) {
        'approved' {
            $title = 'Approved'
            $message = 'The fix is approved. ' + (Get-PortalTimingHtml -MustWait $MustWait -NextWindowUtc $NextWindowUtc) +
                ' The outcome appears on the health report.'
        }
        'rejected' {
            $title = 'Denied'
            $message = 'The request was denied and the incident closed. No action runs.'
        }
        'acknowledged' {
            $title = 'Acknowledged'
            $message = 'The alert is acknowledged. The fix still needs a decision.'
        }
        'already_decided' {
            $title = 'Already decided'
            $message = 'This request has already been decided. Each request can be decided once.'
        }
        default {
            $title = 'Link not valid'
            $message = 'This link is invalid or has expired.'
        }
    }

    $body = "<h1>$title</h1><p>$message</p>"
    if (-not $EmailedLink) { $body += '<p><a href="/approvals">Back to approvals</a></p>' }
    return Get-PortalPageShell -Title $title -BodyHtml $body
}

function ConvertTo-aDBAPortalSignInPage {
    <#
    .SYNOPSIS
        Renders the sign-in page. It shows nothing about the server being monitored.
    .PARAMETER ErrorText
        Plain text shown above the form, if any.
    .PARAMETER NoAccounts
        No approver exists yet: say how to add one instead of showing a form.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$ErrorText, [switch]$NoAccounts)

    if ($NoAccounts) {
        return Get-PortalPageShell -Title 'aDBA approvals' -BodyHtml ('<div class="card signin"><h1>aDBA approvals</h1>' +
            '<p>Nobody can sign in yet. On the machine that runs this page, add an approver:</p>' +
            '<p class="paramsbox mono">./scripts/Set-aDBAApprover.ps1 -Name &lt;name&gt;</p><p>Then reload this page.</p></div>')
    }
    $errorHtml = if ($ErrorText) { '<p class="error" role="alert">' + (Get-PortalHtmlText -Value $ErrorText) + '</p>' } else { '' }
    return Get-PortalPageShell -Title 'Sign in &mdash; aDBA approvals' -BodyHtml ('<div class="card signin"><h1>aDBA approvals</h1>' +
        $errorHtml + '<form method="post" action="/signin">' +
        '<label for="name">Name</label><input id="name" name="name" autocomplete="username" maxlength="64" required autofocus>' +
        '<label for="password">Password</label><input id="password" name="password" type="password" autocomplete="current-password" maxlength="256" required>' +
        '<button type="submit" class="confirm">Sign in</button></form></div>')
}

function ConvertTo-aDBAPortalMessagePage {
    <#
    .SYNOPSIS
        Renders a small generic message page (expired-form / not-found / bad-request).
    .PARAMETER Title
        Plain (unencoded &mdash; this module encodes it) page title.
    .PARAMETER Message
        Plain (unencoded) message body.
    .PARAMETER NoBackLink
        Leave out the link back to the approvals page.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Title,
        [Parameter(Mandatory = $true)][string]$Message,
        [switch]$NoBackLink
    )
    $titleEnc = Get-PortalHtmlText -Value $Title
    $messageEnc = Get-PortalHtmlText -Value $Message
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("<h1>$titleEnc</h1><p>$messageEnc</p>")
    if (-not $NoBackLink) { [void]$sb.Append('<p><a href="/approvals">Back to approvals</a></p>') }
    return Get-PortalPageShell -Title $titleEnc -BodyHtml $sb.ToString()
}

Export-ModuleMember -Function `
    ConvertFrom-aDBAPortalForm, `
    New-aDBAPortalNonce, `
    Test-aDBAPortalNonce, `
    Invoke-aDBAPortalQuery, `
    Get-aDBAPortalPendingApprovals, `
    Get-aDBAPortalApproval, `
    Get-aDBAPortalWaitingFix, `
    ConvertTo-aDBAPortalSignInPage, `
    ConvertTo-aDBAPortalListPage, `
    ConvertTo-aDBAPortalConfirmPage, `
    ConvertTo-aDBAPortalResultPage, `
    ConvertTo-aDBAPortalMessagePage
