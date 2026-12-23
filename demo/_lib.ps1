<#
.SYNOPSIS
    Shared helpers for the aDBA end-to-end demo drivers.

.DESCRIPTION
    Dot-sourced by every demo .ps1. Provides:
      * Write-Step           - banner narration for the walkthrough.
      * Get-DemoSqlcmdPath    - resolve the sqlcmd.exe used by the demo.
      * Invoke-DemoSql        - run a demo .sql FILE or inline query via sqlcmd against
                                aDBA_demo (default), passing -v TargetDb and refusing 'aDBA'.
      * Get-DemoSmtp4Dev      - read captured email from the smtp4dev REST API.

    Pure on dot-source: defining these functions opens no connection. The guard
    (demo/_guard.ps1) must be dot-sourced first; Invoke-DemoSql re-asserts the target.

    NO SECRETS live here. Connection uses Integrated Security (least-priv), matching
    the product sender/endpoint scripts.
#>

Set-StrictMode -Version Latest

# Default tool/endpoint locations for the demo host (overridable per call / via env).
$script:DemoSqlcmdDefault = 'C:\Program Files\Microsoft SQL Server\Client SDK\ODBC\170\Tools\Binn\sqlcmd.exe'
$script:DemoSmtp4DevApiDefault = 'http://localhost:5050'

function Write-Step {
    <#
    .SYNOPSIS
        Print a labelled banner so the walkthrough narrates itself.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,
        [string]$Detail
    )
    $bar = '=' * 78
    Write-Host ''
    Write-Host $bar -ForegroundColor Cyan
    Write-Host "  $Message" -ForegroundColor Cyan
    if ($Detail) { Write-Host "  $Detail" -ForegroundColor DarkCyan }
    Write-Host $bar -ForegroundColor Cyan
}

function Get-DemoSqlcmdPath {
    <#
    .SYNOPSIS
        Resolve the sqlcmd.exe to use (env ADBA_DEMO_SQLCMD > known path > PATH).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $candidates = @(
        $env:ADBA_DEMO_SQLCMD,
        $script:DemoSqlcmdDefault
    ) | Where-Object { $_ }

    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }

    $onPath = Get-Command 'sqlcmd.exe' -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }

    throw "sqlcmd.exe not found. Set ADBA_DEMO_SQLCMD or install the ODBC client tools at '$script:DemoSqlcmdDefault'."
}

function Invoke-DemoSql {
    <#
    .SYNOPSIS
        Run a demo .sql file (or inline query) against aDBA_demo via sqlcmd.

    .DESCRIPTION
        Refuses the live 'aDBA' (calls Assert-aDBADemoTarget). Passes the resolved
        target as the sqlcmd scripting variable TargetDb so the .sql guard + DML can
        scope to it. Uses -b so a SQL error (including the guard THROW) returns a
        non-zero exit code that this function surfaces as a terminating error.

    .PARAMETER SqlInstance
        Target instance, e.g. 'HOST\INSTANCE'.

    .PARAMETER Database
        Database to connect to. Default 'aDBA_demo'. Never 'aDBA'.

    .PARAMETER InputFile
        Path to a .sql file to run (mutually exclusive with -Query).

    .PARAMETER Query
        Inline T-SQL to run (mutually exclusive with -InputFile).

    .PARAMETER SqlcmdVar
        Optional extra sqlcmd scripting variables (name=value), passed as additional
        -v args. TargetDb is always passed automatically. Used by the worker-guard
        (demo/_worker_guard.sql) to thread ExpectedTriggerRef. Values are validated to
        a safe name=value shape so nothing odd lands on the sqlcmd command line.
    #>
    [CmdletBinding(DefaultParameterSetName = 'File')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$SqlInstance,
        [string]$Database = 'aDBA_demo',
        [Parameter(Mandatory, ParameterSetName = 'File')][string]$InputFile,
        [Parameter(Mandatory, ParameterSetName = 'Query')][string]$Query,
        [string[]]$SqlcmdVar = @()
    )

    $target = Assert-aDBADemoTarget -Database $Database
    $sqlcmd = Get-DemoSqlcmdPath

    # -b : fail on SQL error; -V 1 : flag elevation; -r 1 : errors to stderr.
    $commonArgs = @(
        '-S', $SqlInstance,
        '-d', $target,
        '-E',                       # Integrated Security (no password handled here)
        '-b',
        '-V', '1',
        '-v', "TargetDb=$target"
    )

    foreach ($v in $SqlcmdVar) {
        if ($v -notmatch '^[A-Za-z_][A-Za-z0-9_]*=.*$') {
            throw "Invalid sqlcmd variable '$v' (expected name=value)."
        }
        $commonArgs += @('-v', $v)
    }

    if ($PSCmdlet.ParameterSetName -eq 'File') {
        if (-not (Test-Path -LiteralPath $InputFile)) {
            throw "Demo SQL file not found: $InputFile"
        }
        $allArgs = $commonArgs + @('-i', $InputFile)
    }
    else {
        $allArgs = $commonArgs + @('-Q', $Query)
    }

    Write-Host "[sql] $sqlcmd -S $SqlInstance -d $target $(if ($InputFile) { "-i $InputFile" } else { '-Q (inline)' })" -ForegroundColor DarkGray

    $output = & $sqlcmd @allArgs 2>&1
    $exit = $LASTEXITCODE
    $output | ForEach-Object { Write-Host $_ }

    if ($exit -ne 0) {
        throw "sqlcmd failed (exit $exit) running against '$target' on '$SqlInstance'. See output above."
    }

    return ($output | Out-String)
}

function Get-DemoSmtp4Dev {
    <#
    .SYNOPSIS
        Read captured messages from the smtp4dev REST API for the demo.

    .DESCRIPTION
        smtp4dev exposes a REST API (default http://localhost:5050). This returns the
        most-recent N message summaries, and (optionally) the full source/body of the
        latest message so the runbook can extract the Approve/Deny/Ack magic-link URLs.

    .PARAMETER ApiBase
        smtp4dev base URL. Default http://localhost:5050 (override via ADBA_DEMO_SMTP4DEV_API).

    .PARAMETER Count
        How many recent message summaries to return.

    .PARAMETER IncludeLatestBody
        Also fetch the raw source of the newest message (for URL extraction).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$ApiBase = ($env:ADBA_DEMO_SMTP4DEV_API ? $env:ADBA_DEMO_SMTP4DEV_API : $script:DemoSmtp4DevApiDefault),
        [int]$Count = 10,
        [switch]$IncludeLatestBody
    )

    $base = $ApiBase.TrimEnd('/')
    $listUrl = "$base/api/messages?sortColumn=receivedDate&sortIsDescending=true&pageSize=$Count"

    $list = Invoke-RestMethod -Method Get -Uri $listUrl -ErrorAction Stop

    # smtp4dev returns either an array or a paged object {results:[...]} per version.
    $messages = if ($list.PSObject.Properties.Name -contains 'results') { $list.results } else { $list }

    $latestSource = $null
    if ($IncludeLatestBody -and $messages -and @($messages).Count -gt 0) {
        $id = @($messages)[0].id
        $latestSource = Invoke-RestMethod -Method Get -Uri "$base/api/messages/$id/source" -ErrorAction SilentlyContinue
    }

    return [pscustomobject]@{
        ApiBase      = $base
        Count        = @($messages).Count
        Messages     = $messages
        LatestSource = $latestSource
    }
}
