<#
.SYNOPSIS
    aDBA demo step 01 - deploy the aDBA product DACPAC into a FRESH aDBA_demo DB.

.DESCRIPTION
    Wraps the product installer (Install-aDBA.ps1) to publish the aDBA DACPAC into a
    dedicated demo database 'aDBA_demo'. With -Recreate it first drops + recreates the
    empty database (guarded: refuses 'aDBA') so the demo starts from a truly clean DB;
    publish uses CreateNewDatabase=false, so the empty DB must already exist.

    -SkipJobs is passed by default: the demo DRIVES the engine procs by sqlcmd in a
    fixed order (deterministic), so no SQL Agent cadence is needed.

.PARAMETER SqlInstance
    Target instance (e.g. 'HOST\INSTANCE'). Defaults to env ADBA_SQL_INSTANCE.

.PARAMETER Database
    Demo database name. Default 'aDBA_demo'. Never 'aDBA'.

.PARAMETER DacpacPath
    Path to the built aDBA.dacpac. Defaults to sql/bin/Release/aDBA.dacpac at the repo root.

.PARAMETER Recreate
    Drop + recreate the empty aDBA_demo before publishing (guaranteed-fresh demo DB).
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$SqlInstance = $env:ADBA_SQL_INSTANCE,
    [string]$Database    = 'aDBA_demo',
    [string]$DacpacPath,
    [switch]$Recreate
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '_guard.ps1')
. (Join-Path $PSScriptRoot '_lib.ps1')

$Database = Assert-aDBADemoTarget -Database $Database

if ([string]::IsNullOrWhiteSpace($SqlInstance)) {
    throw 'SqlInstance is required (pass -SqlInstance or set ADBA_SQL_INSTANCE).'
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if ([string]::IsNullOrWhiteSpace($DacpacPath)) {
    $DacpacPath = Join-Path $repoRoot 'sql/bin/Release/aDBA.dacpac'
}

Write-Step -Message 'aDBA demo - 01 DEPLOY product into aDBA_demo' -Detail "instance '$SqlInstance' | DB '$Database' | dacpac '$DacpacPath'"

if (-not (Test-Path -LiteralPath $DacpacPath)) {
    throw "DACPAC not found at '$DacpacPath'. Build it first (dotnet build sql/aDBA.Database.sqlproj -c Release)."
}

# --- optional fresh recreate (connect to master, guarded) -------------------
if ($Recreate) {
    Write-Host "[01] -Recreate: dropping + creating empty '$Database' (guarded against 'aDBA')." -ForegroundColor Yellow
    # Run in master; the inline guard rejects @TargetDb='aDBA' AND a wrong DB_NAME.
    $recreateSql = @"
SET NOCOUNT ON;
DECLARE @TargetDb sysname = N'$Database';
IF UPPER(@TargetDb) = N'ADBA' THROW 51001, N'demo guard: refusing to recreate the live aDBA database.', 1;
IF DB_ID(@TargetDb) IS NOT NULL
BEGIN
    DECLARE @sql nvarchar(max) =
        N'ALTER DATABASE ' + QUOTENAME(@TargetDb) + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE;' +
        N'DROP DATABASE ' + QUOTENAME(@TargetDb) + N';';
    EXEC sys.sp_executesql @sql;
    PRINT '[01] Dropped existing ' + @TargetDb + '.';
END
DECLARE @create nvarchar(max) = N'CREATE DATABASE ' + QUOTENAME(@TargetDb) + N';';
EXEC sys.sp_executesql @create;
PRINT '[01] Created empty ' + @TargetDb + '.';
"@
    if ($PSCmdlet.ShouldProcess($Database, 'DROP + CREATE empty database in master')) {
        # Connect to master for the recreate; Invoke-DemoSql still refuses 'aDBA'.
        Invoke-DemoSql -SqlInstance $SqlInstance -Database 'master' -Query $recreateSql | Out-Null
    }
}

# --- publish the product DACPAC into aDBA_demo ------------------------------
$installer = Join-Path $repoRoot 'Install-aDBA.ps1'
if (-not (Test-Path -LiteralPath $installer)) {
    throw "Install-aDBA.ps1 not found at '$installer'."
}

Write-Host "[01] Publishing product DACPAC into '$Database' via Install-aDBA.ps1 -SkipJobs (manual cadence)." -ForegroundColor Green

if ($PSCmdlet.ShouldProcess($Database, 'Publish aDBA DACPAC (Install-aDBA.ps1 -SkipJobs)')) {
    & $installer -SqlInstance $SqlInstance -Database $Database -DacpacPath $DacpacPath -SkipJobs
    if ($LASTEXITCODE -ne 0) {
        throw "Install-aDBA.ps1 exited $LASTEXITCODE."
    }
}

Write-Host "[01] Deploy complete. Verify with: tools/Verify-Install.ps1 -SqlInstance '$SqlInstance' -Database '$Database'" -ForegroundColor Green
Write-Host "[01] EngineEdition probe + objects created are narrated by Install-aDBA above." -ForegroundColor DarkGray
