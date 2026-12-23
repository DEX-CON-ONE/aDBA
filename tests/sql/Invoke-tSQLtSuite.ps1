<#
Invoke-tSQLtSuite.ps1

End-to-end tSQLt runner for the aDBA DACPAC against a DISPOSABLE SQL Server.

Steps:
  1. Create a throwaway test database.
  2. Publish sql/bin/Release/aDBA.dacpac into it with sqlpackage.
  3. Enable CLR on the disposable TEST instance (clr strict security = 0 so the
     unsigned tSQLt assembly loads WITHOUT TRUSTWORTHY ON; the published database
     stays no-CLR / TRUSTWORTHY OFF, as the contract test asserts).
  4. Install tSQLt (downloaded release) into the test DB.
  5. Load the aDBA test class (tests/sql/TestClass.aDBA.sql).
  6. Run tSQLt.RunAll, emit JUnit XML, and FAIL (exit 1) on any failed/errored test.
  7. Run EndToEnd.aDBA.sql: cases that need real databases and BACKUP, which SQL Server
     does not allow inside the transaction tSQLt wraps around each test.
  8. Run Invoke-SenderTest.ps1: the real notification sender against a fake mail and chat
     server on this machine.
  9. Run Invoke-LeastPrivilegeTest.ps1 in a second, new database: the limited job login and
     the database roles.

Designed for the CI service-container path (SQL Server in a sidecar container)
but works against any reachable disposable instance.

Required:
  -ServerName   e.g. 'localhost,1433'
  -SaPassword   sa password for the disposable instance (from a CI secret)

Optional:
  -DatabaseName        default 'aDBA_citest'
  -DacpacPath          default 'sql/bin/Release/aDBA.dacpac'
  -PublishProfile      default 'sql/aDBA.publish.xml'
  -TestClassPath       default 'tests/sql/TestClass.aDBA.sql'
  -EndToEndPath        default 'tests/sql/EndToEnd.aDBA.sql'
  -ResultsPath         default 'tSQLt.results.xml'
  -TSqltDownloadUrl    default the official tsqlt.org latest-zip endpoint
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSAvoidUsingPlainTextForPassword', 'SaPassword',
    Justification = 'CI passes the disposable-instance sa password as a plain string from a GitHub Actions secret env var; it is consumed directly by sqlcmd/sqlpackage CLI args. Not a user-credential prompt.')]
# PSReviewUnusedParameter does not follow a parameter into the function that uses it.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'DacpacPath')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'PublishProfile')]
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$ServerName,
    [Parameter(Mandatory)] [string]$SaPassword,
    [string]$DatabaseName   = 'aDBA_citest',
    [string]$RepoRoot       = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
    [string]$DacpacPath     = 'sql/bin/Release/aDBA.dacpac',
    [string]$PublishProfile = 'sql/aDBA.publish.xml',
    [string]$TestClassPath  = 'tests/sql/TestClass.aDBA.sql',
    [string]$EndToEndPath   = 'tests/sql/EndToEnd.aDBA.sql',
    [string]$ResultsPath    = 'tSQLt.results.xml',
    # Official tSQLt distribution (tsqlt.org serves the current release zip
    # directly: Content-Disposition filename tSQLt_V1.0.xxxx.zip). tSQLt does not
    # publish GitHub Releases, so this is the canonical source.
    [string]$TSqltDownloadUrl = 'https://tsqlt.org/download/tsqlt/'
)

$ErrorActionPreference = 'Stop'
Set-Location $RepoRoot

function Resolve-Tool {
    param([string]$Name, [string[]]$Candidates)
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($c in $Candidates) { if (Test-Path $c) { return $c } }
    throw "$Name not found on PATH or known locations."
}

$sqlcmd     = Resolve-Tool -Name 'sqlcmd'     -Candidates @('/opt/mssql-tools18/bin/sqlcmd','/opt/mssql-tools/bin/sqlcmd')
$sqlpackage = Resolve-Tool -Name 'sqlpackage' -Candidates @("$HOME/.dotnet/tools/sqlpackage")

# sqlcmd 18+ defaults to encrypted connections needing a trusted cert; -C trusts
# the self-signed server cert (fine for a disposable CI instance).
$sqlcmdCommon = @('-S', $ServerName, '-U', 'sa', '-P', $SaPassword, '-C', '-b')

function Invoke-Sql {
    param([string]$Query, [string]$Database = 'master')
    & $sqlcmd @sqlcmdCommon -d $Database -Q $Query
    if ($LASTEXITCODE -ne 0) { throw "sqlcmd query failed (db=$Database): $Query" }
}
function Invoke-SqlFile {
    param([string]$File, [string]$Database)
    & $sqlcmd @sqlcmdCommon -d $Database -i $File
    if ($LASTEXITCODE -ne 0) { throw "sqlcmd file failed (db=$Database): $File" }
}

function New-TestDatabase {
    param([string]$Name)
    Invoke-Sql -Query "IF DB_ID('$Name') IS NOT NULL BEGIN ALTER DATABASE [$Name] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$Name]; END; CREATE DATABASE [$Name];"
}
function Publish-TestDatabase {
    param([string]$Name)
    & $sqlpackage /Action:Publish `
        /SourceFile:$DacpacPath `
        /Profile:$PublishProfile `
        /TargetServerName:$ServerName `
        /TargetDatabaseName:$Name `
        /TargetUser:sa `
        /TargetPassword:$SaPassword `
        /TargetTrustServerCertificate:True `
        /p:CreateNewDatabase=False
    if ($LASTEXITCODE -ne 0) { throw "sqlpackage publish failed." }
}

Write-Host "== 1. (Re)create disposable test database [$DatabaseName] =="
New-TestDatabase -Name $DatabaseName

Write-Host "== 2. Publish DACPAC to [$DatabaseName] =="
Publish-TestDatabase -Name $DatabaseName

Write-Host "== 3. Enable CLR on the TEST instance only =="
# 'clr strict security' = 0 lets tSQLt's unsigned CLR assembly load on SQL Server
# 2017+ WITHOUT setting the database TRUSTWORTHY ON. The published database is left
# TRUSTWORTHY OFF (its model default) so the no-CLR/trustworthy-off contract test
# passes against the same DB the DACPAC is published into.
Invoke-Sql -Query "EXEC sp_configure 'show advanced options', 1; RECONFIGURE; EXEC sp_configure 'clr enabled', 1; RECONFIGURE; EXEC sp_configure 'clr strict security', 0; RECONFIGURE;"

Write-Host "== 4. Install tSQLt (from $TSqltDownloadUrl) =="
$tsqltZip = Join-Path ([System.IO.Path]::GetTempPath()) 'tSQLt.zip'
$tsqltDir = Join-Path ([System.IO.Path]::GetTempPath()) 'tSQLt'
if (Test-Path $tsqltDir) { Remove-Item $tsqltDir -Recurse -Force }
Write-Host "Downloading tSQLt..."
Invoke-WebRequest -Uri $TSqltDownloadUrl -OutFile $tsqltZip -UseBasicParsing
Expand-Archive -Path $tsqltZip -DestinationPath $tsqltDir -Force
$tsqltClass = Get-ChildItem -Path $tsqltDir -Recurse -Filter 'tSQLt.class.sql' | Select-Object -First 1
if (-not $tsqltClass) { throw "tSQLt.class.sql not found in extracted release." }

# PrepareServer enables the SQLCLR bits tSQLt needs, then load the framework.
$prepare = Get-ChildItem -Path $tsqltDir -Recurse -Filter 'PrepareServer.sql' | Select-Object -First 1
if ($prepare) { Invoke-SqlFile -File $prepare.FullName -Database $DatabaseName }
Invoke-SqlFile -File $tsqltClass.FullName -Database $DatabaseName

Write-Host "== 5. Load aDBA test class =="
Invoke-SqlFile -File $TestClassPath -Database $DatabaseName

Write-Host "== 6. Run tSQLt suite =="
# RunAll then export JUnit-style results. tSQLt.RunAll does not throw on test
# failures, so we inspect tSQLt.TestResult afterwards and set the exit code.
& $sqlcmd @sqlcmdCommon -d $DatabaseName -Q "EXEC tSQLt.RunAll;"
# Export results regardless of pass/fail.
& $sqlcmd @sqlcmdCommon -d $DatabaseName -y0 -h-1 -Q "SET NOCOUNT ON; EXEC tSQLt.XmlResultFormatter;" | Out-File -FilePath $ResultsPath -Encoding utf8
Write-Host "Wrote results to $ResultsPath"

$failQuery = "SET NOCOUNT ON; SELECT COUNT(*) FROM tSQLt.TestResult WHERE Result <> 'Success';"
$failCount = (& $sqlcmd @sqlcmdCommon -d $DatabaseName -h-1 -W -Q $failQuery | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1)
$totalQuery = "SET NOCOUNT ON; SELECT COUNT(*) FROM tSQLt.TestResult;"
$total = (& $sqlcmd @sqlcmdCommon -d $DatabaseName -h-1 -W -Q $totalQuery | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1)

Write-Host "tSQLt: $total test(s) run, $failCount failure(s)."
& $sqlcmd @sqlcmdCommon -d $DatabaseName -Q "SELECT Class, TestCase, Result, Msg FROM tSQLt.TestResult ORDER BY Id;"

if ([int]$total -eq 0) { Write-Host "No tSQLt tests ran — failing." -ForegroundColor Red; exit 1 }
if ([int]$failCount -gt 0) { Write-Host "tSQLt suite FAILED." -ForegroundColor Red; exit 1 }

Write-Host "tSQLt suite PASSED." -ForegroundColor Green

Write-Host "== 7. Run the end-to-end script (real databases and backups) =="
Invoke-SqlFile -File $EndToEndPath -Database $DatabaseName
Write-Host "End-to-end script PASSED." -ForegroundColor Green

Write-Host "== 8. Run the notification sender against a fake mail and chat server =="
& (Join-Path $PSScriptRoot 'Invoke-SenderTest.ps1') -ServerName $ServerName -SaPassword $SaPassword -DatabaseName $DatabaseName -RepoRoot $RepoRoot
Write-Host "Sender test PASSED." -ForegroundColor Green

$roleDatabase = "${DatabaseName}_roles"
Write-Host "== 9. Check the job login and the database roles in [$roleDatabase] =="
New-TestDatabase -Name $roleDatabase
Publish-TestDatabase -Name $roleDatabase
& (Join-Path $PSScriptRoot 'Invoke-LeastPrivilegeTest.ps1') -ServerName $ServerName -SaPassword $SaPassword -DatabaseName $roleDatabase
if ($LASTEXITCODE -ne 0) { throw 'Least-privilege test failed.' }
exit 0
