<#
.SYNOPSIS
    Builds the aDBA release zip: the installer, scripts, docs and the ready-built DACPACs.

.DESCRIPTION
    Packs the committed files of the current commit (git archive), without the source,
    tests and repository settings, and adds the DACPACs from sql/bin/Release. The zip
    unpacks to one folder, adba-<version>, and Install-aDBA.ps1 runs from there as is.
    Writes a SHA-256 checksum file next to the zip. CI runs it for every change.

.PARAMETER Tag
    Release tag, such as v1.0.0. When given, it must match the version in
    sql/Scripts/PostDeploy/Seed.Versions.sql.

.PARAMETER OutDir
    Folder for the zip and its checksum. Default: out, in the repository.

.EXAMPLE
    ./tools/New-ReleasePackage.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Tag = '',
    [string]$OutDir = ''
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (-not $OutDir) { $OutDir = Join-Path $root 'out' }

$seed = Get-Content -LiteralPath (Join-Path $root 'sql/Scripts/PostDeploy/Seed.Versions.sql') -Raw
if ($seed -notmatch "\(N'(\d+\.\d+\.\d+[^']*)', N'") { throw 'No product version found in Seed.Versions.sql.' }
$version = $Matches[1]
if ($Tag -and $Tag -ne "v$version") {
    throw "The tag is $Tag but Seed.Versions.sql says $version. Change one of them."
}

$dacpacs = 'aDBA.dacpac', 'master.dacpac', 'msdb.dacpac' | ForEach-Object {
    $path = Join-Path $root "sql/bin/Release/$_"
    if (-not (Test-Path -LiteralPath $path)) { throw "Missing $path. Build the DACPAC first (docs/BUILD.md)." }
    $path
}

$name = "adba-$version"
$zip = Join-Path $OutDir "$name.zip"
if (-not $PSCmdlet.ShouldProcess($zip, 'Create release package')) { return }

New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$archive = @(
    '-C', $root, 'archive', '--format=zip', "--prefix=$name/", "--output=$zip"
    # An untracked file is added under the prefix that comes before it.
    "--prefix=$name/sql/bin/Release/"
) + ($dacpacs | ForEach-Object { "--add-file=$_" }) + @(
    "--prefix=$name/", 'HEAD', '--', '.'
    ':(exclude).github', ':(exclude).gitignore', ':(exclude)tests', ':(exclude)sql'
)
& git @archive
if ($LASTEXITCODE -ne 0) { throw "git archive failed ($LASTEXITCODE)." }

$hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
Set-Content -LiteralPath "$zip.sha256" -Value "$hash  $name.zip" -Encoding ascii
Write-Host "$zip ($([math]::Round((Get-Item -LiteralPath $zip).Length / 1MB, 1)) MB)"
Write-Host "SHA-256 $hash"
