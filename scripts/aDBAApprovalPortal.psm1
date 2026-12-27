<#
.SYNOPSIS
    The parts of the app about decisions: form parsing, single-use nonces, the pending-approvals
    query, and the sign-in, confirm, result and message pages.

.DESCRIPTION
    Pure/testable building blocks for Start-aDBAApp.ps1's pages. This module holds NO DB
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
Import-Module (Join-Path $PSScriptRoot 'aDBAReportHtml.psm1')

# Module-scoped single-use nonce store: "context|nonce" -> expiry (UTC). ::new() per the repo's
# generics gotcha (never New-Object for generic collections).
$script:NonceStore = [System.Collections.Generic.Dictionary[string, datetime]]::new()
$script:NonceStoreCap = 500
$script:NonceContextCap = 50   # for one session, so that one person cannot use up everybody's
$script:NonceTtlMinutes = 60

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
        the module-scoped nonce dictionary with a 60-minute TTL. On every mint, expired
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

    $own = @($script:NonceStore.GetEnumerator() | Where-Object { $_.Key.StartsWith("$Context|", [StringComparison]::Ordinal) })
    if ($own.Count -ge $script:NonceContextCap) {
        foreach ($entry in @($own | Sort-Object -Property Value | Select-Object -First ($own.Count - $script:NonceContextCap + 1))) { [void]$script:NonceStore.Remove($entry.Key) }
    }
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

# Every request waiting for a person (read-only, parameterised), with what they need to decide: the
# target from the queue item, as adba.usp_approval_decide reads it, what aDBA saw and which guards
# failed from the change request, and what happened the last time this action ran on this target.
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
    trigger_ref       = COALESCE(cr.trigger_ref, q.trigger_ref),
    params_json       = COALESCE(cr.params, q.params_json),
    prior_runs        = h.prior_runs,
    prior_last_outcome = h.last_outcome,
    prior_last_utc    = h.last_utc,
    must_wait         = w.must_wait,
    next_window_utc   = w.next_open_utc,
    change_id         = cr.change_id,
    context_json      = cr.context,
    risk_summary      = cr.risk_summary,
    requested_by      = cr.requested_by,
    request_reason    = cr.request_reason,
    target_ref        = cr.target_ref,
    guard_results     = g.guard_results
FROM adba.approval a
OUTER APPLY (SELECT TOP (1) c.change_id, c.context, c.risk_summary, c.requested_by, c.request_reason, c.target_ref, c.trigger_ref,
                    params = CASE WHEN ISJSON(c.params) = 1 THEN c.params END
             FROM adba.change_request c WHERE c.approval_id = a.approval_id ORDER BY c.change_id DESC) cr
OUTER APPLY (SELECT TOP (1) ga.guard_results FROM adba.remediation_audit ga
             WHERE ga.change_id = cr.change_id AND ga.guard_results IS NOT NULL ORDER BY ga.audit_id) g
LEFT JOIN adba.incident i        ON i.incident_id = a.incident_id
LEFT JOIN adba.action_catalog ac ON ac.action_code = a.action_code
OUTER APPLY (
    -- Requests raised before change records existed have their target only on the ADBA_NOTIFY
    -- item; adba.usp_approval_decide reads it from the same two places.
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
                WHERE ra2.action_code = a.action_code AND ra2.completed_utc IS NOT NULL AND ra2.outcome <> N'blocked'
                  AND (COALESCE(cr.trigger_ref, q.trigger_ref) IS NULL OR ra2.trigger_ref = COALESCE(cr.trigger_ref, q.trigger_ref))) mx
    WHERE ra.action_code = a.action_code AND ra.completed_utc IS NOT NULL AND ra.outcome <> N'blocked'
      AND (COALESCE(cr.trigger_ref, q.trigger_ref) IS NULL OR ra.trigger_ref = COALESCE(cr.trigger_ref, q.trigger_ref))
) h
-- When an approval would run: the same rule the worker applies, on the descriptor
-- adba.usp_approval_decide would queue.
CROSS APPLY adba.ufn_approved_action_wait(
    (SELECT action_code = a.action_code, approval_id = a.approval_id, params = JSON_QUERY(COALESCE(cr.params, q.params_json))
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

function Get-PortalUtcText {
    <#
    .SYNOPSIS
        Formats a UTC time the same way on every machine, encoded (internal helper).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([object]$Value)
    if ($Value -is [datetime]) { return (Format-ReportTime -Value $Value) + ' UTC' }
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
    if ("$MustWait" -notin @('True', '1')) { return 'It runs within a few minutes.' }
    if ($null -eq $NextWindowUtc -or $NextWindowUtc -is [System.DBNull]) {
        return 'It has to wait: a blackout covers this time, or no maintenance window is due. The windows are under Settings.'
    }
    return 'It waits for the next maintenance window, which opens at <strong>' +
        (Get-PortalUtcText -Value $NextWindowUtc) + '</strong>.'
}

$script:FactLabels = [ordered]@{
    database_name = 'Database'; schema_name = 'Schema'; object_name = 'Table'; index_name = 'Index'; job_name = 'Job'; backup_type = 'Backup type'
    file_name = 'File'; current_size_mb = 'Size now'; new_size_mb = 'New size'; used_mb = 'Space used in it'; disk_free_mb = 'Free disk space'
    blocker_login = 'Login'; blocker_host = 'Computer'; blocker_app = 'Program'; blocker_spid = 'Session'; blocker_database = 'Database'
    blocker_status = 'Session is'; open_transactions = 'Open transactions'; last_request = 'Last request started'; block_seconds = 'Blocking for'
    sessions_held_up = 'Sessions held up'; victim_count = 'Directly behind it'; log_bytes = 'Log to undo'; last_query = 'Last query'; run_now = 'When to run'
    database = 'Database'; setting = 'Setting'; old_value = 'Now'; new_value = 'Will be'; value = 'Value'; size_mb = 'Size'; login = 'Login'; host = 'Computer'; program = 'Program'
    file = 'File'; bytes = 'Size in bytes'; destination = 'Written to'; type = 'Type'; skipped = 'Not needed because'; estimate_mb = 'Estimated size'; free_mb = 'Free disk space'; base_full = 'Full backup taken first'; session_id = 'Session'
}
# For the engine, not for a person.
$script:HiddenFacts = @('blocker_login_time', 'blocker_is_system', 'plan_handle', 'dispatch_audit_id', 'is_reversible', 'captured_utc', 'completed_utc', 'action_code', 'action', 'platform_mi')

function Get-PortalRowsHtml {
    <#
    .SYNOPSIS
        Renders a list of like objects, such as the settings a fix changes, as a table.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([object[]]$Row)
    $names = @($Row | ForEach-Object { $_.PSObject.Properties.Name } | Select-Object -Unique)
    $head = foreach ($n in $names) { '<th>' + (Get-PortalHtmlText -Value $(if ($script:FactLabels.Contains($n)) { $script:FactLabels[$n] } else { $n })) + '</th>' }
    $body = foreach ($r in $Row) {
        '<tr>' + (@(foreach ($n in $names) {
            $v = ''; if ($r.PSObject.Properties[$n]) { $v = $r.$n }
            '<td>' + $(if ($n -eq 'database' -and -not $v) { 'whole server' } else { Get-PortalHtmlText -Value $v }) + '</td>'
        }) -join '') + '</tr>'
    }
    return '<div class="scroll"><table><thead><tr>' + ($head -join '') + '</tr></thead><tbody>' + ($body -join '') + '</tbody></table></div>'
}

function Get-PortalFactsHtml {
    <#
    .SYNOPSIS
        Renders the target and context JSON of a request as a list of labelled facts.
    .DESCRIPTION
        Several documents may be given; the first one to name a fact wins. A document that is not
        JSON is shown as it is, and a fact with no label under its own name, so nothing is
        silently dropped. Every name and value is HTML-encoded.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([object[]]$Json)

    $facts = [ordered]@{}
    $raw = ''
    foreach ($doc in $Json) {
        if ($null -eq $doc -or $doc -is [System.DBNull] -or [string]::IsNullOrWhiteSpace([string]$doc)) { continue }
        try { $obj = [string]$doc | ConvertFrom-Json -ErrorAction Stop }
        catch { $raw += '<pre>' + (Get-PortalHtmlText -Value $doc) + '</pre>'; continue }
        if ($obj -isnot [System.Management.Automation.PSCustomObject]) { $raw += '<pre>' + (Get-PortalHtmlText -Value $doc) + '</pre>'; continue }
        foreach ($p in $obj.PSObject.Properties) {
            if ($null -ne $p.Value -and -not $facts.Contains($p.Name) -and $p.Name -notin $script:HiddenFacts) { $facts[$p.Name] = $p.Value }
        }
    }
    $names = @($script:FactLabels.Keys | Where-Object { $facts.Contains($_) }) + @($facts.Keys | Where-Object { -not $script:FactLabels.Contains($_) -and $_ -notin 'blocked', 'settings' })
    $sb = [System.Text.StringBuilder]::new()
    foreach ($n in $names) {
        $label = $n; if ($script:FactLabels.Contains($n)) { $label = $script:FactLabels[$n] }
        $value = $facts[$n]
        if ($n -like '*_mb') { $value = ([double]$value).ToString('N0', [cultureinfo]::InvariantCulture) + ' MB' }
        elseif ($n -eq 'log_bytes') { $value = ([double]$value / 1MB).ToString('N1', [cultureinfo]::InvariantCulture) + ' MB' }
        elseif ($n -eq 'block_seconds') { $value = "$value seconds" }
        elseif ($value -is [bool] -and $n -ne 'run_now') { $value = $(if ($value) { 'yes' } else { 'no' }) }
        elseif ($n -eq 'run_now') { $value = 'As soon as it is approved, without waiting for a maintenance window' }
        $text = Get-PortalHtmlText -Value $value
        if ($n -eq 'last_query') { $text = "<pre>$text</pre>" }
        [void]$sb.Append('<dt>' + (Get-PortalHtmlText -Value $label) + '</dt><dd>' + $text + '</dd>')
    }
    if ($facts.Contains('blocked')) {
        $rows = foreach ($b in @($facts['blocked'])) {
            $f = { param($k) if ($b.PSObject.Properties[$k]) { Get-PortalHtmlText -Value $b.$k } }
            '<li>' + (& $f 'login') + ' on ' + (& $f 'host') + ', ' + (& $f 'program') + ', waiting ' + (& $f 'seconds') + ' seconds (session ' + (& $f 'session_id') + ')</li>'
        }
        [void]$sb.Append('<dt>Who is waiting</dt><dd><ul style="margin:0;padding-left:18px">' + ($rows -join '') + '</ul></dd>')
    }
    if ($facts.Contains('settings')) { $raw = (Get-PortalRowsHtml -Row @($facts['settings'])) + $raw }
    if ($sb.Length -eq 0) { return $raw }
    return '<dl class="kv">' + $sb.ToString() + '</dl>' + $raw
}

function Get-PortalPriorRunsHtml {
    <#
    .SYNOPSIS
        Renders the investigation-aid "tried N times here before" line (internal helper).
    .PARAMETER Row
        A DataRow (or pscustomobject) with prior_runs / prior_last_outcome / prior_last_utc.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param($Row)

    $runs = $Row['prior_runs']
    if ($null -eq $runs -or $runs -is [System.DBNull] -or [int]$runs -eq 0) {
        return 'aDBA has not done this here before.'
    }
    $outcome = $Row['prior_last_outcome']
    $last = $Row['prior_last_utc']
    $outcomeText = if ($null -eq $outcome -or $outcome -is [System.DBNull]) { 'unknown' } else { [string]$outcome }
    $lastText = if ($null -eq $last -or $last -is [System.DBNull]) { 'an unknown time' } else { Get-PortalUtcText -Value $last }
    return ('Tried ' + (Get-PortalHtmlText -Value $runs) + ' time(s) here before. The last result was ' +
        (Get-PortalHtmlText -Value $outcomeText) + ', at ' + $lastText + '.')
}

$script:PortalCss = @'
.wrap.narrow { max-width:760px; }
.signin { max-width:400px; margin:48px auto; } .signin h1 { font-size:22px; }
h1, h3 { overflow-wrap:anywhere; } label.f, legend.f { display:block; font-size:14px; font-weight:600; margin:16px 0 4px; } .hint { font-size:13px; color:var(--muted); margin:3px 0 0; }
input, select, textarea { font:inherit; color:var(--ink); background:var(--panel); border:1px solid #7d8b9a; border-radius:6px; padding:8px 10px; max-width:100%; }
.signin input, .wide { width:100%; } textarea { width:100%; min-height:76px; resize:vertical; } input[type=checkbox], input[type=radio] { width:17px; height:17px; vertical-align:-3px; margin:0 6px 0 0; accent-color:#15803d; }
input:focus-visible, select:focus-visible, textarea:focus-visible, button:focus-visible { outline:3px solid var(--brand); outline-offset:2px; }
input[type=number] { width:9em; }
button, a.button { display:inline-block; font:inherit; font-size:14px; font-weight:600; border-radius:6px; padding:8px 16px; cursor:pointer; background:var(--panel); color:var(--ink); border:1px solid #7d8b9a; text-decoration:none; }
button.confirm, button.approve, a.button.go { background:#15803d; color:#fff; border-color:#15803d; } button.deny { color:var(--critical); border-color:var(--critical); }
button.plain { font-weight:400; font-size:13px; padding:4px 10px; } .nav button.plain { background:transparent; color:#e9eef5; border-color:#566474; }
.signin button { width:100%; margin-top:20px; }
.error { background:var(--critical-soft); border:1px solid var(--critical); border-radius:8px; padding:10px 14px; margin:0 0 16px; }
.okmsg { background:var(--panel); border:1px solid var(--ok); border-left-width:6px; border-radius:8px; padding:10px 14px; margin:0 0 16px; }
.finding { background:var(--panel); border:1px solid var(--line); border-radius:10px; padding:18px 22px; margin:0 0 14px; } .finding h3 { font-size:18px; margin:4px 0; } .finding p { margin:6px 0; }
.finding .sev { margin-right:10px; } .muted { color:var(--muted); font-size:14px; }
dl.kv { display:grid; grid-template-columns:max-content 1fr; gap:4px 18px; margin:12px 0; font-size:14px; } dl.kv dt { color:var(--muted); } dl.kv dd { margin:0; overflow-wrap:anywhere; } @media (max-width:560px) { dl.kv { grid-template-columns:1fr; gap:0; } dl.kv dd { margin-bottom:10px; } .story, .story > tbody, .story > tbody > tr, .story > tbody > tr > td { display:block; border:0; padding:2px 0; } .story > thead { display:none; } .story > tbody > tr { border-top:1px solid var(--line); padding:10px 0; } }
pre { white-space:pre-wrap; overflow-wrap:anywhere; background:var(--faint); border-radius:6px; padding:8px 10px; margin:0; font:13px/1.45 Consolas,ui-monospace,monospace; max-height:220px; overflow:auto; }
.forms { margin-top:14px; display:flex; gap:10px; flex-wrap:wrap; align-items:center; } form.inline { display:inline; }
.pick { float:right; font-size:14px; font-weight:600; } .vh { position:absolute; width:1px; height:1px; overflow:hidden; clip-path:inset(50%); } fieldset { border:0; padding:0; margin:0; } legend.f { padding:0; } fieldset label { display:block; margin:4px 0; }
.whatnow { background:var(--panel); border:1px solid var(--line); border-radius:10px; padding:16px 20px; margin:14px 0; } .cancel { font-size:14px; }
'@

function Get-PortalPageShell {
    <#
    .SYNOPSIS
        Wraps a body fragment in the shared page frame (internal helper).
    .PARAMETER Title
        Plain page title; it is encoded here.
    .PARAMETER BodyHtml
        Body fragment HTML.
    .PARAMETER NavHtml
        The app's menu. Left out on pages seen without signing in.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Title,
        [Parameter(Mandatory = $true)][string]$BodyHtml,
        [string]$NavHtml
    )
    return (Get-ReportPageStart -Title "$Title - aDBA" -Strapline 'Automated SQL Server DBA' -NavHtml $NavHtml -ExtraCss $script:PortalCss) +
        $BodyHtml + '</main></body></html>'
}

function Get-aDBAPortalCss {
    <# Form and button styles, for the app's pages. #>
    [CmdletBinding()]
    param()
    return $script:PortalCss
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
        [string]$Nonce,
        [string]$NavHtml
    )

    $approvalId = [string]$Row['approval_id']
    $plainName = Get-ReportActionTitle -ActionCode $Row['action_code']
    $displayName = Get-PortalHtmlText -Value $plainName
    $target = Get-PortalHtmlText -Value (Get-ReportTargetText -TriggerRef $Row['trigger_ref'])
    if ($target) { $target = " on <strong>$target</strong>" }
    $paramsHtml = Get-PortalFactsHtml -Json $Row['context_json'], $Row['params_json']

    $decisionLabel = switch ($Decision) { 'approve' { 'Approve' } 'deny' { 'Deny' } 'ack' { 'Acknowledge' } }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("<h1>Confirm: $decisionLabel, $displayName</h1>")
    [void]$sb.Append('<div class="whatnow">')
    if ($Decision -eq 'approve') {
        [void]$sb.Append("<p>aDBA will run this fix$target. " +
            (Get-PortalTimingHtml -MustWait $Row['must_wait'] -NextWindowUtc $Row['next_window_utc']) + '</p>')
        [void]$sb.Append('<p class="muted">' + (Get-PortalHtmlText -Value (Get-ReportActionText -ActionCode $Row['action_code'])) + '</p>')
        [void]$sb.Append($paramsHtml)
        [void]$sb.Append('<p class="muted">' + (Get-PortalHtmlText -Value (Get-ReportActionUndo -ActionCode $Row['action_code'])) + '</p>')
        [void]$sb.Append('<p class="muted">Any emailed link for this request stops working.</p>')
    }
    elseif ($Decision -eq 'deny') {
        [void]$sb.Append("<p>The request to run this fix$target is closed and nothing runs. The problem stays on the health page until it is gone. " +
            'Any emailed link for this request stops working.</p>')
    }
    else {
        [void]$sb.Append('<p>' + (Get-PortalHtmlText -Value $Row['incident_summary']) + '</p>')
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
            $(if ($Decision -eq 'deny') { '<label class="f" for="note">Reason (optional)</label><textarea id="note" name="note" maxlength="1000"></textarea><p class="hint">Kept with the change, so others know why.</p>' }) +
            "<p><button type=`"submit`" class=`"confirm`">Confirm $decisionLabel</button></p></form>")
        [void]$sb.Append('<p class="cancel"><a href="/approvals">Cancel, back to changes</a></p>')
    }
    else {
        [void]$sb.Append("<form method=`"post`"><button type=`"submit`" class=`"confirm`">Confirm $decisionLabel</button></form>")
        [void]$sb.Append('<p class="cancel">To leave things as they are, close this page.</p>')
    }

    return Get-PortalPageShell -Title "Confirm $decisionLabel, $plainName" -BodyHtml $sb.ToString() -NavHtml $NavHtml
}

function ConvertTo-aDBAPortalConfirmManyPage {
    <#
    .SYNOPSIS
        Renders the confirm step for one decision about several requests.
    .PARAMETER Row
        The pending rows it covers, as read just now.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][object[]]$Row,
        [Parameter(Mandatory = $true)][ValidateSet('approve', 'deny')][string]$Decision,
        [Parameter(Mandatory = $true)][string]$Nonce,
        [string]$NavHtml
    )
    $label = 'Approve'; $lede = 'aDBA will run these fixes.'
    if ($Decision -eq 'deny') { $label = 'Deny'; $lede = 'These requests are closed and nothing runs. The problems stay on the health page until they are gone.' }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("<h1>Confirm: $label $($Row.Count) requests</h1><p class=`"lede`">$lede Any emailed links for them stop working.</p>")
    $fields = ''
    foreach ($r in $Row) {
        $id = [long]$r['approval_id']
        $fields += "<input type=`"hidden`" name=`"pick:$id`" value=`"1`">"
        $target = Get-PortalHtmlText -Value (Get-ReportTargetText -TriggerRef $r['trigger_ref'])
        [void]$sb.Append('<div class="whatnow"><p><b>' + (Get-PortalHtmlText -Value (Get-ReportActionTitle -ActionCode $r['action_code'])) + '</b>' + $(if ($target) { ", $target" }) + '</p>')
        if ($Decision -eq 'approve') {
            [void]$sb.Append('<p>' + (Get-PortalTimingHtml -MustWait $r['must_wait'] -NextWindowUtc $r['next_window_utc']) + ' ' + (Get-PortalHtmlText -Value (Get-ReportActionUndo -ActionCode $r['action_code'])) + '</p>' +
                (Get-PortalFactsHtml -Json $r['context_json'], $r['params_json']))
        }
        [void]$sb.Append('</div>')
    }
    [void]$sb.Append('<form method="post" action="/approvals/many">' + $fields + "<input type=`"hidden`" name=`"decision`" value=`"$Decision`"><input type=`"hidden`" name=`"confirm`" value=`"1`">" +
        '<input type="hidden" name="nonce" value="' + (Get-PortalHtmlText -Value $Nonce) + '">' +
        $(if ($Decision -eq 'deny') { '<label class="f" for="note">Reason (optional)</label><textarea id="note" name="note" maxlength="1000"></textarea><p class="hint">Kept with each change, so others know why.</p>' }) +
        "<p><button type=`"submit`" class=`"confirm`">Confirm $label</button></p></form><p class=`"cancel`"><a href=`"/changes`">Cancel, back to changes</a></p>")
    return Get-PortalPageShell -Title "Confirm $label" -BodyHtml $sb.ToString() -NavHtml $NavHtml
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
        [switch]$EmailedLink,
        [string]$NavHtml
    )

    switch ($Result) {
        'approved' {
            $title = 'Approved'
            $message = 'The fix is approved. ' + (Get-PortalTimingHtml -MustWait $MustWait -NextWindowUtc $NextWindowUtc) +
                ' The result appears under Changes.'
        }
        'rejected' {
            $title = 'Denied'
            $message = 'The request is closed and nothing runs.'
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
    return Get-PortalPageShell -Title $title -BodyHtml $body -NavHtml $NavHtml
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
        return Get-PortalPageShell -Title 'Sign in' -BodyHtml ('<div class="panel signin"><h1>Welcome to aDBA</h1>' +
            '<p>Nobody can sign in yet. On the computer that runs this page, add the first person:</p>' +
            '<pre>./scripts/Set-aDBAApprover.ps1 -Name &lt;name&gt; -Role admin</pre><p>Then reload this page.</p></div>')
    }
    $errorHtml = if ($ErrorText) { '<p class="error" role="alert">' + (Get-PortalHtmlText -Value $ErrorText) + '</p>' } else { '' }
    return Get-PortalPageShell -Title 'Sign in' -BodyHtml ('<div class="panel signin"><h1>Sign in to aDBA</h1>' +
        $errorHtml + '<form method="post" action="/signin">' +
        '<label class="f" for="name">Name</label><input id="name" name="name" autocomplete="username" maxlength="64" required autofocus>' +
        '<label class="f" for="password">Password</label><input id="password" name="password" type="password" autocomplete="current-password" maxlength="256" required>' +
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
        [switch]$NoBackLink,
        [string]$NavHtml
    )
    $titleEnc = Get-PortalHtmlText -Value $Title
    $messageEnc = Get-PortalHtmlText -Value $Message
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("<h1>$titleEnc</h1><p>$messageEnc</p>")
    if (-not $NoBackLink) { [void]$sb.Append('<p><a href="/approvals">Back to approvals</a></p>') }
    return Get-PortalPageShell -Title $Title -BodyHtml $sb.ToString() -NavHtml $NavHtml
}

Export-ModuleMember -Function ConvertFrom-aDBAPortalForm, New-aDBAPortalNonce, Test-aDBAPortalNonce, Invoke-aDBAPortalQuery,
    Get-aDBAPortalPendingApprovals, Get-aDBAPortalApproval, ConvertTo-aDBAPortalSignInPage, ConvertTo-aDBAPortalConfirmPage,
    ConvertTo-aDBAPortalResultPage, ConvertTo-aDBAPortalMessagePage, Get-PortalPageShell, Get-aDBAPortalCss, Get-PortalTimingHtml,
    Get-PortalUtcText, Get-PortalFactsHtml, Get-PortalRowsHtml, ConvertTo-aDBAPortalConfirmManyPage, Get-PortalHtmlText, Get-PortalPriorRunsHtml
