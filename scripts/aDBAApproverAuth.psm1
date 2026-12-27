<#
.SYNOPSIS
    Sign-in for the aDBA app: named people, their roles, password checks and sessions.

.DESCRIPTION
    Approvers are named accounts in a LOCAL file (approvers.json beside this module, or the
    path given), written by Set-aDBAApprover.ps1. Like every other aDBA secret they are never
    held in the database or the repository (ADR-010). Only a salted PBKDF2-SHA256 hash of each
    password is stored.

    Each person has a role, read from the file at every request, so a change counts at once:
      approver  sees everything, decides, requests and cancels changes
      admin     also changes settings and accepts risks
    An account from before roles existed is an approver.

    Sessions live in the memory of the approval endpoint. Restarting it signs everyone out.

      * The browser holds a random 256-bit session id; the endpoint holds only its hash.
      * A session ends after 30 minutes without use, after 8 hours in any case, when its
        account is removed or disabled, and when its password changes.
      * Five wrong passwords for one name from one address lock that pair for 15 minutes, and
        20 wrong passwords from one address, over all names, lock that address. Nothing locks
        everyone out, because a stranger could then do that on purpose. An IPv6 network (/64)
        counts as one address.
      * An unknown name costs the same time as a wrong password.

    This module does no I/O except reading and writing the approver file, and never logs a
    password, hash or session id.
#>

Set-StrictMode -Version Latest

# OWASP Password Storage Cheat Sheet value for PBKDF2-HMAC-SHA256.
$script:Pbkdf2Iterations   = 600000
$script:MinPasswordLength  = 12
$script:SessionIdleMinutes = 30
$script:SessionMaxHours    = 8
$script:LockoutThreshold   = 5
$script:AddressThreshold   = 20   # wrong passwords from one address, over all names
$script:LockoutMinutes     = 15

$script:Sessions = [System.Collections.Generic.Dictionary[string, hashtable]]::new()
$script:Failures = [System.Collections.Generic.List[hashtable]]::new()

function Get-RandomBase64Url {
    param([int]$ByteCount)
    $bytes = [byte[]]::new($ByteCount)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Get-TextHash {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return [Convert]::ToBase64String($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) }
    finally { $sha.Dispose() }
}

function Test-BytesEqual {
    # Constant-time for equal lengths; both inputs here are always fixed-length hashes.
    param([byte[]]$Left, [byte[]]$Right)
    if ($Left.Length -ne $Right.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $Left.Length; $i++) { $diff = $diff -bor ($Left[$i] -bxor $Right[$i]) }
    return ($diff -eq 0)
}

function Get-PasswordHashByte {
    param([string]$Secret, [byte[]]$Salt, [int]$Iterations)
    $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::new(
        [Text.Encoding]::UTF8.GetBytes($Secret), $Salt, $Iterations,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    try { return , $kdf.GetBytes(32) } finally { $kdf.Dispose() }
}

function Get-aDBAApproverPath {
    <#
    .SYNOPSIS
        Returns the approver file path: the one given, else ADBA_APPROVERS_PATH, else approvers.json here.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Path)
    if (-not [string]::IsNullOrWhiteSpace($Path)) { return $Path }
    if (-not [string]::IsNullOrWhiteSpace($env:ADBA_APPROVERS_PATH)) { return $env:ADBA_APPROVERS_PATH }
    return (Join-Path $PSScriptRoot 'approvers.json')
}

function Get-aDBAApprover {
    <#
    .SYNOPSIS
        Reads the approver accounts. Returns nothing when the file does not exist.
    .DESCRIPTION
        A file that exists but cannot be read throws, so a damaged file never looks like
        "no accounts yet".
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try { $doc = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json }
    catch { throw "Approver file '$Path' is not valid JSON: $($_.Exception.Message)" }
    foreach ($a in @($doc.approvers)) { if ($null -ne $a) { $a } }
}

function Protect-ApproverFile {
    # Only the owner (and on Windows, administrators and SYSTEM) may read the file.
    param([string]$Path)
    if ($env:OS -eq 'Windows_NT') {
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        & icacls $Path /inheritance:r /grant:r "*${me}:(F)" '*S-1-5-18:(F)' '*S-1-5-32-544:(F)' | Out-Null
    }
    else { & chmod 600 -- $Path }
    if ($LASTEXITCODE -ne 0) { throw "Could not restrict access to '$Path'." }
}

function Save-ApproverList {
    param([string]$Path, [object[]]$Approvers)
    # Write beside the target and swap, so the endpoint never reads a half-written file.
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        New-Item -ItemType File -Path $temp | Out-Null
        Protect-ApproverFile -Path $temp
        [ordered]@{ version = 1; approvers = @($Approvers) } | ConvertTo-Json -Depth 4 |
            Set-Content -LiteralPath $temp -Encoding UTF8
        if ($env:OS -eq 'Windows_NT' -and (Test-Path -LiteralPath $Path)) {
            # Keeps the permissions of the file it replaces, such as read access for the endpoint's account.
            [System.IO.File]::Replace($temp, [System.IO.Path]::GetFullPath($Path), [NullString]::Value)
        }
        else { Move-Item -LiteralPath $temp -Destination $Path -Force }
    }
    finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } }
}

function Set-aDBAApproverPassword {
    <#
    .SYNOPSIS
        Adds an approver, or changes an existing approver's password. Without -Role an existing
        person keeps theirs, and a new one is an approver.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        # Recorded as the approver of each decision, so it is limited to plain characters.
        [Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._@\\-]{0,63}$')][string]$Name,
        [Parameter(Mandatory = $true)][securestring]$Password,
        [ValidateSet('approver', 'admin')][string]$Role
    )
    $secret = [System.Net.NetworkCredential]::new('', $Password).Password
    if ($secret.Length -lt $script:MinPasswordLength) {
        throw "The password must be at least $($script:MinPasswordLength) characters long."
    }
    if (-not $PSCmdlet.ShouldProcess($Path, "Set the password of approver '$Name'")) { return }

    $salt = [byte[]]::new(16)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($salt) } finally { $rng.Dispose() }
    # Not assigned to $Role: a parameter with ValidateSet refuses the empty value along the way.
    $newRole = $Role
    if (-not $newRole) { $newRole = Get-aDBAApproverRole -Path $Path -Name $Name }
    if (-not $newRole) { $newRole = 'approver' }
    $entry = [pscustomobject][ordered]@{
        name       = $Name
        role       = $newRole
        iterations = $script:Pbkdf2Iterations
        salt       = [Convert]::ToBase64String($salt)
        hash       = [Convert]::ToBase64String((Get-PasswordHashByte -Secret $secret -Salt $salt -Iterations $script:Pbkdf2Iterations))
        changedUtc = [datetime]::UtcNow.ToString('o')
    }
    $others = @(Get-aDBAApprover -Path $Path | Where-Object { $_.name -ne $Name })
    Save-ApproverList -Path $Path -Approvers ($others + $entry)
}

function Get-aDBAApproverRole {
    <#
    .SYNOPSIS
        Returns 'admin' or 'approver', or $null when there is no such person.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Name)
    $account = Get-aDBAApprover -Path $Path | Where-Object { $_.name -eq $Name } | Select-Object -First 1
    if (-not $account) { return $null }
    if ($account.PSObject.Properties['role'] -and $account.role -eq 'admin') { return 'admin' }
    return 'approver'
}

function Set-aDBAApproverRole {
    <#
    .SYNOPSIS
        Changes a person's role and keeps their password.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][ValidateSet('approver', 'admin')][string]$Role
    )
    $all = @(Get-aDBAApprover -Path $Path)
    $account = $all | Where-Object { $_.name -eq $Name } | Select-Object -First 1
    if (-not $account) { throw "There is no approver named '$Name'." }
    if ($PSCmdlet.ShouldProcess($Path, "Make '$Name' $Role")) {
        $account | Add-Member -NotePropertyName role -NotePropertyValue $Role -Force
        Save-ApproverList -Path $Path -Approvers $all
    }
}

function Remove-aDBAApprover {
    <#
    .SYNOPSIS
        Removes an approver. Their open sessions end at their next request.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Name
    )
    $all = @(Get-aDBAApprover -Path $Path)
    if (-not ($all | Where-Object { $_.name -eq $Name })) { throw "There is no approver named '$Name'." }
    if ($PSCmdlet.ShouldProcess($Path, "Remove approver '$Name'")) {
        Save-ApproverList -Path $Path -Approvers @($all | Where-Object { $_.name -ne $Name })
    }
}

function Get-aDBAClientAddress {
    <#
    .SYNOPSIS
        Returns the address to count failed sign-ins against.
    .DESCRIPTION
        Behind a reverse proxy every request comes from the proxy, so one person's wrong
        passwords would lock everybody. The proxy adds the real address as the LAST entry of
        the header; earlier entries come from the client and prove nothing.
    #>
    [CmdletBinding()]
    param([string]$RemoteAddress, [AllowNull()][string]$HeaderValue)
    $last = ([string]$HeaderValue).Split(',')[-1].Trim()
    $parsed = $null
    if ($last -and [System.Net.IPAddress]::TryParse($last, [ref]$parsed)) { return $parsed.ToString() }
    return $RemoteAddress
}

function Test-aDBAApproverSignIn {
    <#
    .SYNOPSIS
        Checks a name and password. Returns Status 'ok' | 'denied' | 'locked', and the stored Name.
    .PARAMETER Now
        Evaluation instant (UTC), for tests.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'Password',
        Justification = 'The value arrives as text in an HTTP form post and is hashed at once.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '',
        Justification = 'Verifies a submitted sign-in form; there is no PSCredential to accept.')]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [AllowEmptyString()][string]$Name,
        [AllowEmptyString()][string]$Password,
        [string]$RemoteAddress = '',
        [datetime]$Now = [datetime]::UtcNow
    )
    $cutoff = $Now.AddMinutes(-$script:LockoutMinutes)
    [void]$script:Failures.RemoveAll([Predicate[hashtable]] { param($f) $f.At -le $cutoff })
    $ip = $null
    if ([System.Net.IPAddress]::TryParse($RemoteAddress, [ref]$ip) -and $ip.AddressFamily -eq 'InterNetworkV6') {
        $RemoteAddress = if ($ip.IsIPv4MappedToIPv6) { $ip.MapToIPv4().ToString() } else { [BitConverter]::ToString($ip.GetAddressBytes(), 0, 8) }
    }
    $key = "$($Name.ToLowerInvariant())|$RemoteAddress"
    $mine = @($script:Failures | Where-Object { $_.Key -eq $key }).Count
    $here = @($script:Failures | Where-Object { $_.Address -eq $RemoteAddress }).Count
    if ($mine -ge $script:LockoutThreshold -or $here -ge $script:AddressThreshold) {
        return [pscustomobject]@{ Status = 'locked'; Name = $null }
    }

    $account = Get-aDBAApprover -Path $Path | Where-Object { $_.name -eq $Name } | Select-Object -First 1
    # An unknown name is checked against a dummy hash, so both answers take the same time.
    $salt = if ($account) { [Convert]::FromBase64String($account.salt) } else { [byte[]]::new(16) }
    $want = if ($account) { [Convert]::FromBase64String($account.hash) } else { [byte[]]::new(32) }
    $iterations = if ($account) { [int]$account.iterations } else { $script:Pbkdf2Iterations }
    $got = Get-PasswordHashByte -Secret $Password -Salt $salt -Iterations $iterations
    if ((Test-BytesEqual -Left $got -Right $want) -and $account) {
        [void]$script:Failures.RemoveAll([Predicate[hashtable]] { param($f) $f.Key -eq $key })
        return [pscustomobject]@{ Status = 'ok'; Name = [string]$account.name }
    }
    $script:Failures.Add(@{ Key = $key; Address = $RemoteAddress; At = $Now })
    return [pscustomobject]@{ Status = 'denied'; Name = $null }
}

function New-aDBAApproverSession {
    <#
    .SYNOPSIS
        Starts a session for a signed-in approver and returns the id to put in the cookie.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Name,
        [datetime]$Now = [datetime]::UtcNow
    )
    foreach ($k in @($script:Sessions.Keys)) {
        $s = $script:Sessions[$k]
        if ($Now -ge $s.Ends -or $Now -ge $s.IdleEnds) { [void]$script:Sessions.Remove($k) }
    }
    $account = Get-aDBAApprover -Path $Path | Where-Object { $_.name -eq $Name } | Select-Object -First 1
    if (-not $account) { throw "There is no approver named '$Name'." }
    $id = Get-RandomBase64Url -ByteCount 32
    $script:Sessions[(Get-TextHash -Text $id)] = @{
        Name     = [string]$account.name
        Stamp    = [string]$account.hash      # changes with the password
        Ends     = $Now.AddHours($script:SessionMaxHours)
        IdleEnds = $Now.AddMinutes($script:SessionIdleMinutes)
    }
    return $id
}

function Get-aDBAApproverSession {
    <#
    .SYNOPSIS
        Returns the approver's name for a live session id, else $null. Extends the idle limit.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [AllowEmptyString()][AllowNull()][string]$SessionId,
        [datetime]$Now = [datetime]::UtcNow
    )
    if ([string]::IsNullOrWhiteSpace($SessionId)) { return $null }
    $key = Get-TextHash -Text $SessionId
    if (-not $script:Sessions.ContainsKey($key)) { return $null }
    $session = $script:Sessions[$key]
    $account = Get-aDBAApprover -Path $Path | Where-Object { $_.name -eq $session.Name } | Select-Object -First 1
    if ($Now -ge $session.Ends -or $Now -ge $session.IdleEnds -or -not $account -or $account.hash -ne $session.Stamp) {
        [void]$script:Sessions.Remove($key)
        return $null
    }
    $session.IdleEnds = $Now.AddMinutes($script:SessionIdleMinutes)
    return $session.Name
}

function Remove-aDBAApproverSession {
    <#
    .SYNOPSIS
        Ends a session (sign-out).
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][AllowNull()][string]$SessionId)
    if (-not [string]::IsNullOrWhiteSpace($SessionId)) {
        [void]$script:Sessions.Remove((Get-TextHash -Text $SessionId))
    }
}

Export-ModuleMember -Function Get-aDBAApproverPath, Get-aDBAApprover, Set-aDBAApproverPassword, Remove-aDBAApprover,
    Get-aDBAApproverRole, Set-aDBAApproverRole,
    Get-aDBAClientAddress, Test-aDBAApproverSignIn, New-aDBAApproverSession, Get-aDBAApproverSession, Remove-aDBAApproverSession
