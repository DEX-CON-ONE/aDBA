<#
.SYNOPSIS
    Signing, checking and key storage for the summaries servers send to the central server (ADR-003).

.DESCRIPTION
    A summary is posted over HTTPS with three headers:
        X-aDBA-Key-Id     the name of the server's key
        X-aDBA-Timestamp  when it was sent (Unix seconds)
        X-aDBA-Signature  sha256=<hex HMAC-SHA256 of "v1\n<key id>\n<timestamp>\n<body>">
    The timestamp is signed, so a copied request stops working after a few minutes.

    Every server has its own key. The central server keeps them in a local file (ADR-010: never in
    the database, never in the repository); a server's own key is in its notify.secrets.json.
#>

Set-StrictMode -Version Latest
# A caller's setting does not reach a module, and a key file that was not written must not look written.
$ErrorActionPreference = 'Stop'

function Get-aDBARollupSignature {
    <# The signature header value for one request. #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$KeyId,
        [Parameter(Mandatory)][long]$Timestamp,
        [Parameter(Mandatory)][string]$Body,
        [Parameter(Mandatory)][string]$Key
    )
    $hmac = [System.Security.Cryptography.HMACSHA256]::new([Text.Encoding]::UTF8.GetBytes($Key))
    try { $hash = $hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes("v1`n$KeyId`n$Timestamp`n$Body")) }
    finally { $hmac.Dispose() }
    return 'sha256=' + [System.BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant()
}

function Test-aDBARollupSignature {
    <#
    .SYNOPSIS
        Returns 'ok', 'invalid' or 'clock'. 'clock' is only ever returned for a correct signature,
        so it tells an outsider nothing.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][AllowEmptyString()][string]$KeyId,
        [AllowNull()][AllowEmptyString()][string]$Timestamp,
        [AllowNull()][AllowEmptyString()][string]$Signature,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Body,
        [Parameter(Mandatory)][hashtable]$Keys,
        [int]$ToleranceSeconds = 300,
        [datetime]$UtcNow = [datetime]::UtcNow
    )
    [long]$sent = 0
    if (-not $KeyId -or -not $Signature -or -not $Body -or -not [long]::TryParse($Timestamp, [ref]$sent)) { return 'invalid' }

    $known = $Keys.ContainsKey($KeyId)
    $key = if ($known) { [string]$Keys[$KeyId] } else { 'unknown' }
    $expected = Get-aDBARollupSignature -KeyId $KeyId -Timestamp $sent -Body $Body -Key $key
    $a = [Text.Encoding]::UTF8.GetBytes($Signature); $b = [Text.Encoding]::UTF8.GetBytes($expected)
    $diff = $a.Length -bxor $b.Length
    for ($i = 0; $i -lt $b.Length; $i++) { $diff = $diff -bor ($b[$i] -bxor $(if ($i -lt $a.Length) { $a[$i] } else { 0 })) }
    if ($diff -ne 0 -or -not $known) { return 'invalid' }

    $now = [DateTimeOffset]::new([datetime]::SpecifyKind($UtcNow, [DateTimeKind]::Utc)).ToUnixTimeSeconds()
    if ([math]::Abs($now - $sent) -gt $ToleranceSeconds) { return 'clock' }
    return 'ok'
}

function Test-aDBARollupUrl {
    <# HTTPS, or HTTP to this machine only, unless the operator has said the network is already encrypted. #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Url, [bool]$AllowHttp = $false)
    $uri = $null
    if (-not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri)) { return $false }
    if ($uri.Scheme -eq 'https') { return $true }
    return ($uri.Scheme -eq 'http' -and ($uri.IsLoopback -or $AllowHttp))
}

function New-aDBARollupKey {
    <# 32 random bytes as text. #>
    [CmdletBinding()]
    [OutputType([string])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Returns a value; changes nothing.')]
    param()
    $bytes = [byte[]]::new(32)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return [Convert]::ToBase64String($bytes)
}

function Read-aDBARollupKeyFile {
    <# Key id -> key. Names differ by more than upper and lower case, as in the database. A missing file is an empty list. #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Path)
    $keys = @{}   # ignores case
    if (Test-Path -LiteralPath $Path) {
        $json = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        foreach ($p in $json.keys.PSObject.Properties) {
            # 'local' is how the central server marks its own summary; it must never arrive by network.
            if ($p.Name -ne 'local' -and -not [string]::IsNullOrWhiteSpace([string]$p.Value)) { $keys[$p.Name] = [string]$p.Value }
        }
    }
    return $keys
}

function Write-aDBARollupKeyFile {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][hashtable]$Keys)
    if (-not $PSCmdlet.ShouldProcess($Path, 'Write key file')) { return }
    # GetEnumerator and get_Count, because a key named 'Keys' or 'Count' would hide the property.
    $sorted = [ordered]@{}
    foreach ($e in ($Keys.GetEnumerator() | Sort-Object -Property Name)) { if ($e.Name -ne 'local') { $sorted[[string]$e.Name] = [string]$e.Value } }
    $json = [ordered]@{ _comment = 'aDBA central server: one key per reporting server. Secret. Managed by Set-aDBAFleetServer.ps1.'; keys = $sorted } | ConvertTo-Json

    # Written beside the target, checked, then moved over it: the receiver never reads half a file,
    # and a full disk leaves the old file alone. Owner and permissions stay as the operator set them.
    $windows = $env:OS -eq 'Windows_NT'
    $exists = Test-Path -LiteralPath $Path
    $temp = "$Path.tmp"
    try {
        Set-Content -LiteralPath $temp -Value '' -Encoding UTF8
        if ($windows) { Invoke-KeyFileCommand icacls $temp /inheritance:r /grant:r '*S-1-5-32-544:F' '*S-1-5-18:F' "$([System.Security.Principal.WindowsIdentity]::GetCurrent().Name):F" }
        else { Invoke-KeyFileCommand chmod 600 $temp }
        Set-Content -LiteralPath $temp -Value $json -Encoding UTF8
        if ((Read-aDBARollupKeyFile -Path $temp).get_Count() -ne $sorted.get_Count()) { throw 'the new file could not be read back' }
        if (-not $exists) { Move-Item -LiteralPath $temp -Destination $Path }
        elseif ($windows) { [System.IO.File]::Replace($temp, $Path, [NullString]::Value) }   # keeps the target's permissions; $null would arrive as ''
        else {
            Invoke-KeyFileCommand chown "--reference=$Path" $temp
            Invoke-KeyFileCommand chmod "--reference=$Path" $temp
            Move-Item -LiteralPath $temp -Destination $Path -Force
        }
    }
    catch {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
        throw "The key file $Path was not changed: $($_.Exception.Message)"
    }
}

function Invoke-KeyFileCommand {
    <# Runs a system command and throws when it fails. #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][string]$Command, [Parameter(ValueFromRemainingArguments)][string[]]$Argument)
    $said = & $Command @Argument 2>&1
    if ($LASTEXITCODE -ne 0) { throw "$Command failed: $said" }
}

Export-ModuleMember -Function Get-aDBARollupSignature, Test-aDBARollupSignature, Test-aDBARollupUrl, New-aDBARollupKey, Read-aDBARollupKeyFile, Write-aDBARollupKeyFile
