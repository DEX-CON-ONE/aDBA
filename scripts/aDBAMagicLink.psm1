<#
.SYNOPSIS
    aDBA magic-link token helpers (ADR-008 / ADR-010): mint, hash, verify.

.DESCRIPTION
    A magic-link token is: a random nonce, HMAC-signed with the local signing key, single-use
    and time-boxed. The TOKEN is embedded in the actionable message link; only its HASH
    (SHA2_256 over the token) is written to adba.approval.token_hash — so the database NEVER
    holds the secret (ADR-010). The endpoint recomputes the hash from the presented token and
    asks the DB to match it (adba.usp_approval_decide).

    Token wire format (URL-safe base64, single opaque string):
        base64url( approval_id . expires_unix . nonce . hmac )
    where hmac = HMAC-SHA256(signingKey, "approval_id.expires_unix.nonce").

    This module does NOT post anything and reads no config; the caller supplies the signing
    key (from the local secret store). Verification is constant-time (no early-exit timing
    leak) and tokens are never written to any log by these functions.
#>

Set-StrictMode -Version Latest

function ConvertTo-Base64Url {
    param([byte[]]$Bytes)
    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function ConvertFrom-Base64Url {
    param([string]$Text)
    $s = $Text.Replace('-', '+').Replace('_', '/')
    switch ($s.Length % 4) { 2 { $s += '==' } 3 { $s += '=' } }
    return [Convert]::FromBase64String($s)
}

function Get-HmacSha256 {
    param([string]$Message, [string]$Key)
    $keyBytes = [Text.Encoding]::UTF8.GetBytes($Key)
    $hmac = [System.Security.Cryptography.HMACSHA256]::new($keyBytes)
    try   { return $hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes($Message)) }
    finally { $hmac.Dispose() }
}

# SHA2_256(token) as a byte[] — exactly what gets stored in adba.approval.token_hash
# (matches T-SQL HASHBYTES('SHA2_256', token)).
function Get-TokenHashBytes {
    param([string]$Token)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    # The leading comma is load-bearing: without it PowerShell ENUMERATES the byte[] on
    # return and the caller receives Object[] -- SqlClient then fails with "No mapping exists
    # from object type System.Object[]" when it is bound to a varbinary parameter.
    try   { return , $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Token)) }
    finally { $sha.Dispose() }
}

function ConvertTo-SqlVarbinaryLiteral {
    param([byte[]]$Bytes)
    return '0x' + (($Bytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

# Mint a single-use, time-boxed, HMAC-signed token for one approval.
function New-aDBAMagicLinkToken {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][long]$ApprovalId,
        [Parameter(Mandatory)][string]$SigningKey,
        [int]$TtlMinutes = 1440
    )
    if ([string]::IsNullOrWhiteSpace($SigningKey)) {
        throw "Cannot mint a magic-link token: HMAC signing key is absent in the local secret store."
    }
    $expiresUnix = [DateTimeOffset]::UtcNow.AddMinutes($TtlMinutes).ToUnixTimeSeconds()
    $nonceBytes  = [byte[]]::new(16)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($nonceBytes) } finally { $rng.Dispose() }
    $nonce = ConvertTo-Base64Url $nonceBytes

    $payload = "$ApprovalId.$expiresUnix.$nonce"
    $sig     = ConvertTo-Base64Url (Get-HmacSha256 -Message $payload -Key $SigningKey)
    $token   = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes("$payload.$sig"))

    $hashBytes = Get-TokenHashBytes -Token $token
    return [pscustomobject]@{
        Token            = $token
        TokenHashSql     = ConvertTo-SqlVarbinaryLiteral $hashBytes  # for the DB write
        ExpiresUtc       = [DateTimeOffset]::FromUnixTimeSeconds($expiresUnix).UtcDateTime
        ApprovalId       = $ApprovalId
    }
}

# Verify a presented token: structure + HMAC (constant-time) + not-expired. Returns the
# parsed approval_id and the token-hash to hand to the DB, or $null if invalid. NEVER logs
# the token.
function Test-aDBAMagicLinkToken {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Token,
        [Parameter(Mandatory)][string]$SigningKey
    )
    if ([string]::IsNullOrWhiteSpace($SigningKey)) {
        throw "Cannot verify a magic-link token: HMAC signing key is absent."
    }
    try {
        $decoded = [Text.Encoding]::UTF8.GetString((ConvertFrom-Base64Url $Token))
    }
    catch { return $null }

    $parts = $decoded.Split('.')
    if ($parts.Count -ne 4) { return $null }
    $approvalId  = $parts[0]
    $expiresUnix = $parts[1]
    $nonce       = $parts[2]
    $presentedSig = $parts[3]

    [long]$aid = 0; [long]$exp = 0
    if (-not [long]::TryParse($approvalId, [ref]$aid)) { return $null }
    if (-not [long]::TryParse($expiresUnix, [ref]$exp)) { return $null }

    $payload  = "$approvalId.$expiresUnix.$nonce"
    $expected = ConvertTo-Base64Url (Get-HmacSha256 -Message $payload -Key $SigningKey)

    # Constant-time compare (no early exit on first mismatching char).
    $a = [Text.Encoding]::UTF8.GetBytes($presentedSig)
    $b = [Text.Encoding]::UTF8.GetBytes($expected)
    $diff = $a.Length -bxor $b.Length
    $max = [Math]::Max($a.Length, $b.Length)
    for ($k = 0; $k -lt $max; $k++) {
        $av = if ($k -lt $a.Length) { $a[$k] } else { 0 }
        $bv = if ($k -lt $b.Length) { $b[$k] } else { 0 }
        $diff = $diff -bor ($av -bxor $bv)
    }
    if ($diff -ne 0) { return $null }

    if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge $exp) {
        return [pscustomobject]@{ Valid = $false; Expired = $true; ApprovalId = $aid; TokenHashSql = $null }
    }

    $hashBytes = Get-TokenHashBytes -Token $Token
    return [pscustomobject]@{
        Valid        = $true
        Expired      = $false
        ApprovalId   = $aid
        TokenHashSql = ConvertTo-SqlVarbinaryLiteral $hashBytes
    }
}

Export-ModuleMember -Function New-aDBAMagicLinkToken, Test-aDBAMagicLinkToken,
    Get-TokenHashBytes, ConvertTo-SqlVarbinaryLiteral, ConvertTo-Base64Url, ConvertFrom-Base64Url
