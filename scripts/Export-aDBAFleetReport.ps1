<#
.SYNOPSIS
    Exports a report for every listed SQL Server and one page that shows them all.

.DESCRIPTION
    Reads a JSON list of instances, runs Export-aDBAReport.ps1 against each, and writes
    <slug>.html per instance plus index.html, the all-servers page. The output is static
    files, so any read-only web server can host it.

    One unreachable instance never stops the run: it is shown as unreachable with its last
    known score, kept between runs in fleet-state.json.

    With -CentralInstance it reads a central aDBA server instead (docs/central-view.md). The
    servers report there by themselves, so this script needs no list and no connection to them.

    Read-only against every instance. Run it on a schedule, for example every 30 minutes.

    Instances file (keep it and any env files out of source control):
      [ { "name": "PROD-01", "slug": "prod-01", "server": "PROD-01,1433", "db": "aDBA" },
        { "name": "TEST-01", "slug": "test-01", "server": "TEST-01", "db": "aDBA",
          "user": "adba_reader", "envFile": "test-01.env", "passwordKey": "SQL_PASSWORD" } ]
    Without "envFile" the connection uses Windows authentication. "envFile" is a KEY=VALUE
    file, relative to the instances file, that is read at run time and never copied.
    Optional "approvalsUrl" links to that instance's approvals page.
    Optional "trustServerCertificate": true connects even when that server's certificate cannot
    be verified (self-signed test servers).

.PARAMETER InstancesFile
    Path of the JSON instance list.

.PARAMETER CentralInstance
    The central aDBA server, in place of -InstancesFile. Its login only reads the adba schema.

.PARAMETER Database
    The aDBA database on the central server. Default 'aDBA'.

.PARAMETER SqlCredential
    SQL login for the central server. Omit for Windows authentication.

.PARAMETER TrustServerCertificate
    With -CentralInstance: accept a certificate that this machine cannot verify (self-signed test servers).

.PARAMETER OutputDirectory
    Folder for the pages and fleet-state.json. Created when missing.

.EXAMPLE
    ./scripts/Export-aDBAFleetReport.ps1 -InstancesFile C:\aDBA\instances.json -OutputDirectory C:\aDBA\report

.EXAMPLE
    ./scripts/Export-aDBAFleetReport.ps1 -CentralInstance CENTRAL01 -OutputDirectory C:\aDBA\report

.NOTES
    Exit codes: 0 every instance reported; 1 at least one was unreachable or has stopped
    reporting (pages are still written); 3 unexpected fatal error.
#>
[CmdletBinding(DefaultParameterSetName = 'File')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'File')][string]$InstancesFile,
    [Parameter(Mandatory = $true, ParameterSetName = 'Central')][string]$CentralInstance,
    [Parameter(ParameterSetName = 'Central')][string]$Database = 'aDBA',
    [Parameter(ParameterSetName = 'Central')][System.Management.Automation.PSCredential]$SqlCredential,
    [Parameter(ParameterSetName = 'Central')][switch]$TrustServerCertificate,
    [Parameter(Mandatory = $true)][string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'aDBAReportHtml.psm1') -Force
$reportScript = Join-Path -Path $PSScriptRoot -ChildPath 'Export-aDBAReport.ps1'
$brand = @{ ProductName = 'aDBA by SQLOPTIMISE'; QuickStartUrl = 'https://github.com/DEX-CON-ONE/aDBA/blob/main/QUICKSTART.md' }

function Get-OptionalValue {
    <# Property value, or $null when the JSON object does not have it. #>
    [CmdletBinding()]
    param([object]$InputObject, [string]$Name)
    if ($null -eq $InputObject) { return $null }
    $p = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function Get-EnvFileCredential {
    <# Builds a PSCredential from a KEY=VALUE file without echoing the password. #>
    [CmdletBinding()]
    param([string]$Path, [string]$UserName, [string]$Key)
    $secure = [System.Security.SecureString]::new()
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line.StartsWith("$Key=")) {
            foreach ($ch in $line.Substring($Key.Length + 1).ToCharArray()) { $secure.AppendChar($ch) }
            break
        }
    }
    if ($secure.Length -eq 0) { throw "$Key was not found in $Path" }
    return [System.Management.Automation.PSCredential]::new($UserName, $secure)
}

function ConvertTo-SummaryTable {
    <# Rows of a summary as the table adba.usp_health_report would return. Missing values are DBNull. #>
    [CmdletBinding()]
    param([object[]]$Row, [string[]]$Column)
    $t = [System.Data.DataTable]::new()
    foreach ($c in $Column) { [void]$t.Columns.Add($c, [object]) }
    foreach ($r in $Row) {
        if ($null -eq $r) { continue }
        $n = $t.NewRow()
        foreach ($c in $Column) {
            $v = Get-OptionalValue -InputObject $r -Name $c
            # PowerShell 7 already turns JSON times into dates; 5.1 leaves them as text.
            if ($v -is [string] -and $c -like '*_utc') { $v = [datetime]::Parse($v, [System.Globalization.CultureInfo]::InvariantCulture) }
            if ($null -ne $v) { $n[$c] = $v }
        }
        $t.Rows.Add($n)
    }
    return , $t
}

function ConvertTo-SummaryDataSet {
    <# A stored summary in the shape ConvertTo-HealthReportHtml renders. #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Summary)
    $get = { param($n) @(Get-OptionalValue -InputObject $Summary -Name $n) }
    $ds = [System.Data.DataSet]::new()
    $ds.Tables.Add((ConvertTo-SummaryTable -Row (& $get 'score') -Column generated_utc, health_score, health_grade, emergency_count, critical_count, warning_count, info_count, checks_evaluated))
    $ds.Tables[0].Rows[0]['generated_utc'] = [datetime]$Summary.generated_utc
    $ds.Tables.Add((ConvertTo-SummaryTable -Row (& $get 'findings') -Column canon_ref, check_name, domain, severity, check_status, check_value, baseline_threshold, detects, last_evaluated_utc, last_ok_utc))
    $ds.Tables.Add((ConvertTo-SummaryTable -Row (& $get 'fixes') -Column action_code, tier, trigger_ref, outcome, actor, started_utc, completed_utc, duration_ms, error_text))
    $ds.Tables.Add((ConvertTo-SummaryTable -Row (& $get 'approvals') -Column approval_id, action_code, incident_summary, incident_severity, requested_utc, expires_utc, waiting_minutes))
    $ds.Tables.Add((ConvertTo-SummaryTable -Row (& $get 'baselines') -Column baseline_grains_total, baseline_grains_mature))
    $ds.Tables.Add((ConvertTo-SummaryTable -Row (& $get 'queue') -Column outbound_pending_count, outbound_oldest_pending_age_min, outbound_failed_count, queue_pending_count, queue_stuck_count))
    $ds.Tables.Add((ConvertTo-SummaryTable -Row (& $get 'gaps') -Column gap, detail))
    return , $ds
}

function Get-ServerPageName {
    <# A file name for a server: its own name where possible, made unique where characters were replaced. #>
    [CmdletBinding()]
    param([string]$Name)
    $safe = ($Name -replace '[^A-Za-z0-9_-]', '-').ToLowerInvariant()
    if ($safe -ceq $Name.ToLowerInvariant() -and $safe -ne 'index') { return "$safe.html" }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Name.ToUpperInvariant())) } finally { $sha.Dispose() }
    return $safe + '-' + [System.BitConverter]::ToString($hash, 0, 3).Replace('-', '').ToLowerInvariant() + '.html'
}

function Export-CentralPage {
    <# Writes the pages from a central server. Returns how many servers have stopped reporting. #>
    [CmdletBinding()]
    param([hashtable]$Sql, [string]$Directory)
    $role = Invoke-aDBASqlQuery @Sql -Query "SELECT config_value FROM adba.config WHERE config_key = N'node_role'"
    if (-not $role -or $role.config_value -ne 'central') { throw "$($Sql.SqlInstance) is not a central aDBA server. See docs/central-view.md." }

    $rows = @(Invoke-aDBASqlQuery @Sql -Query @'
SELECT v.*, s.summary_json FROM adba.vw_fleet_status v
LEFT JOIN adba.fleet_instance_state s ON s.sql_instance = v.sql_instance
'@)
    $scores = @{}
    foreach ($d in Invoke-aDBASqlQuery @Sql -Query 'SELECT sql_instance, day_utc, last_score FROM adba.fleet_score_day WHERE day_utc >= DATEADD(DAY, -13, CONVERT(DATE, SYSUTCDATETIME())) ORDER BY day_utc') {
        if (-not $scores.ContainsKey($d.sql_instance)) { $scores[$d.sql_instance] = [System.Collections.Generic.List[object]]::new() }
        $scores[$d.sql_instance].Add([pscustomobject]@{ Day = ([datetime]$d.day_utc).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture); Score = $d.last_score })
    }
    # The clock that wrote these times is the central server's, not this computer's.
    $clock = Invoke-aDBASqlQuery @Sql -Query @'
SELECT now_utc = SYSUTCDATETIME(),
       receiver_utc = TRY_CONVERT(DATETIME2 (3), (SELECT config_value FROM adba.config WHERE config_key = N'rollup_receiver_last_seen_utc'), 126),
       path_alert = (SELECT NULLIF(config_value, N'') FROM adba.config WHERE config_key = N'rollup_path_alert_utc'),
       remote_servers = (SELECT COUNT(*) FROM adba.instance WHERE hmac_key_id <> 'local' AND approved = 1)
'@
    $now = [datetime]$clock.now_utc

    $servers = @(foreach ($r in $rows) {
        $stopped = $r.monitoring_status -eq 'stopped'
        $history = @(); if ($scores.ContainsKey($r.sql_instance)) { $history = $scores[$r.sql_instance].ToArray() }
        $findings = @(); $url = $null
        if ($r.summary_json -and $r.monitoring_status -ne 'pending_approval') {
            # The detail comes from another machine. If it cannot be shown, that is one server's problem, not every server's.
            try {
                $summary = $r.summary_json | ConvertFrom-Json
                $findings = @(Get-OptionalValue -InputObject $summary -Name 'findings' | Where-Object { $null -ne $_ } | ForEach-Object {
                    $severity = [string](Get-OptionalValue -InputObject $_ -Name 'severity')
                    [pscustomobject]@{
                        Severity = $(if ($severity -in 'Emergency', 'Critical', 'Warning', 'Info') { $severity } else { 'Warning' })
                        Title    = (Get-ReportCheckTitle -CheckName ([string](Get-OptionalValue -InputObject $_ -Name 'check_name')) -CanonRef ([string](Get-OptionalValue -InputObject $_ -Name 'canon_ref')))
                    } })
                $notice = ''
                if ($stopped) { $notice = "This server has stopped reporting. What you see is from its last summary, $(Format-ReportAge -Minutes $r.minutes_since_report) ago." }
                elseif ($r.monitoring_status -eq 'checks_stopped') { $notice = 'This server is reporting, but its checks have stopped, so its findings are not being refreshed. Check SQL Server Agent there.' }
                $page = ConvertTo-HealthReportHtml -Data (ConvertTo-SummaryDataSet -Summary $summary) -ScoreHistory $history -SqlInstance $r.sql_instance `
                    -DisplayName $r.display_name -Brand $brand -FleetUrl 'index.html' -ApprovalsUrl $r.approvals_url -StoppedNotice $notice -Central
                $url = Get-ServerPageName -Name $r.sql_instance
                Set-Content -LiteralPath (Join-Path -Path $Directory -ChildPath $url) -Value $page -Encoding UTF8
            }
            catch {
                Write-Warning "$($r.sql_instance): its last summary could not be shown ($($_.Exception.Message))"
                $url = $null
                $findings = @([pscustomobject]@{ Severity = 'Warning'; Title = 'Its last summary could not be read' })
            }
        }
        [pscustomobject]@{
            Name = $r.display_name; Unreachable = $stopped; Status = $r.monitoring_status; Environment = $r.environment; MutedUntilUtc = $r.muted_until_utc
            KeyId = $r.hmac_key_id; Score = $r.health_score; Grade = $r.health_grade; Findings = $findings
            PendingApprovals = [int]$r.pending_approvals; History = $history; OutboundPending = [int]$r.outbound_pending
            OutboundOldestMinutes = $r.outbound_oldest_minutes; LastSuccessUtc = $r.last_heartbeat_utc; ReportUrl = $url
        }
    })
    $centralNotice = ''
    if ($clock.remote_servers -gt 0 -and ($null -eq $clock.receiver_utc -or $clock.receiver_utc -lt $now.AddMinutes(-5))) {
        $centralNotice = 'Its receiver was last seen ' + $(if ($clock.receiver_utc) { (Format-ReportAge -Minutes ($now - [datetime]$clock.receiver_utc).TotalMinutes) + ' ago' } else { 'never' }) +
            '. Servers shown as stopped may be fine. Restart Start-aDBARollupReceiver.ps1.'
    }
    elseif ($clock.path_alert) {
        $centralNotice = 'No server is getting through, although the receiver is running. Check its certificate, the proxy in front of it, its key file and the network.'
    }
    $html = ConvertTo-FleetReportHtml -Server $servers -GeneratedUtc $now -Brand $brand -CentralNotice $centralNotice -Central
    Set-Content -LiteralPath (Join-Path -Path $Directory -ChildPath 'index.html') -Value $html -Encoding UTF8

    # Pages this script wrote earlier for a server that is no longer shown. Other files are left alone.
    $list = Join-Path -Path $Directory -ChildPath 'central-pages.json'
    $current = @($servers | Where-Object { $_.ReportUrl } | ForEach-Object { $_.ReportUrl })
    if (Test-Path -LiteralPath $list) {
        foreach ($old in @(Get-Content -LiteralPath $list -Raw | ConvertFrom-Json) | Where-Object { $_ -match '^[a-z0-9_-]+\.html$' -and $_ -ne 'index.html' -and $_ -notin $current }) {
            Remove-Item -LiteralPath (Join-Path -Path $Directory -ChildPath $old) -Force -ErrorAction SilentlyContinue
        }
    }
    Set-Content -LiteralPath $list -Value (ConvertTo-Json -InputObject $current) -Encoding UTF8
    $down = @($servers | Where-Object { $_.Unreachable }).Count
    Write-Host ("{0} servers, {1} stopped reporting. Page: {2}" -f $servers.Count, $down, (Join-Path -Path $Directory -ChildPath 'index.html'))
    return $down
}

$exitCode = 0
try {
    if ($PSCmdlet.ParameterSetName -eq 'Central') {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'aDBASql.psm1') -Force
        Set-aDBACertificateTrust -TrustServerCertificate $TrustServerCertificate
        if (-not (Test-Path -LiteralPath $OutputDirectory)) { [void](New-Item -ItemType Directory -Path $OutputDirectory -Force) }
        $sql = @{ SqlInstance = $CentralInstance; Database = $Database }
        if ($SqlCredential) { $sql.SqlCredential = $SqlCredential }
        if ((Export-CentralPage -Sql $sql -Directory (Resolve-Path -LiteralPath $OutputDirectory).ProviderPath) -gt 0) { $exitCode = 1 }
        exit $exitCode
    }

    $InstancesFile = (Resolve-Path -LiteralPath $InstancesFile).ProviderPath
    if (-not (Test-Path -LiteralPath $OutputDirectory)) { [void](New-Item -ItemType Directory -Path $OutputDirectory -Force) }
    $OutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory).ProviderPath
    $statePath = Join-Path -Path $OutputDirectory -ChildPath 'fleet-state.json'

    # Assigned before wrapping in @(): Windows PowerShell 5.1 emits a JSON array as one object.
    $parsed = Get-Content -LiteralPath $InstancesFile -Raw | ConvertFrom-Json
    $instances = @($parsed)
    $oldState = $null
    if (Test-Path -LiteralPath $statePath) {
        try { $oldState = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json }
        catch { Write-Warning "Ignoring unreadable state file: $statePath" }
    }

    $state = [ordered]@{}
    $servers = @(foreach ($inst in $instances) {
        $slug = [string]$inst.slug
        if ($slug -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]*$' -or $slug -eq 'index') { throw "Invalid slug '$slug': use letters, digits, - and _ (not 'index')." }
        $result = $null
        try {
            $reportArgs = @{
                SqlInstance = [string]$inst.server; Database = [string]$inst.db; PassThru = $true; FleetUrl = 'index.html'
                DisplayName = [string]$inst.name; OutputPath = (Join-Path -Path $OutputDirectory -ChildPath "$slug.html")
            }
            $approvalsUrl = Get-OptionalValue -InputObject $inst -Name 'approvalsUrl'
            if ($approvalsUrl) { $reportArgs.ApprovalsUrl = [string]$approvalsUrl }
            if ((Get-OptionalValue -InputObject $inst -Name 'trustServerCertificate') -eq $true) { $reportArgs.TrustServerCertificate = $true }
            $envFile = Get-OptionalValue -InputObject $inst -Name 'envFile'
            if ($envFile) {
                $envPath = [System.IO.Path]::Combine((Split-Path -Path $InstancesFile -Parent), [string]$envFile)
                $reportArgs.SqlCredential = Get-EnvFileCredential -Path $envPath -UserName ([string]$inst.user) -Key ([string]$inst.passwordKey)
            }
            # Called in-process: a nested pwsh has been seen to hang under Task Scheduler.
            $result = & $reportScript @reportArgs
        }
        catch { Write-Warning ("{0}: {1}" -f $inst.name, $_.Exception.Message) }

        if ($result) {
            $state[$slug] = [pscustomobject]@{
                LastSuccessUtc = $result.GeneratedUtc.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
                LastGoodScore = $result.HealthScore; LastGoodGrade = $result.HealthGrade
                LastGoodFindings = $result.OpenFindingCount; LastGoodReport = "$slug.html"
            }
            [pscustomobject]@{
                Name = [string]$inst.name; Unreachable = $false; Score = $result.HealthScore; Grade = $result.HealthGrade
                Findings = $result.Findings; PendingApprovals = $result.PendingApprovals; History = $result.ScoreHistory
                OutboundPending = $result.OutboundPending; OutboundOldestMinutes = $result.OutboundOldestMinutes
                LastSuccessUtc = $result.GeneratedUtc; ReportUrl = "$slug.html"
            }
            continue
        }

        $exitCode = 1
        $last = Get-OptionalValue -InputObject $oldState -Name $slug
        if ($last) { $state[$slug] = $last }
        $seen = Get-OptionalValue -InputObject $last -Name 'LastSuccessUtc'
        if ($seen -is [string] -and $seen) {
            $seen = [datetime]::Parse($seen, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        }
        if ($seen -is [datetime]) { $seen = $seen.ToUniversalTime() } else { $seen = $null }
        $url = $null
        if (Test-Path -LiteralPath (Join-Path -Path $OutputDirectory -ChildPath "$slug.html")) { $url = "$slug.html" }
        [pscustomobject]@{
            Name = [string]$inst.name; Unreachable = $true; Score = (Get-OptionalValue -InputObject $last -Name 'LastGoodScore')
            Grade = (Get-OptionalValue -InputObject $last -Name 'LastGoodGrade'); Findings = @(); PendingApprovals = 0; History = @()
            OutboundPending = 0; OutboundOldestMinutes = $null; LastSuccessUtc = $seen; ReportUrl = $url
        }
    })

    $html = ConvertTo-FleetReportHtml -Server $servers -GeneratedUtc ([datetime]::UtcNow) -Brand $brand
    Set-Content -LiteralPath (Join-Path -Path $OutputDirectory -ChildPath 'index.html') -Value $html -Encoding UTF8
    ConvertTo-Json -InputObject $state -Depth 5 | Set-Content -LiteralPath $statePath -Encoding UTF8
    $down = @($servers | Where-Object { $_.Unreachable }).Count
    Write-Host ("{0} of {1} instances reported. Page: {2}" -f ($servers.Count - $down), $servers.Count, (Join-Path -Path $OutputDirectory -ChildPath 'index.html'))
}
catch {
    Write-Host ("Export-aDBAFleetReport failed: {0}" -f $_.Exception.Message) -ForegroundColor Red
    $exitCode = 3
}
exit $exitCode
