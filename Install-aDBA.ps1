<#
.SYNOPSIS
    Non-interactive, idempotent installer for the aDBA automated-DBA product.

.DESCRIPTION
    Install-aDBA publishes the aDBA DACPAC to a target SQL Server and then makes the
    instance self-run: it probes the platform (box / EC2 / Azure SQL MI), SQL Agent and
    Database Mail availability and the data drives, writes those facts into adba.config,
    optionally installs the external tool dependencies (First Responder Kit sp_Blitz*,
    Ola Hallengren's Maintenance Solution, sp_WhoIsActive), and creates the idempotent
    'aDBA - ' Agent jobs that drive the detection + remediation loop.

    No PowerShell modules are required for the default path: all server interaction runs
    over System.Data.SqlClient (scripts/aDBASql.psm1, shipped with this repo) and the
    DACPAC publish uses sqlpackage. The dbatools module is only needed when you opt in
    with -UseDbatools or -InstallTools.

    Design goals (docs/operability-impl.md):
      * Non-interactive: no Read-Host; everything comes from -params or adba.config.
      * Idempotent: safe to re-run. Publish is a schema-compare upgrade; jobs are
        create-or-update; config writes are upserts.
      * Two publish back-ends: sqlpackage.exe (default, no module needed) OR dbatools
        (Publish-DbaDacPackage) when -UseDbatools is set.
      * No secrets persisted to adba.config (ADR-010). Credentials, when supplied, are
        a PSCredential used only for the live connection; the password never appears on
        a process command line or in any output.

.PARAMETER SqlInstance
    Target SQL Server instance (e.g. 'HOST\INSTANCE' or 'mymi.public.x.database.windows.net,3342').

.PARAMETER Database
    Target database name. Default 'aDBA'.

.PARAMETER ConfigPath
    Optional path to a JSON config file whose values are upserted into adba.config after
    publish (non-secret behaviour keys only). See aDBA-Configuration/aDBAConfig.json.

.PARAMETER DacpacPath
    Path to aDBA.dacpac. Defaults to sql/bin/Release/aDBA.dacpac relative to this script.

.PARAMETER SqlCredential
    Optional PSCredential for SQL authentication. Omit for integrated security.

.PARAMETER TrustServerCertificate
    Connect even when the server's certificate cannot be verified, for example a self-signed
    one. Connections are always encrypted, and the certificate is checked unless this is given
    or the server is this machine. It is also passed to
    the Notify job's sender. Prefer installing a trusted certificate on the server.

.PARAMETER UseDbatools
    Use dbatools (Publish-DbaDacPackage) instead of sqlpackage.exe to publish.

.PARAMETER SqlPackagePath
    Path to sqlpackage.exe. Defaults to $env:ADBA_SQLPACKAGE_PATH, then the dotnet-tool
    location, then PATH.

.PARAMETER InstallTools
    Install configured external tool dependencies (sp_Blitz / Ola / sp_WhoIsActive) via dbatools.

.PARAMETER SkipJobs
    Skip Agent-job creation (publish + config probe only).

.PARAMETER DetectionOnly
    Safety-first posture: after install, disable every SAFE_AUTO action in
    adba.action_catalog and set adba.config 'remediation_mode' = 'detect_only'.
    aDBA then detects and alerts only — every triggered fix is audited as 'blocked'
    instead of executing. Enable auto-fix later with
    ./scripts/Set-aDBAConfig.ps1 -RemediationMode auto_within_windows.

.PARAMETER LeastPrivilege
    Run the detection jobs as a limited login instead of as the administrator who installs.
    Creates 'aDBA_jobs', a disabled login nobody can connect with, and makes it the owner of
    every job that only watches. RemediationWorker, Housekeeping and RestoreTest keep the installing
    administrator as owner because they run fixes and delete old backup files, and so does
    Notify when Agent runs the sender. Give this switch again on every later run.

.PARAMETER SenderScriptPath
    Path the Notify Agent job uses for its CmdExec 'send' step (runs ON the SQL Server
    host under the Agent service account). Defaults to scripts/Send-aDBANotifications.ps1
    next to this installer. Override when the SQL host is a different machine and you
    have copied the scripts/ folder there.

.PARAMETER NodeRole
    This server's part in a central view of many servers (docs/central-view.md):
      standalone  on its own (the default for a new install)
      agent       sends a summary to a central server
      central     receives the summaries and shows every server
    Omit to keep the current role.

.PARAMETER WhatIf
    Dry-run: report intended actions without changing the target (read-only probes still run).

.EXAMPLE
    ./Install-aDBA.ps1 -SqlInstance 'HOST\INSTANCE' -SqlCredential (Get-Credential) -DetectionOnly
    # The stranger path: SQL auth, observe-and-alert only, no PowerShell modules needed.

.EXAMPLE
    ./Install-aDBA.ps1 -SqlInstance 'HOST\INSTANCE'

.EXAMPLE
    ./Install-aDBA.ps1 -SqlInstance 'mi.database.windows.net' -SqlCredential (Get-Credential) -InstallTools

.NOTES
    Exit codes (scriptable):
      0  success (including -WhatIf)
      2  prerequisite missing (DACPAC, sqlpackage, dbatools-when-requested)
      3  cannot connect / authentication failed
      4  DACPAC publish failed
      5  post-publish configuration failed (probe / config / posture)
      6  Agent job creation failed
#>
[CmdletBinding(SupportsShouldProcess = $true)]
# These parameters are consumed inside nested helper functions via script scope; the
# analyzer's PSReviewUnusedParameter flow analysis does not follow nested-function closures,
# so the suppressions below are correct (the parameters ARE used — see Publish-aDBADacpac,
# Install-aDBATools, Install-aDBAJobs, Invoke-aDBAQuery, Set-aDBARemediationPosture).
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'SqlCredential')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'DacpacPath')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'UseDbatools')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'SqlPackagePath')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'InstallTools')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'SkipJobs')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'DetectionOnly')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'LeastPrivilege')]
param(
    [Parameter(Mandatory = $true)]
    [string]$SqlInstance,

    [string]$Database = 'aDBA',

    [string]$ConfigPath,

    [string]$DacpacPath,

    [System.Management.Automation.PSCredential]$SqlCredential,

    # Accept a certificate this machine cannot verify (self-signed test servers).
    [switch]$TrustServerCertificate,

    [switch]$UseDbatools,

    [string]$SqlPackagePath,

    [switch]$InstallTools,

    [switch]$SkipJobs,

    [switch]$DetectionOnly,

    [switch]$LeastPrivilege,

    [string]$SenderScriptPath,

    [ValidateSet('standalone', 'agent', 'central')]
    [string]$NodeRole
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'scripts/aDBASql.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'scripts/aDBAServiceLogin.psm1') -Force
Set-aDBACertificateTrust -TrustServerCertificate $TrustServerCertificate
$script:JobLogin = 'aDBA_jobs'

if ([string]::IsNullOrWhiteSpace($SenderScriptPath)) {
    $SenderScriptPath = Join-Path $PSScriptRoot 'scripts/Send-aDBANotifications.ps1'
}

# Resolved by preflight, consumed by later phases.
$script:ResolvedDacpac     = $null
$script:ResolvedSqlPackage = $null
$script:ExitCode           = 1

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

function Write-Step {
    param([string]$Message)
    Write-Host "==> $Message" -ForegroundColor Cyan
}

# Lazy dbatools import: ONLY called from the -UseDbatools / -InstallTools branches.
# The default install path needs no PowerShell modules at all.
function Import-aDBADbatools {
    param([Parameter(Mandatory = $true)][string]$NeededFor)
    if (Get-Module -Name dbatools) { return }
    try { Import-Module dbatools -ErrorAction Stop }
    catch {
        $msg = "The dbatools module is required for {0} but is not installed. " +
               "Install it with:  Install-Module dbatools -Scope CurrentUser`n" +
               "Or re-run without that option: the default install path needs NO PowerShell modules."
        throw ($msg -f $NeededFor)
    }
}

# Resolve the DACPAC path (param override, else the conventional build output).
function Resolve-DacpacPath {
    param([string]$Override)
    $notFound = @"
DACPAC not found at '{0}'. Get one of these, then re-run:
  1. Prebuilt (no build tools needed): download the release zip and run the installer from the
     folder it unpacks to: https://github.com/DEX-CON-ONE/aDBA/releases
  2. Build it yourself (needs .NET SDK): dotnet build sql/aDBA.Database.sqlproj -c Release
"@
    if ($Override) {
        if (-not (Test-Path -LiteralPath $Override)) { throw ($notFound -f $Override) }
        return (Resolve-Path -LiteralPath $Override).Path
    }
    $default = Join-Path $PSScriptRoot 'sql/bin/Release/aDBA.dacpac'
    if (-not (Test-Path -LiteralPath $default)) { throw ($notFound -f $default) }
    return (Resolve-Path -LiteralPath $default).Path
}

# Locate sqlpackage: explicit param > ADBA_SQLPACKAGE_PATH env var > dotnet-tool path > PATH.
function Resolve-SqlPackage {
    param([string]$Override)
    if ($Override) {
        if (-not (Test-Path -LiteralPath $Override)) { throw "sqlpackage not found at -SqlPackagePath '$Override'." }
        return (Resolve-Path -LiteralPath $Override).Path
    }
    if ($env:ADBA_SQLPACKAGE_PATH) {
        if (Test-Path -LiteralPath $env:ADBA_SQLPACKAGE_PATH) {
            return (Resolve-Path -LiteralPath $env:ADBA_SQLPACKAGE_PATH).Path
        }
        Write-Warning "ADBA_SQLPACKAGE_PATH is set to '$($env:ADBA_SQLPACKAGE_PATH)' but nothing exists there; trying the other locations."
    }
    $candidates = @(
        (Join-Path $HOME '.dotnet/tools/sqlpackage.exe'),
        (Join-Path $HOME '.dotnet/tools/sqlpackage')
    )
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return (Resolve-Path -LiteralPath $c).Path } }
    $onPath = Get-Command -Name 'sqlpackage' -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    return $null
}

# Actionable, non-circular message when no sqlpackage could be found anywhere.
$script:SqlPackageMissingMessage = @'
sqlpackage was not found. Fix ONE of these, then re-run:
  1. Install it as a dotnet tool:   dotnet tool install -g microsoft.sqlpackage
     (needs the .NET SDK: https://aka.ms/dotnet-download)
  2. Download the standalone sqlpackage zip (no SDK needed):
     https://aka.ms/sqlpackage — unzip anywhere, then either add it to PATH,
     set ADBA_SQLPACKAGE_PATH to the exe, or pass -SqlPackagePath.
  3. If you already use the dbatools module: re-run with -UseDbatools.
'@

# Build a dbatools SqlCredential splat (only used by -UseDbatools / -InstallTools branches).
function Get-DbaConnectSplat {
    $splat = @{ SqlInstance = $SqlInstance }
    if ($SqlCredential) { $splat['SqlCredential'] = $SqlCredential }
    return $splat
}

# Run a parameterised query against the target DB via SqlClient; returns rows.
function Invoke-aDBAQuery {
    param(
        [Parameter(Mandatory = $true)][string]$Query,
        [hashtable]$SqlParameters,
        [string]$TargetDb = $Database
    )
    return Invoke-aDBASqlQuery -SqlInstance $SqlInstance -SqlCredential $SqlCredential `
        -Database $TargetDb -Query $Query -SqlParameters $SqlParameters
}

# Run a parameterised non-query against the target DB via SqlClient; returns row count.
function Invoke-aDBANonQuery {
    param(
        [Parameter(Mandatory = $true)][string]$Query,
        [hashtable]$SqlParameters,
        [string]$TargetDb = $Database
    )
    return Invoke-aDBASqlNonQuery -SqlInstance $SqlInstance -SqlCredential $SqlCredential `
        -Database $TargetDb -Query $Query -SqlParameters $SqlParameters
}

# Upsert one non-secret key into adba.config (idempotent). With -OnlyIfAbsent the write
# only happens when the key does not exist yet, so re-runs never clobber an operator's value.
function Set-aDBAConfig {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$Key,
        [string]$Value,
        [string]$DataType = 'string',
        [string]$Description,
        [switch]$OnlyIfAbsent
    )
    $intent = if ($OnlyIfAbsent) { "set = '$Value' (only if absent)" } else { "set = '$Value'" }
    if ($PSCmdlet.ShouldProcess("adba.config[$Key]", $intent)) {
        if ($OnlyIfAbsent) {
            $sql = @'
MERGE adba.config AS tgt
USING (SELECT @k AS config_key) AS src
   ON tgt.config_key = src.config_key
WHEN NOT MATCHED THEN
   INSERT (config_key, config_value, data_type, description, is_secret_ref)
   VALUES (@k, @v, @t, @d, 0);
'@
        } else {
            $sql = @'
MERGE adba.config AS tgt
USING (SELECT @k AS config_key) AS src
   ON tgt.config_key = src.config_key
WHEN MATCHED THEN UPDATE SET config_value = @v, data_type = @t,
        description = COALESCE(@d, tgt.description), modified_utc = SYSUTCDATETIME()
WHEN NOT MATCHED THEN
   INSERT (config_key, config_value, data_type, description, is_secret_ref)
   VALUES (@k, @v, @t, @d, 0);
'@
        }
        Invoke-aDBAQuery -Query $sql -SqlParameters @{ k = $Key; v = $Value; t = $DataType; d = $Description } | Out-Null
    }
}

# Read one adba.config value (string), or a fallback if absent.
function Get-aDBAConfig {
    param([Parameter(Mandatory = $true)][string]$Key, [string]$Fallback)
    $row = Invoke-aDBAQuery -Query 'SELECT config_value FROM adba.config WHERE config_key = @k' -SqlParameters @{ k = $Key }
    if ($row -and $null -ne $row.config_value) { return [string]$row.config_value }
    return $Fallback
}

# Is the host part of -SqlInstance this machine? Used for the Notify-sender locality warning.
function Test-aDBAInstanceIsLocal {
    param([Parameter(Mandatory = $true)][string]$Instance)
    $hostPart = ($Instance -split '[\\,]')[0].Trim()
    if ($hostPart -in @('.', '(local)', 'localhost')) { return $true }
    $shortHost = ($hostPart -split '\.')[0]
    return ($shortHost -ieq [string]$env:COMPUTERNAME)
}

# -----------------------------------------------------------------------------
# 1. Preflight: check everything up front and report ALL problems at once.
# -----------------------------------------------------------------------------
function Invoke-aDBAPreflight {
    Write-Step "[1/7] Preflight"
    $failures = New-Object System.Collections.Generic.List[object]

    # (1) PowerShell version — 5.1 works (System.Data.SqlClient), 7+ recommended.
    $psv = $PSVersionTable.PSVersion
    if ($psv.Major -ge 7) {
        Write-Host "    [ok]   PowerShell $psv"
    } else {
        Write-Host "    [warn] PowerShell $psv — works, but PowerShell 7+ is recommended (https://aka.ms/powershell)" -ForegroundColor Yellow
    }

    # (2) DACPAC present.
    try {
        $script:ResolvedDacpac = Resolve-DacpacPath -Override $DacpacPath
        $built = (Get-Item -LiteralPath $script:ResolvedDacpac).LastWriteTime.ToString('yyyy-MM-dd HH:mm')
        Write-Host "    [ok]   DACPAC: $($script:ResolvedDacpac) (built $built)"
    } catch {
        Write-Host "    [fail] $($_.Exception.Message)" -ForegroundColor Red
        $failures.Add(@{ Code = 2 }) | Out-Null
    }

    # (3) Publish backend.
    if ($UseDbatools) {
        try {
            Import-aDBADbatools -NeededFor '-UseDbatools publishing'
            Write-Host "    [ok]   Publish backend: dbatools (Publish-DbaDacPackage)"
        } catch {
            Write-Host "    [fail] $($_.Exception.Message)" -ForegroundColor Red
            $failures.Add(@{ Code = 2 }) | Out-Null
        }
    } else {
        try { $script:ResolvedSqlPackage = Resolve-SqlPackage -Override $SqlPackagePath }
        catch {
            Write-Host "    [fail] $($_.Exception.Message)" -ForegroundColor Red
            $failures.Add(@{ Code = 2 }) | Out-Null
        }
        if ($script:ResolvedSqlPackage) {
            Write-Host "    [ok]   Publish backend: sqlpackage ($($script:ResolvedSqlPackage))"
        } elseif (-not $SqlPackagePath) {
            Write-Host "    [fail] $($script:SqlPackageMissingMessage)" -ForegroundColor Red
            $failures.Add(@{ Code = 2 }) | Out-Null
        }
    }

    # (4) Connection + auth (classified: wrong password vs unreachable get different advice).
    $probe = Test-aDBAConnection -SqlInstance $SqlInstance -SqlCredential $SqlCredential
    if ($probe.Ok) {
        $who = if ($SqlCredential) { "$($SqlCredential.UserName) (SQL auth)" }
               elseif ($env:USERNAME) { "$($env:USERNAME) (Windows auth)" }
               else { 'current user (Windows auth)' }
        $verText = ''; $v = $null
        try {
            $v = Invoke-aDBAQuery -TargetDb 'master' -Query "SELECT pv = CONVERT(nvarchar(64), SERVERPROPERTY('ProductVersion')), ed = CONVERT(nvarchar(128), SERVERPROPERTY('Edition')), ee = CONVERT(int, SERVERPROPERTY('EngineEdition'))"
            $verText = " — SQL Server $($v.pv), $($v.ed)"
        } catch { Write-Verbose "Version probe skipped: $($_.Exception.Message)" }
        Write-Host "    [ok]   Connection: $SqlInstance as $who$verText"
        # The DACPAC targets SQL Server 2019 (15). Managed Instance (edition 8) reports 12 and is supported.
        if ($v -and [int]$v.ee -ne 8 -and [int](([string]$v.pv) -split '\.')[0] -lt 15) {
            Write-Host "    [fail] aDBA needs SQL Server 2019 or later; this server is version $($v.pv)." -ForegroundColor Red
            $failures.Add(@{ Code = 2 }) | Out-Null
        }
    } else {
        $msg = switch ($probe.ErrorKind) {
            'auth'    { $u = if ($SqlCredential) { $SqlCredential.UserName } else { "$env:USERNAME (Windows)" }
                        "Login failed for '$u'. For SQL auth pass -SqlCredential (Get-Credential); for Windows auth run as a login with sysadmin/dbcreator. Raw error: $($probe.Error)" }
            'network' { "Cannot reach '$SqlInstance'. Check the instance name, that SQL Browser is running for named instances, and firewall/port. Raw error: $($probe.Error)" }
            'certificate' { "The certificate of '$SqlInstance' could not be verified. Install a trusted certificate on the server, or for a test server add -TrustServerCertificate. Raw error: $($probe.Error)" }
            default   { "Cannot connect to '$SqlInstance': $($probe.Error)" }
        }
        Write-Host "    [fail] $msg" -ForegroundColor Red
        $failures.Add(@{ Code = 3 }) | Out-Null
    }

    # (5) System DACPAC colocation (warn only — some sqlpackage versions resolve references anyway).
    if ($script:ResolvedDacpac) {
        $dacDir = Split-Path -Parent $script:ResolvedDacpac
        $missingSys = @('master.dacpac', 'msdb.dacpac') | Where-Object { -not (Test-Path -LiteralPath (Join-Path $dacDir $_)) }
        if ($missingSys) {
            $missingList = $missingSys -join ' and '
            $sysWarn = "    [warn] $missingList not found next to aDBA.dacpac — publish may fail resolving system references. " +
                "The release zip already includes them; if you built locally, copy them from the NuGet cache, e.g.: " +
                "Get-ChildItem `"`$HOME/.nuget/packages/microsoft.sqlserver.dacpacs.master`" -Recurse -Filter *.dacpac | Select-Object -First 1 | Copy-Item -Destination '$dacDir' " +
                "(and the same for microsoft.sqlserver.dacpacs.msdb)."
            Write-Host $sysWarn -ForegroundColor Yellow
        } else {
            Write-Host "    [ok]   System DACPACs (master/msdb) present next to aDBA.dacpac"
        }
    }

    # (6) Agent expectation.
    if ($SkipJobs) {
        Write-Host "    [ok]   Agent jobs: will be skipped (-SkipJobs)"
    } else {
        Write-Host "    [ok]   Agent jobs: 10 'aDBA - ' jobs will be created, plus 1 on an agent or 2 on a central server (Express edition has no SQL Agent — jobs are skipped there and you'll get external-scheduler guidance)"
    }

    # (7) Notify sender script (warn only — notifications are optional).
    if (Test-Path -LiteralPath $SenderScriptPath) {
        Write-Host "    [ok]   Notify sender script: $SenderScriptPath"
    } else {
        Write-Host "    [warn] Notify sender script not found at '$SenderScriptPath' — the Notify job's 'send' step will fail until it exists (detection is unaffected). Pass -SenderScriptPath to point at it." -ForegroundColor Yellow
    }

    if ($failures.Count -gt 0) {
        $script:ExitCode = ($failures | ForEach-Object { $_.Code } | Measure-Object -Minimum).Minimum
        throw "Preflight failed: $($failures.Count) blocking problem(s). Fix the [fail] item(s) above and re-run."
    }
}

# -----------------------------------------------------------------------------
# 2. Publish the DACPAC (sqlpackage or dbatools).
# -----------------------------------------------------------------------------
# A first install sets the options aDBA wants on its database (recovery model, snapshot
# isolation, Service Broker). An upgrade leaves them alone: a publish would otherwise undo what
# the DBA has set since, such as FULL recovery, Query Store or accelerated database recovery.
function Test-aDBAAlreadyInstalled {
    $found = Invoke-aDBAQuery -TargetDb 'master' -SqlParameters @{ name = "[$($Database.Replace(']', ']]'))].adba.config" } -Query 'SELECT installed = CASE WHEN OBJECT_ID(@name) IS NULL THEN 0 ELSE 1 END;'
    return [int]@($found)[0].installed -eq 1
}

function Publish-aDBADacpac {
    param([string]$Dacpac)

    $setOptions = -not (Test-aDBAAlreadyInstalled)

    if ($UseDbatools) {
        Write-Step "[2/7] Publishing DACPAC via dbatools (Publish-DbaDacPackage) -> $SqlInstance/$Database"
        if ($WhatIfPreference) { Write-Host "WhatIf: Publish-DbaDacPackage $Dacpac"; return }
        $splat = Get-DbaConnectSplat
        $splat['Path'] = $Dacpac
        $splat['Database'] = $Database
        $splat['Confirm'] = $false
        $splat['DacOption'] = New-DbaDacOption -Type Dacpac -Action Publish
        $splat['DacOption'].DeployOptions.ScriptDatabaseOptions = $setOptions
        Publish-DbaDacPackage @splat | Out-Null
        return
    }

    $sqlpackage = $script:ResolvedSqlPackage
    if (-not $sqlpackage) { throw $script:SqlPackageMissingMessage }
    Write-Step "[2/7] Publishing DACPAC via sqlpackage -> $SqlInstance/$Database"

    $spArgs = [System.Collections.Generic.List[string]]::new()
    $spArgs.Add('/Action:Publish')
    $spArgs.Add("/SourceFile:$Dacpac")
    $spArgs.Add('/p:BlockOnPossibleDataLoss=true')
    $spArgs.Add('/p:CreateNewDatabase=false')
    $spArgs.Add("/p:ScriptDatabaseOptions=$setOptions")

    if (-not $SqlCredential) {
        # Windows auth: plain target args, with the same certificate rule as every connection.
        $spArgs.Add("/TargetServerName:$SqlInstance")
        $spArgs.Add("/TargetDatabaseName:$Database")
        $spArgs.Add('/TargetEncryptConnection:true')
        $spArgs.Add("/TargetTrustServerCertificate:$($TrustServerCertificate -or (Test-aDBALocalInstance -SqlInstance $SqlInstance))")

        if ($WhatIfPreference) {
            Write-Host "WhatIf: & '$sqlpackage' $($spArgs -join ' ')"
            return
        }
        & $sqlpackage @spArgs
        if ($LASTEXITCODE -ne 0) { throw "sqlpackage publish failed with exit code $LASTEXITCODE." }
        return
    }

    # SQL auth: NEVER put the password on the command line (process-list visible).
    # Instead, write a temp publish profile carrying the connection string
    # (certificate rule included), pass /Profile:<file>, delete it in finally.
    if ($WhatIfPreference) {
        $safe = @($spArgs) + '/Profile:<temp publish profile — created at run time, ACL-restricted, deleted after; contents never logged>'
        Write-Host "WhatIf: & '$sqlpackage' $($safe -join ' ')"
        return
    }

    $profileDir = Join-Path ([System.IO.Path]::GetTempPath()) ("aDBA.deploy.{0}" -f ([guid]::NewGuid().ToString('N')))
    $profilePath = Join-Path $profileDir 'publish.xml'
    try {
        $targetConn = Get-aDBAConnectionString -SqlInstance $SqlInstance -Database $Database -SqlCredential $SqlCredential
        $escapedConn = [System.Security.SecurityElement]::Escape($targetConn)
        $escapedDb = [System.Security.SecurityElement]::Escape($Database)
        $profileXml = @"
<?xml version="1.0" encoding="utf-8"?>
<Project xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <PropertyGroup>
    <TargetDatabaseName>$escapedDb</TargetDatabaseName>
    <TargetConnectionString>$escapedConn</TargetConnectionString>
  </PropertyGroup>
</Project>
"@
        # Make a folder only this user can open, then write the password into it, so no other
        # user can read the profile even for a moment.
        if ($env:OS -eq 'Windows_NT') {
            $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            New-Item -ItemType Directory -Path $profileDir | Out-Null
            & icacls $profileDir /inheritance:r /grant:r "*${me}:(OI)(CI)(F)" | Out-Null
        }
        else { & mkdir -m 700 $profileDir }
        if ($LASTEXITCODE -ne 0) { throw "Could not restrict access to the temporary folder '$profileDir'." }
        Set-Content -LiteralPath $profilePath -Value $profileXml -Encoding UTF8
        $spArgs.Add("/Profile:$profilePath")
        & $sqlpackage @spArgs
        if ($LASTEXITCODE -ne 0) { throw "sqlpackage publish failed with exit code $LASTEXITCODE." }
    }
    finally {
        if (Test-Path -LiteralPath $profileDir) { Remove-Item -LiteralPath $profileDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# -----------------------------------------------------------------------------
# 3. Post-deploy auto-config probe: detect platform/edition/Agent/Mail/drives,
#    write the facts to adba.config. Idempotent upserts; no secrets.
# -----------------------------------------------------------------------------
function Invoke-ConfigProbe {
    Write-Step "[3/7] Probing platform / edition / Agent / Database Mail / drives"

    # EngineEdition: 1=Personal,2=Standard,3=Enterprise,4=Express,5=Azure SQL DB,
    # 6=Azure Synapse, 8=Azure SQL Managed Instance, 9=Azure Arc, 11=Azure SQL Edge.
    $probe = Invoke-aDBAQuery -TargetDb 'master' -Query @'
SELECT
    engine_edition = CONVERT(int, SERVERPROPERTY('EngineEdition')),
    edition        = CONVERT(nvarchar(128), SERVERPROPERTY('Edition')),
    product_version= CONVERT(nvarchar(64),  SERVERPROPERTY('ProductVersion')),
    is_aws         = CASE WHEN EXISTS (SELECT 1 FROM sys.dm_server_registry
                          WHERE registry_key LIKE N'%Amazon%' OR value_name LIKE N'%EC2%') THEN 1 ELSE 0 END,
    agent_running  = CASE WHEN EXISTS (SELECT 1 FROM sys.dm_server_services
                          WHERE servicename LIKE N'SQL Server Agent%' AND status_desc = N'Running') THEN 1 ELSE 0 END,
    is_clustered   = CONVERT(int, ISNULL(SERVERPROPERTY('IsClustered'), 0)),
    has_groups     = CASE WHEN EXISTS (SELECT 1 FROM sys.availability_groups) THEN 1 ELSE 0 END,
    is_linux       = CASE WHEN CONVERT(nvarchar(4000), @@VERSION) LIKE N'% on Linux%' THEN 1 ELSE 0 END
'@

    $engineEdition = [int]$probe.engine_edition
    $isMi  = ($engineEdition -eq 8)
    $isAws = ([int]$probe.is_aws -eq 1)

    $platform = if ($isMi) { 'mi' } elseif ($isAws) { 'ec2' } else { 'box' }

    # Agent presence: on MI the Agent always exists; Express has none. Use the service
    # probe where available, else infer from EngineEdition (Express = 4 has no Agent).
    $agentPresent = $isMi -or ([int]$probe.agent_running -eq 1) -or ($engineEdition -in @(2, 3))
    if ($engineEdition -eq 4) { $agentPresent = $false }   # Express: no Agent

    # Database Mail: present when an msdb mail profile exists (best-effort).
    $mailProfiles = 0
    try {
        $mailRow = Invoke-aDBAQuery -TargetDb 'msdb' -Query 'SELECT c = COUNT(*) FROM dbo.sysmail_profile'
        if ($mailRow) { $mailProfiles = [int]$mailRow.c }
    } catch {
        Write-Verbose "Database Mail probe skipped: $($_.Exception.Message)"
    }
    $mailPresent = ($mailProfiles -gt 0)

    # Data drives: distinct logical drive letters / mount roots used by data files.
    $drives = ''
    try {
        $driveRows = Invoke-aDBAQuery -TargetDb 'master' -Query @'
SELECT drive = LEFT(physical_name, 3)
FROM sys.master_files
WHERE type IN (0,1) AND physical_name LIKE N'[A-Za-z]:\%'
GROUP BY LEFT(physical_name, 3)
ORDER BY drive
'@
        if ($driveRows) { $drives = (($driveRows | ForEach-Object { $_.drive }) -join ',') }
    } catch {
        Write-Verbose "Drive probe skipped: $($_.Exception.Message)"
    }

    Write-Host ("    platform={0}  engine_edition={1}  agent={2}  mail={3}  drives='{4}'" -f `
        $platform, $engineEdition, $agentPresent, $mailPresent, $drives)

    Set-aDBAConfig -Key 'platform'          -Value $platform                 -Description 'Detected platform: box | ec2 | mi (auto-probed).'
    Set-aDBAConfig -Key 'engine_edition'    -Value "$engineEdition" -DataType 'int' -Description 'SERVERPROPERTY EngineEdition (auto-probed).'
    Set-aDBAConfig -Key 'product_version'   -Value ([string]$probe.product_version) -Description 'SQL Server product version (auto-probed).'
    Set-aDBAConfig -Key 'agent_present'     -Value ($agentPresent.ToString().ToLowerInvariant()) -DataType 'bool' -Description 'SQL Agent available (auto-probed).'
    Set-aDBAConfig -Key 'dbmail_present'    -Value ($mailPresent.ToString().ToLowerInvariant())  -DataType 'bool' -Description 'Database Mail configured (auto-probed).'
    Set-aDBAConfig -Key 'data_drives'       -Value $drives                   -Description 'Comma-separated data-file drive roots (auto-probed).'

    # backup_destination guard-rail: the run_backup SAFE_AUTO action THROWs 50013 when
    # adba.config('backup_destination') is absent. Auto-probe the instance default backup
    # path and seed it ONLY if the operator has not set one already.
    $backupPath = $null
    try {
        $bdRow = Invoke-aDBAQuery -TargetDb 'master' -Query "SELECT bd = CONVERT(nvarchar(512), SERVERPROPERTY('InstanceDefaultBackupPath'))"
        if ($bdRow -and $null -ne $bdRow.bd) { $backupPath = [string]$bdRow.bd }
    } catch {
        Write-Verbose "Backup-path probe skipped: $($_.Exception.Message)"
    }
    if (-not [string]::IsNullOrWhiteSpace($backupPath)) {
        Set-aDBAConfig -Key 'backup_destination' -Value $backupPath -OnlyIfAbsent `
            -Description 'Folder run_backup writes to. Auto-probed from the instance default backup path; verify/override for network destinations.'
    } else {
        Write-Warning "No default backup path detected; set adba.config 'backup_destination' before enabling auto-fix, or the run_backup action will fail (error 50013)."
    }

    return [pscustomobject]@{
        Platform     = $platform
        AgentPresent = $agentPresent
        IsMi         = $isMi
        # Agent on Linux refuses CmdExec steps, and on Managed Instance it cannot run a script
        # from disk or PowerShell 7. There the sender must run outside Agent.
        IsClustered      = ([int]$probe.is_clustered -eq 1)
        HasGroups        = ([int]$probe.has_groups -eq 1)
        AgentRunsScripts = -not ($isMi -or [int]$probe.is_linux -eq 1)
    }
}

# -----------------------------------------------------------------------------
# 4. Apply non-secret config from an optional JSON file (behaviour keys only).
# -----------------------------------------------------------------------------
function Import-ConfigFile {
    param([string]$Path)
    if (-not $Path) { Write-Step "[4/7] Config file: skipped (none given)"; return }
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Warning "ConfigPath '$Path' not found; skipping file-based config."
        Write-Step "[4/7] Config file: skipped (path not found)"
        return
    }
    Write-Step "[4/7] Applying non-secret config from $Path"
    $json = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json

    # Only a curated, non-secret subset is honoured (ADR-010 — never persist secrets).
    $map = @{
        'ServerEnvironment'             = @{ key = 'server_environment';            type = 'string' }
        'NodeRole'                      = @{ key = 'node_role';                     type = 'string' }
        'NotifyMode'                    = @{ key = 'notify_mode';                   type = 'string' }
        'MaintenanceJobPrefix'          = @{ key = 'maintenance_job_prefix';        type = 'string' }
        'InstallSQLWatch'               = @{ key = 'install_sqlwatch';              type = 'bool' }
        'InstallMaintenanceSolution'    = @{ key = 'install_maintenance_solution'; type = 'bool' }
    }
    foreach ($prop in $map.Keys) {
        if ($json.PSObject.Properties.Name -contains $prop) {
            $spec = $map[$prop]
            $val = $json.$prop
            $strVal = if ($spec.type -eq 'bool') {
                if ("$val".Trim().ToLowerInvariant() -in @('true','1','yes','y')) { 'true' } else { 'false' }
            } else { "$val" }
            Set-aDBAConfig -Key $spec.key -Value $strVal -DataType $spec.type
        }
    }
}

# -----------------------------------------------------------------------------
# 5. Remediation posture (the safety default). Data-only: flips the existing
#    enabled lever on adba.action_catalog; adba.usp_remediation_dispatch audits a
#    disabled action as 'blocked' and never executes it. sql/ is untouched.
# -----------------------------------------------------------------------------
function Set-aDBARemediationPosture {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()
    Write-Step "[5/7] Remediation posture"

    $modeDescription = 'Global remediation posture: detect_only | approval | auto_within_windows (managed by Install-aDBA.ps1 / Set-aDBAConfig.ps1).'

    if ($DetectionOnly) {
        if ($PSCmdlet.ShouldProcess("$SqlInstance/$Database", 'Switch every automatic fix off (detection-only posture)')) {
            [void](Invoke-aDBANonQuery -Query "EXEC adba.usp_set_remediation_mode @mode = N'detect_only';")
        }
        Write-Host @"
REMEDIATION POSTURE: detect_only
  aDBA will DETECT and ALERT only. All 7 SAFE_AUTO actions are disabled in
  adba.action_catalog; every triggered fix is recorded as 'blocked' in
  adba.remediation_audit instead of executing. APPROVAL-tier actions still
  open approvals (a human must click; nothing runs on its own).
  Enable auto-fix later:  ./scripts/Set-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -RemediationMode auto_within_windows
"@ -ForegroundColor Green
        return
    }

    # No -DetectionOnly: never clobber an operator's earlier choice — only seed the key
    # when it is absent, then print whatever the effective posture is.
    Set-aDBAConfig -Key 'remediation_mode' -Value 'auto_within_windows' -OnlyIfAbsent -Description $modeDescription
    $mode = Get-aDBAConfig -Key 'remediation_mode' -Fallback 'auto_within_windows'
    switch ($mode) {
        'detect_only' {
            Write-Host @"
REMEDIATION POSTURE: detect_only (previously set — left unchanged)
  aDBA detects and alerts only; SAFE_AUTO fixes are recorded as 'blocked'.
  Enable auto-fix:  ./scripts/Set-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -RemediationMode auto_within_windows
"@ -ForegroundColor Green
        }
        'approval' {
            Write-Host @"
REMEDIATION POSTURE: approval (previously set — left unchanged)
  Every fix opens an approval; a human must click before anything runs.
"@ -ForegroundColor Green
        }
        default {
            Write-Host @"
REMEDIATION POSTURE: auto_within_windows (default)
  SAFE_AUTO fixes run automatically — window-gated ones (update_statistics,
  cycle_errorlog, run_backup, run_checkdb) only inside the enabled maintenance
  window ('Default nightly', 01:00-05:00 server-local); retry_job,
  clear_single_plan and kill_blocker are gated by guards, not windows.
  Prefer observe-first? Re-run with -DetectionOnly, or:
  ./scripts/Set-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -RemediationMode detect_only
"@ -ForegroundColor Yellow
        }
    }
}

# -----------------------------------------------------------------------------
# 6. External tool dependencies (FRK / Ola / sp_WhoIsActive) — optional, dbatools.
# -----------------------------------------------------------------------------
function Install-aDBATools {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()
    if (-not $InstallTools) { Write-Step "[6/7] External tools: skipped (no -InstallTools)"; return }
    Write-Step "[6/7] Installing external tool dependencies into $Database"
    Import-aDBADbatools -NeededFor '-InstallTools (First Responder Kit / sp_WhoIsActive / Ola Hallengren)'

    $splat = Get-DbaConnectSplat
    $splat['Database'] = $Database
    $splat['Confirm'] = $false

    if ($PSCmdlet.ShouldProcess($Database, 'Install First Responder Kit (sp_Blitz*)')) {
        try { Install-DbaFirstResponderKit @splat | Out-Null }
        catch { Write-Warning "First Responder Kit install failed: $($_.Exception.Message)" }
    }
    if ($PSCmdlet.ShouldProcess($Database, 'Install sp_WhoIsActive')) {
        try { Install-DbaWhoIsActive @splat | Out-Null }
        catch { Write-Warning "sp_WhoIsActive install failed: $($_.Exception.Message)" }
    }
    if ((Get-aDBAConfig -Key 'install_maintenance_solution' -Fallback 'false') -eq 'true') {
        if ($PSCmdlet.ShouldProcess($Database, "Install Ola Hallengren Maintenance Solution")) {
            try { Install-DbaMaintenanceSolution @splat -InstallJobs | Out-Null }
            catch { Write-Warning "Maintenance Solution install failed: $($_.Exception.Message)" }
        }
    }
}

# -----------------------------------------------------------------------------
# 7. aDBA Agent jobs (idempotent create-or-update) via parameterised msdb T-SQL —
#    no dbatools. Job/step/schedule names and commands are VALUES bound as
#    parameters, never concatenated into SQL text.
# -----------------------------------------------------------------------------
function Set-aDBAAgentJob {
    [CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = 'Interval')]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$StepCommand,
        [Parameter(Mandatory = $true, ParameterSetName = 'Interval')][int]$IntervalMinutes,
        # 'HHmm' server-local daily run time (e.g. '0700').
        [Parameter(Mandatory = $true, ParameterSetName = 'Daily')][string]$DailyAtTime,
        # Optional second CmdExec step re-added after the deterministic step wipe,
        # e.g. @{ Name = 'send'; Command = 'pwsh ...' } for the Notify job.
        [hashtable]$CmdExecStep,
        # The job needs administrator rights, so -LeastPrivilege leaves its owner alone.
        [switch]$Elevated
    )

    $intent = if ($PSCmdlet.ParameterSetName -eq 'Daily') { "Create/update Agent job '$Name' (daily at $DailyAtTime)" }
              else { "Create/update Agent job '$Name' (every $IntervalMinutes min)" }
    if (-not $PSCmdlet.ShouldProcess($SqlInstance, $intent)) { return }

    # 1. Ensure the job exists and is attached to the local server.
    Invoke-aDBANonQuery -TargetDb 'msdb' -SqlParameters @{ job = $Name } -Query @'
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @job)
BEGIN
    EXEC msdb.dbo.sp_add_job @job_name = @job, @enabled = 1,
         @description = N'aDBA operability job (managed by Install-aDBA.ps1).';
    EXEC msdb.dbo.sp_add_jobserver @job_name = @job, @server_name = N'(local)';
END
'@ | Out-Null

    if ($LeastPrivilege -and -not $Elevated) {
        Invoke-aDBANonQuery -TargetDb 'msdb' -SqlParameters @{ job = $Name; owner = $script:JobLogin } -Query @'
EXEC msdb.dbo.sp_update_job @job_name = @job, @owner_login_name = @owner;
'@ | Out-Null
    }

    # 2. Recreate the step list deterministically: wipe ALL steps (@step_id = 0),
    #    then re-add 'run' (+ the optional CmdExec step). on_success_action:
    #    3 = go to next step (when a second step follows), 1 = quit with success.
    $runSuccessAction = if ($CmdExecStep) { 3 } else { 1 }
    Invoke-aDBANonQuery -TargetDb 'msdb' -SqlParameters @{
        job = $Name; db = $Database; cmd = $StepCommand; success_action = $runSuccessAction
    } -Query @'
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobsteps s
           JOIN msdb.dbo.sysjobs j ON j.job_id = s.job_id
           WHERE j.name = @job)
    EXEC msdb.dbo.sp_delete_jobstep @job_name = @job, @step_id = 0; -- 0 = delete ALL steps
EXEC msdb.dbo.sp_add_jobstep @job_name = @job, @step_name = N'run',
     @subsystem = N'TSQL', @database_name = @db, @command = @cmd,
     @on_success_action = @success_action, @on_fail_action = 2;
'@ | Out-Null

    if ($CmdExecStep) {
        Invoke-aDBANonQuery -TargetDb 'msdb' -SqlParameters @{
            job = $Name; step_name = [string]$CmdExecStep.Name; cmd = [string]$CmdExecStep.Command
        } -Query @'
EXEC msdb.dbo.sp_add_jobstep @job_name = @job, @step_name = @step_name,
     @subsystem = N'CmdExec', @command = @cmd,
     @on_success_action = 1, @on_fail_action = 2;
'@ | Out-Null
    }

    # 3. Schedule (idempotent by name; the name embeds the cadence so a config change
    #    creates a new schedule rather than silently mutating the old one).
    if ($PSCmdlet.ParameterSetName -eq 'Daily') {
        $hh = [int]$DailyAtTime.PadLeft(4, '0').Substring(0, 2)
        $mm = [int]$DailyAtTime.PadLeft(4, '0').Substring(2, 2)
        $schedName = '{0} - daily at {1:d2}:{2:d2}' -f $Name, $hh, $mm
        $startTime = ($hh * 10000) + ($mm * 100)
        Invoke-aDBANonQuery -TargetDb 'msdb' -SqlParameters @{ job = $Name; sched = $schedName; start_time = $startTime } -Query @'
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysschedules WHERE name = @sched)
    EXEC msdb.dbo.sp_add_jobschedule @job_name = @job, @name = @sched,
         @freq_type = 4, @freq_interval = 1,
         @freq_subday_type = 1, @active_start_time = @start_time;
'@ | Out-Null
    } else {
        $schedName = "$Name - every ${IntervalMinutes}m"
        Invoke-aDBANonQuery -TargetDb 'msdb' -SqlParameters @{ job = $Name; sched = $schedName; interval_minutes = $IntervalMinutes } -Query @'
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysschedules WHERE name = @sched)
    EXEC msdb.dbo.sp_add_jobschedule @job_name = @job, @name = @sched,
         @freq_type = 4, @freq_interval = 1,
         @freq_subday_type = 4, @freq_subday_interval = @interval_minutes,
         @active_start_time = 0;
'@ | Out-Null
    }
}

function Get-aDBADailyTime {
    # Reads an HHmm config value; warns and uses the fallback when it is not a real time.
    param([string]$Key, [string]$Fallback)
    $value = [string](Get-aDBAConfig -Key $Key -Fallback $Fallback)
    if ($value -match '^\d{3,4}$') {
        $padded = $value.PadLeft(4, '0')
        if ([int]$padded.Substring(0, 2) -lt 24 -and [int]$padded.Substring(2, 2) -lt 60) { return $padded }
    }
    Write-Warning "adba.config $Key '$value' is not a valid HHmm time; using $Fallback."
    return $Fallback
}

function Install-aDBAJobs {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([psobject]$Probe)
    if ($SkipJobs) { Write-Step "[7/7] Skipping Agent jobs (-SkipJobs)"; return }

    if (-not $Probe.AgentPresent) {
        Write-Warning ("SQL Agent is not available on this instance (e.g. Express). " +
            "aDBA Agent jobs were NOT created. Schedule the aDBA procs via Windows Task " +
            "Scheduler / cron instead — the WHAT NOW block below has a ready-to-paste example; " +
            "full guidance in docs/operability-impl.md.")
        Set-aDBAConfig -Key 'scheduler' -Value 'external' -Description 'No SQL Agent; jobs run via external scheduler.'
        return
    }
    Set-aDBAConfig -Key 'scheduler' -Value 'sqlagent' -Description 'aDBA jobs run under SQL Server Agent.'

    Write-Step "[7/7] Creating idempotent 'aDBA - ' Agent jobs"

    if ($LeastPrivilege) {
        Set-aDBAServiceLogin -SqlInstance $SqlInstance -Database $Database -SqlCredential $SqlCredential -LoginName $script:JobLogin
        Write-Host "    Detection jobs run as the limited login '$($script:JobLogin)'"
    }

    $prefix       = Get-aDBAConfig -Key 'maintenance_job_prefix' -Fallback 'aDBA - '
    $collInt      = [int](Get-aDBAConfig -Key 'job_collectors_interval_minutes'    -Fallback '1')
    $checkInt     = [int](Get-aDBAConfig -Key 'job_processchecks_interval_minutes' -Fallback '5')
    $workerInt    = [int](Get-aDBAConfig -Key 'job_worker_interval_minutes'        -Fallback '1')
    $baselineInt  = [int](Get-aDBAConfig -Key 'job_baseline_interval_minutes'      -Fallback '60')
    $notifyInt    = [int](Get-aDBAConfig -Key 'job_notify_interval_minutes'        -Fallback '1')
    $escInt       = [int](Get-aDBAConfig -Key 'job_escalation_interval_minutes'    -Fallback '5')

    # Digest runs DAILY at job_digest_daily_time (HHmm, server-local) — previously this
    # key was seeded but ignored and the job ran on a 1440-minute interval instead.
    $digestTime       = Get-aDBADailyTime -Key 'job_digest_daily_time'       -Fallback '0700'
    $housekeepingTime = Get-aDBADailyTime -Key 'job_housekeeping_daily_time' -Fallback '0530'
    $restoreTestTime  = Get-aDBADailyTime -Key 'job_restoretest_daily_time'  -Fallback '0230'
    $metadataInt      = [int](Get-aDBAConfig -Key 'job_metadata_interval_minutes' -Fallback '60')

    # Collectors: drive the vendored SQLWATCH logger/Broker collectors.
    #
    # NOTE: dbo.usp_sqlwatch_internal_process_actions is NOT a timer-run sweeper — it is
    # the per-triggered-action executor, called by dbo.usp_sqlwatch_internal_process_checks
    # from inside its action cursor with a full parameter set
    # (@check_id/@action_id/@check_status/@check_value/...; see
    # sql/dbo/Procedures/usp_sqlwatch_internal_process_checks.sql). It has no default
    # values for those parameters, so calling it here with zero arguments always raises
    # error 201 and aborts the whole job step before any collector below it can run
    # (collectors silently never execute -> baselines never mature). It must NOT be
    # called from this step; the ProcessChecks job already drives it correctly via
    # usp_sqlwatch_internal_process_checks.
    Set-aDBAAgentJob -Name "${prefix}Collectors" -IntervalMinutes $collInt -StepCommand @'
SET NOCOUNT ON;
EXEC dbo.usp_sqlwatch_logger_performance;
EXEC dbo.usp_sqlwatch_logger_requests_and_sessions;
EXEC dbo.usp_sqlwatch_logger_disk_utilisation;
'@

    # ProcessChecks: evaluate the check catalog, bridge breaches to the dispatcher, then
    # raise alerts on every breach/recovery (detect->notify, canon §3). usp_process_alerts
    # runs AFTER usp_process_remediations so it can read this cycle's remediation_audit
    # outcome and modulate the alert (auto-remediated -> Info; failed safe-auto -> escalate).
    Set-aDBAAgentJob -Name "${prefix}ProcessChecks" -IntervalMinutes $checkInt -StepCommand @'
SET NOCOUNT ON;
EXEC adba.usp_record_availability;
EXEC adba.usp_collect_metric_samples;
EXEC dbo.usp_sqlwatch_internal_process_checks;
EXEC adba.usp_process_remediations;
EXEC adba.usp_process_alerts;
'@

    # RemediationWorker: drain the remediation queue (execute enqueued SAFE_AUTO items).
    Set-aDBAAgentJob -Name "${prefix}RemediationWorker" -Elevated -IntervalMinutes $workerInt -StepCommand @'
SET NOCOUNT ON;
EXEC adba.usp_remediation_worker @max_items = 25;
'@

    # BaselineRefresh: recompute adaptive baselines (ADR-012).
    Set-aDBAAgentJob -Name "${prefix}BaselineRefresh" -IntervalMinutes $baselineInt -StepCommand @'
SET NOCOUNT ON;
EXEC adba.usp_baseline_refresh;
'@

    # Notify: two steps rebuilt together — 'run' consumes ADBA_NOTIFY into per-channel
    # outbound rows, then 'send' (CmdExec) drains the spool via the signed PowerShell
    # sender, which reads SMTP/webhooks/HMAC from the LOCAL secret store — never the DB.
    # Absent channel secrets are skipped, not fatal (ADR-010).
    $senderCmd = "pwsh -NoProfile -ExecutionPolicy Bypass -File `"$SenderScriptPath`" -SqlInstance `"$SqlInstance`" -Database `"$Database`""
    if ($TrustServerCertificate) { $senderCmd += ' -TrustServerCertificate' }
    $notifyJob = @{
        Name = "${prefix}Notify"; IntervalMinutes = $notifyInt
        StepCommand = "SET NOCOUNT ON;`nEXEC adba.usp_close_stale_notifications;`nEXEC adba.usp_process_notifications @max_items = 100;"
    }
    if ($Probe.AgentRunsScripts) {
        # Agent lets only a sysadmin's job run a command step without a proxy account.
        $notifyJob.CmdExecStep = @{ Name = 'send'; Command = $senderCmd }
        $notifyJob.Elevated = $true
    }
    Set-aDBAAgentJob @notifyJob

    if (-not $Probe.AgentRunsScripts) {
        Write-Warning ("SQL Server Agent on this platform cannot run the notification sender. Alerts are queued, " +
            "but NOT delivered until you run scripts/Send-aDBANotifications.ps1 -LoopSeconds 60 beside the server " +
            "(container or systemd). See 'Linux, containers and Managed Instance' in docs/notification-fabric-impl.md.")
    }
    elseif (-not (Test-aDBAInstanceIsLocal -Instance $SqlInstance)) {
        $instanceHost = ($SqlInstance -split '[\\,]')[0]
        Write-Warning ("The Notify job's 'send' step runs '$SenderScriptPath' ON THE SQL SERVER HOST " +
            "under the Agent service account and requires pwsh (PowerShell 7). If '$instanceHost' is not " +
            "this machine, copy the scripts/ folder there and re-run with -SenderScriptPath, or " +
            "notifications will stay queued (detection is unaffected).")
    }
    if ($Probe.AgentRunsScripts -and $Probe.IsClustered) {
        Write-Warning ("This is a failover cluster instance. After a failover the Notify job runs on another node, so " +
            "PowerShell 7 must be installed on EVERY node, and '$SenderScriptPath' with its notify.secrets.json must exist " +
            "there too. A folder on a clustered drive does that: pass it with -SenderScriptPath. See docs/CLUSTERS.md.")
    }
    if ($Probe.HasGroups -and -not $Probe.IsMi) {
        Write-Warning ("This server hosts an availability group. Install aDBA on EVERY replica: each one watches itself, " +
            "and the aDBA database must not be part of the group. See docs/CLUSTERS.md.")
    }

    # Escalation: ack/SLA breach -> escalate one tier / re-page (canon §3, ADR-008).
    Set-aDBAAgentJob -Name "${prefix}Escalation" -IntervalMinutes $escInt -StepCommand @'
SET NOCOUNT ON;
EXEC adba.usp_escalation_tick;
'@

    # Digest: roll up Info-tier notices once daily at job_digest_daily_time.
    Set-aDBAAgentJob -Name "${prefix}Digest" -DailyAtTime $digestTime -StepCommand @'
SET NOCOUNT ON;
EXEC adba.usp_build_digest;
'@

    # MetadataRefresh: database/file/counter lists + the per-database checks built from them.
    Set-aDBAAgentJob -Name "${prefix}MetadataRefresh" -IntervalMinutes $metadataInt -StepCommand @'
SET NOCOUNT ON;
EXEC adba.usp_metadata_refresh;
'@

    # Housekeeping: expire old monitoring data and aDBA's own old backups, once daily.
    Set-aDBAAgentJob -Name "${prefix}Housekeeping" -Elevated -DailyAtTime $housekeepingTime -StepCommand @'
SET NOCOUNT ON;
EXEC adba.usp_housekeeping;
'@

    # RestoreTest: restore, check and drop a copy of each due database. The procedure returns at
    # once unless adba.config restore_test_enabled is true.
    Set-aDBAAgentJob -Name "${prefix}RestoreTest" -Elevated -DailyAtTime $restoreTestTime -StepCommand @'
SET NOCOUNT ON;
EXEC adba.usp_test_restore;
'@

    # Central view (ADR-003): an agent sends its summary; the central server also watches for silence.
    $role = Get-aDBAConfig -Key 'node_role' -Fallback 'standalone'
    $roleJobs = @()
    if ($role -in 'agent', 'central') {
        $roleJobs += "${prefix}Rollup"
        Set-aDBAAgentJob -Name "${prefix}Rollup" -IntervalMinutes ([int](Get-aDBAConfig -Key 'job_rollup_interval_minutes' -Fallback '5')) -StepCommand @'
SET NOCOUNT ON;
EXEC adba.usp_rollup_emit;
'@
    }
    if ($role -eq 'central') {
        $roleJobs += "${prefix}FleetWatch"
        Set-aDBAAgentJob -Name "${prefix}FleetWatch" -IntervalMinutes ([int](Get-aDBAConfig -Key 'job_fleetwatch_interval_minutes' -Fallback '2')) -StepCommand @'
SET NOCOUNT ON;
EXEC adba.usp_fleet_watch;
'@
    }
    # A server that changed role loses the jobs it no longer needs.
    foreach ($name in @("${prefix}Rollup", "${prefix}FleetWatch") | Where-Object { $_ -notin $roleJobs }) {
        if ($PSCmdlet.ShouldProcess($SqlInstance, "Remove Agent job '$name' if present (role: $role)")) {
            Invoke-aDBANonQuery -TargetDb 'msdb' -SqlParameters @{ job = $name } `
                -Query 'IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @job) EXEC msdb.dbo.sp_delete_job @job_name = @job;' | Out-Null
        }
    }

    # Start the first refresh now, so per-database checks do not wait for the next hour.
    if ($PSCmdlet.ShouldProcess($SqlInstance, "Start Agent job '${prefix}MetadataRefresh'")) {
        try {
            Invoke-aDBANonQuery -TargetDb 'msdb' -SqlParameters @{ job = "${prefix}MetadataRefresh" } `
                -Query 'EXEC msdb.dbo.sp_start_job @job_name = @job;' | Out-Null
        } catch {
            Write-Warning "Could not start '${prefix}MetadataRefresh' ($($_.Exception.Message)). Per-database checks appear after its first scheduled run."
        }
    }

    Write-Host "    Created/updated: ${prefix}Collectors, ${prefix}ProcessChecks, ${prefix}RemediationWorker, ${prefix}BaselineRefresh, ${prefix}Notify, ${prefix}Escalation, ${prefix}Digest, ${prefix}MetadataRefresh, ${prefix}Housekeeping, ${prefix}RestoreTest$(($roleJobs | ForEach-Object { ", $_" }) -join '')"
    if ($role -eq 'agent') { Write-Host "    Role: agent. Put the central server's address and this server's key in scripts/notify.secrets.json. See docs/central-view.md." }
    if ($role -eq 'central') { Write-Host "    Role: central. Next: keep scripts/Start-aDBARollupReceiver.ps1 running and add servers with scripts/Set-aDBAFleetServer.ps1. See docs/central-view.md." }
}

# -----------------------------------------------------------------------------
# WHAT NOW: the first five minutes after a successful install.
# -----------------------------------------------------------------------------
function Write-aDBAWhatNow {
    param([bool]$JobsInstalled, [string]$Posture)

    $prefix = 'aDBA - '
    try { $prefix = Get-aDBAConfig -Key 'maintenance_job_prefix' -Fallback 'aDBA - ' }
    catch { Write-Verbose "Prefix read skipped: $($_.Exception.Message)" }

    $firstTick = if ($JobsInstalled) {
        @"
 First tick (within ~5 min the ProcessChecks job evaluates all checks):
   - Run it now, don't wait:
       msdb: EXEC msdb.dbo.sp_start_job @job_name = N'${prefix}Collectors';
             EXEC msdb.dbo.sp_start_job @job_name = N'${prefix}ProcessChecks';
"@
    } else {
        @"
 No SQL Agent (or -SkipJobs): run the loop from an external scheduler instead.
   - Every ~5 min, run this T-SQL in the $Database database (sqlcmd, Task Scheduler, cron):
       EXEC adba.usp_collect_metric_samples;
       EXEC dbo.usp_sqlwatch_internal_process_checks;
       EXEC adba.usp_process_remediations;
       EXEC adba.usp_process_alerts;
       EXEC adba.usp_process_notifications;
   - Hourly:  EXEC adba.usp_metadata_refresh;   (creates the per-database checks)
              EXEC adba.usp_baseline_refresh;
   - Daily:   EXEC adba.usp_housekeeping;       (expires old data and aDBA's own backups)
   - Central view, if used: EXEC adba.usp_rollup_emit; every 5 min on every server, and
              EXEC adba.usp_fleet_watch; every 2 min on the central server
   - Ready-to-paste Windows Task Scheduler example:
       schtasks /create /tn "aDBA-ProcessChecks" /sc minute /mo 5 /tr "sqlcmd -S $SqlInstance -d $Database -Q \"EXEC adba.usp_collect_metric_samples; EXEC dbo.usp_sqlwatch_internal_process_checks; EXEC adba.usp_process_remediations; EXEC adba.usp_process_alerts; EXEC adba.usp_process_notifications;\""
   - Full guidance: docs/operability-impl.md
"@
    }

    Write-Host @"
================================ WHAT NOW =====================================
$firstTick
   - See findings:      SELECT * FROM [$Database].dbo.sqlwatch_meta_check ORDER BY last_status_change_date DESC;
   - See remediations:  SELECT TOP 50 * FROM [$Database].adba.remediation_audit ORDER BY audit_id DESC;
   - Adaptive checks (PLE, waits, regression...) mature over ~14 days of baselines;
     the static checks (backups, corruption, config drift...) report immediately.
 Open the app:          ./scripts/Set-aDBAApprover.ps1 -Name <you> -Role admin      (once, asks for a password)
                        ./scripts/Start-aDBAApp.ps1 -SqlInstance '$SqlInstance'
                        then http://localhost:8615/ : health, changes, activity and settings
 Verify the install:    ./tools/Verify-Install.ps1 -SqlInstance '$SqlInstance' [-SqlCredential ...]
 See / change config:   ./scripts/Get-aDBAConfig.ps1 -SqlInstance '$SqlInstance'
 Current posture:       $Posture (see above)
 Enable auto-fix later: ./scripts/Set-aDBAConfig.ps1 -SqlInstance '$SqlInstance' -RemediationMode auto_within_windows
 Notifications:         optional; copy scripts/notify.secrets.example.json -> notify.secrets.json
                        on the SQL host (or set ADBA_NOTIFY_* env vars). Unconfigured channels
                        are skipped, never fatal. Then prove it works:
                          ./scripts/Send-aDBANotifications.ps1 -SqlInstance '$SqlInstance' -TestMessage
 Full guide:            QUICKSTART.md
===============================================================================
"@ -ForegroundColor Cyan
}

# -----------------------------------------------------------------------------
# Main. Phases set $script:ExitCode before their throw-prone region so the top-level
# catch can exit with a classified, scriptable code (see .NOTES).
# -----------------------------------------------------------------------------
try {
    Write-Step "aDBA install starting: instance='$SqlInstance' database='$Database'"

    $script:ExitCode = 2
    Invoke-aDBAPreflight    # throws with ExitCode 2 (prereqs) or 3 (connection) set

    $script:ExitCode = 4
    Publish-aDBADacpac -Dacpac $script:ResolvedDacpac

    $script:ExitCode = 5
    $probe = Invoke-ConfigProbe
    Import-ConfigFile -Path $ConfigPath
    if ($NodeRole) { Set-aDBAConfig -Key 'node_role' -Value $NodeRole }
    Set-aDBARemediationPosture

    $script:ExitCode = 2
    Install-aDBATools

    $script:ExitCode = 6
    Install-aDBAJobs -Probe $probe

    Write-Step "aDBA install complete on $SqlInstance/$Database (platform=$($probe.Platform))."

    $jobsInstalled = (-not $SkipJobs) -and [bool]$probe.AgentPresent
    $posture = if ($DetectionOnly) { 'detect_only' } else {
        try { Get-aDBAConfig -Key 'remediation_mode' -Fallback 'auto_within_windows' }
        catch { 'auto_within_windows' }
    }
    Write-aDBAWhatNow -JobsInstalled $jobsInstalled -Posture $posture
    exit 0
}
catch {
    Write-Host "FAILED (exit $($script:ExitCode)): $($_.Exception.Message)" -ForegroundColor Red
    exit $script:ExitCode
}
