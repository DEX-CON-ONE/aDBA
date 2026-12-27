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
    (the Changes page of Start-aDBAApp.ps1). When supplied,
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
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'aDBAAppData.psm1') -Force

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

    $health = Get-aDBAHealthData -Connection $conn -RemediationLookbackHours $RemediationLookbackHours
    foreach ($w in $health.Warnings) { Write-Warning $w }
    $dataSet = $health.Report
    $history = $(if ($health.History) { , $health.History } else { , [System.Data.DataTable]::new() })

    $html = ConvertTo-HealthReportHtml -Data $dataSet -History $history -SqlInstance $SqlInstance -Brand $BrandLinks `
        -ApprovalsUrl $ApprovalsUrl -FleetUrl $FleetUrl -DisplayName $DisplayName -Changes $health.Changes -Protection $health.Protection -FailedJobs $health.FailedJobs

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
