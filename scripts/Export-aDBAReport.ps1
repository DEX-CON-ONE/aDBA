<#
.SYNOPSIS
    Renders adba.usp_health_report to a self-contained daily HTML report.

.DESCRIPTION
    Calls the installed aDBA instance's adba.usp_health_report proc
    and renders its ordered result sets - health score,
    open findings, remediations, pending approvals, baseline maturity,
    notification/queue health and monitoring gaps - into ONE self-contained HTML file: inline CSS,
    zero JavaScript, zero external assets, light and dark modes. A second read-only
    query adds 14 days of history per check (score trend, check grid, how long each
    finding has been open); if it fails, the page is still produced without them.
    The HTML itself lives in aDBAReportHtml.psm1, shared with Export-aDBAFleetReport.ps1.

    Read-only: this script only SELECTs. No telemetry: the only network connection it
    ever opens is the SQL connection to -SqlInstance.

.PARAMETER SqlInstance
    Target instance. Defaults to $env:ADBA_SQL_INSTANCE; errors when neither is set.

.PARAMETER Database
    The aDBA product database. Default 'aDBA'.

.PARAMETER SqlCredential
    Optional PSCredential for SQL authentication. Windows integrated auth is used
    when omitted.

.PARAMETER TrustServerCertificate
    Connect even when the server's certificate cannot be verified, for example a self-signed
    one. Connections are always encrypted, and the certificate is checked unless this is given
    or the server is this machine. Prefer installing a trusted certificate on the server.

.PARAMETER OutputPath
    Path for the HTML report. Default: .\aDBA-Report-<instance>-<yyyyMMdd-HHmm>.html
    in the current directory.

.PARAMETER RemediationLookbackHours
    Passed through to adba.usp_health_report's @RemediationLookbackHours (default 24).

.PARAMETER PassThru
    Also emit the parsed report as a [pscustomobject] on the pipeline (in addition
    to writing the HTML file), for scripting / the daily digest to consume.

.PARAMETER ApprovalsUrl
    Optional http(s) URL of this instance's browser approvals dashboard
    (Start-aDBAApprovalEndpoint.ps1's GET /approvals route). When supplied,
    the approvals notice links to it.

.PARAMETER FleetUrl
    Optional link back to the all-servers page, normally 'index.html'.

.PARAMETER DisplayName
    Optional friendly name shown as the page heading instead of -SqlInstance.

.EXAMPLE
    ./scripts/Export-aDBAReport.ps1 -SqlInstance 'HOST\INSTANCE'

.EXAMPLE
    ./scripts/Export-aDBAReport.ps1 -SqlInstance 'host,1433' -SqlCredential (Get-Credential) -OutputPath report.html

.NOTES
    Exit codes: 0 success; 2 could not connect/login/find the database; 3 unexpected
    fatal error. Mirrors Invoke-aDBAAudit.ps1's exit-code contract.
#>

[CmdletBinding()]
param(
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,

    [string]$Database = 'aDBA',

    [System.Management.Automation.PSCredential]$SqlCredential,

    # Accept a certificate this machine cannot verify (self-signed test servers).
    [switch]$TrustServerCertificate,

    [string]$OutputPath,

    [int]$RemediationLookbackHours = 24,

    [switch]$PassThru,

    [string]$ApprovalsUrl,

    [string]$FleetUrl,

    [string]$DisplayName
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ([string]::IsNullOrWhiteSpace($SqlInstance)) {
    Write-Host 'Pass -SqlInstance or set ADBA_SQL_INSTANCE.' -ForegroundColor Red
    Write-Host "Usage: ./scripts/Export-aDBAReport.ps1 -SqlInstance 'HOST\INSTANCE' [-SqlCredential (Get-Credential)] [-OutputPath report.html]"
    exit 2
}

if ($PSScriptRoot) {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'aDBASql.psm1') -Force
    Set-aDBACertificateTrust -TrustServerCertificate $TrustServerCertificate
}
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'aDBAReportHtml.psm1') -Force

# ---------------------------------------------------------------------------
# Same owner-editable branding block as Invoke-aDBAAudit.ps1, so a rebrand only
# ever needs editing in two obvious places.
# ---------------------------------------------------------------------------
$BrandLinks = @{
    ProductName   = 'aDBA by SQLOPTIMISE'
    QuickStartUrl = 'https://github.com/DEX-CON-ONE/aDBA/blob/main/QUICKSTART.md'
    ConsultEmail  = 'info@sqloptimise.com'
    ConsultUrl    = ''
}

# Per-day state of every enabled check for the last 14 days, plus when each last passed.
# Read-only, and separate from the proc so the page also works against an aDBA database
# whose installed usp_health_report predates it.
$HistoryQuery = @'
SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
WITH span AS
(
    SELECT check_id, first_seen_utc = MIN(snapshot_time),
           last_ok_utc = MAX(CASE WHEN check_status = 'OK' THEN snapshot_time END)
    FROM dbo.sqlwatch_logger_check WHERE sql_instance = @inst GROUP BY check_id
),
recent AS
(
    SELECT check_id, check_status, day_utc = CONVERT(DATE, snapshot_time),
           rn = ROW_NUMBER() OVER (PARTITION BY check_id, CONVERT(DATE, snapshot_time) ORDER BY snapshot_time DESC),
           worst = MAX(CASE check_status WHEN 'CRITICAL' THEN 3 WHEN 'WARNING' THEN 2 WHEN 'OK' THEN 1 ELSE 0 END)
                   OVER (PARTITION BY check_id, CONVERT(DATE, snapshot_time))
    FROM dbo.sqlwatch_logger_check
    WHERE sql_instance = @inst AND snapshot_time >= DATEADD(DAY, -13, CONVERT(DATE, SYSUTCDATETIME()))
)
SELECT r.check_id, m.canon_ref, m.domain, m.severity, cfg.check_name, r.day_utc,
       last_status = r.check_status,
       worst_status = CASE r.worst WHEN 3 THEN 'CRITICAL' WHEN 2 THEN 'WARNING' WHEN 1 THEN 'OK' ELSE 'UNKNOWN' END,
       s.last_ok_utc, s.first_seen_utc
FROM recent r
JOIN dbo.sqlwatch_config_check cfg ON cfg.check_id = r.check_id AND cfg.check_enabled = 1
JOIN span s ON s.check_id = r.check_id
CROSS APPLY
(
    SELECT TOP (1) cm.canon_ref, cm.domain, cm.severity
    FROM adba.check_meta cm
    WHERE cm.enabled = 1
      AND (cm.check_id = r.check_id OR (cfg.check_template_id IS NOT NULL AND cm.check_template_id = cfg.check_template_id))
    ORDER BY CASE WHEN cm.check_id = r.check_id THEN 0 ELSE 1 END
) m
WHERE r.rn = 1
ORDER BY m.canon_ref, r.check_id, r.day_utc;
'@

# ===========================================================================
# MAIN
# ===========================================================================
$exitCode = 0
$conn = $null
try {
    $useSqlAuth = ($SqlCredential -and $SqlCredential -ne [System.Management.Automation.PSCredential]::Empty)

    try {
        if ($useSqlAuth) {
            # SQL auth: the password reaches the driver as a SqlCredential OBJECT,
            # never embedded in the connection string (same pattern as Invoke-aDBAAudit.ps1).
            $connStr = "Server=$SqlInstance;Database=$Database;Application Name=aDBA-Report;Connect Timeout=15;" + (Get-aDBAConnectionSecurity -SqlInstance $SqlInstance)
            $securePw = $SqlCredential.Password.Copy()
            $securePw.MakeReadOnly()
            $driverCred = [System.Data.SqlClient.SqlCredential]::new($SqlCredential.UserName, $securePw)
            $conn = [System.Data.SqlClient.SqlConnection]::new($connStr, $driverCred)
        }
        else {
            $connStr = (Get-aDBAConnectionString -SqlInstance $SqlInstance -Database $Database -ApplicationName 'aDBA-Report') + ';Connect Timeout=15'
            $conn = [System.Data.SqlClient.SqlConnection]::new($connStr)
        }
        $conn.Open()
    }
    catch {
        $failureKind = Get-aDBASqlErrorKind -Exception $_.Exception
        Write-Host ''
        Write-Host ("Could not connect to '{0}': {1}" -f $SqlInstance, $_.Exception.Message) -ForegroundColor Red
        if ($failureKind -eq 'auth') {
            Write-Host '  * Login failed: check the username/password, or try -SqlCredential (Get-Credential) with a SQL login.'
        }
        elseif ($failureKind -eq 'database') {
            Write-Host ("  * The database '{0}' was not found, or your login has no access to it." -f $Database)
        }
        elseif ($failureKind -eq 'certificate') {
            Write-Host "  * The server's certificate could not be verified. Install a trusted certificate on the server, or for a test server add -TrustServerCertificate."
        }
        exit 2
    }

    # -------------------------------------------------------------------
    # Call the proc, materialise ALL ordered result sets via a DataSet
    # (System.Data.SqlClient.SqlDataAdapter.Fill(DataSet) is the standard
    # multi-result-set capture pattern — each SELECT lands in Tables[N] in
    # call order, matching the proc's documented ordering).
    # -------------------------------------------------------------------
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = 'EXEC adba.usp_health_report @RemediationLookbackHours = @lookback;'
    $cmd.CommandTimeout = 60
    [void]$cmd.Parameters.AddWithValue('@lookback', $RemediationLookbackHours)

    $dataSet = [System.Data.DataSet]::new()
    $adapter = [System.Data.SqlClient.SqlDataAdapter]::new($cmd)
    [void]$adapter.Fill($dataSet)

    if ($dataSet.Tables.Count -lt 6) {
        throw ("adba.usp_health_report returned {0} result set(s), expected at least 6. Is the installed DACPAC up to date?" -f $dataSet.Tables.Count)
    }

    $history = [System.Data.DataTable]::new()
    try {
        $histCmd = $conn.CreateCommand()
        $histCmd.CommandText = $HistoryQuery
        $histCmd.CommandTimeout = 60
        [void][System.Data.SqlClient.SqlDataAdapter]::new($histCmd).Fill($history)
    }
    catch {
        Write-Warning ("Check history is unavailable, so the page has no trend or check grid: {0}" -f $_.Exception.Message)
        $history = [System.Data.DataTable]::new()
    }

    $html = ConvertTo-HealthReportHtml -Data $dataSet -History $history -SqlInstance $SqlInstance -Brand $BrandLinks `
        -ApprovalsUrl $ApprovalsUrl -FleetUrl $FleetUrl -DisplayName $DisplayName

    if (-not $OutputPath) {
        $safeInstance = ($SqlInstance -replace '[\\/:,]', '_')
        $OutputPath = ".\aDBA-Report-$safeInstance-$(Get-Date -Format 'yyyyMMdd-HHmm').html"
    }
    Set-Content -LiteralPath $OutputPath -Value $html -Encoding UTF8

    $scoreRow = $dataSet.Tables[0].Rows[0]
    Write-Host ''
    Write-Host ("Health score: {0}/100 ({1})" -f $scoreRow['health_score'], $scoreRow['health_grade']) -ForegroundColor Cyan
    Write-Host ("Open findings: {0}   Pending approvals: {1}   Report: {2}" -f `
        $dataSet.Tables[1].Rows.Count, $dataSet.Tables[3].Rows.Count, $OutputPath) -ForegroundColor Cyan
    Write-Host ''

    if ($PassThru) {
        $queueRow = $dataSet.Tables[5].Rows[0]
        [pscustomobject]@{
            SqlInstance      = $SqlInstance
            HealthScore      = [int]$scoreRow['health_score']
            HealthGrade      = [string]$scoreRow['health_grade']
            OpenFindingCount = $dataSet.Tables[1].Rows.Count
            PendingApprovals = $dataSet.Tables[3].Rows.Count
            OutputPath       = $OutputPath
            GeneratedUtc     = [datetime]$scoreRow['generated_utc']
            Findings         = @($dataSet.Tables[1].Rows | ForEach-Object {
                [pscustomobject]@{ Severity = [string]$_['severity']; Title = (Get-ReportCheckTitle -CheckName $_['check_name'] -CanonRef $_['canon_ref']) } })
            ScoreHistory     = @(Get-ReportScoreHistory -History $history -CurrentScore ([int]$scoreRow['health_score']))
            OutboundPending  = [long]$queueRow['outbound_pending_count']
            OutboundOldestMinutes = Get-ReportField -Row $queueRow -Name 'outbound_oldest_pending_age_min'
        }
    }
}
catch {
    Write-Host ''
    Write-Host ("Export-aDBAReport failed: {0}" -f $_.Exception.Message) -ForegroundColor Red
    $exitCode = 3
}
finally {
    if ($conn) { $conn.Dispose() }
}

exit $exitCode
