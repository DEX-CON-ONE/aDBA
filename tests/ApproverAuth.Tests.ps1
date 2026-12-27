<#
ApproverAuth.Tests.ps1

Pester tests for scripts/aDBAApproverAuth.psm1 (approvals page sign-in) and the certificate rule
in scripts/aDBASql.psm1. No database and no listener. Same Pester 3 syntax as the other tests here.

  Invoke-Pester -Path tests/ApproverAuth.Tests.ps1
#>

#Requires -Version 5.1

$repoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repoRoot 'scripts/aDBAApproverAuth.psm1') -Force
Import-Module (Join-Path $repoRoot 'scripts/aDBASql.psm1') -Force

$file = Join-Path ([IO.Path]::GetTempPath()) "adba-approvers-$([guid]::NewGuid().ToString('N')).json"
$good = 'correct horse ' + [guid]::NewGuid().ToString('N')
$now = [datetime]'2026-01-01T00:00:00'

function ConvertTo-TestSecret { param([string]$Text) [System.Net.NetworkCredential]::new('', $Text).SecurePassword }
function Get-SignInStatus {
    param([string]$Name, [string]$Secret, [string]$From = '10.0.0.1', [datetime]$At = $now)
    (Test-aDBAApproverSignIn -Path $file -Name $Name -Password $Secret -RemoteAddress $From -Now $At).Status
}

try {
    Set-aDBAApproverPassword -Path $file -Name 'asmith' -Password (ConvertTo-TestSecret $good)

    Describe 'Approver accounts' {
        It 'stores no password' {
            (Get-Content -LiteralPath $file -Raw).Contains($good) | Should Be $false
        }
        It 'refuses a short password' {
            { Set-aDBAApproverPassword -Path $file -Name 'bjones' -Password (ConvertTo-TestSecret 'too-short') } | Should Throw
        }
        It 'refuses a name that could be mistaken for markup' {
            { Set-aDBAApproverPassword -Path $file -Name '<b>' -Password (ConvertTo-TestSecret $good) } | Should Throw
        }
        It 'gives nobody the admin role unless asked, and changes it without a new password' {
            Get-aDBAApproverRole -Path $file -Name 'asmith' | Should Be 'approver'
            Set-aDBAApproverRole -Path $file -Name 'asmith' -Role 'admin'
            Get-aDBAApproverRole -Path $file -Name 'asmith' | Should Be 'admin'
            Get-SignInStatus -Name 'asmith' -Secret $good | Should Be 'ok'
            Set-aDBAApproverRole -Path $file -Name 'asmith' -Role 'approver'
        }
        It 'treats an unknown person, or a role it does not know, as an approver at most' {
            [string](Get-aDBAApproverRole -Path $file -Name 'nobody') | Should Not Be 'admin'
            $odd = "$file.odd"
            (Get-Content -LiteralPath $file -Raw) -replace '"role":\s*"approver"', '"role": "ADMINISTRATOR"' | Set-Content -LiteralPath $odd
            try { Get-aDBAApproverRole -Path $odd -Name 'asmith' | Should Not Be 'admin' } finally { Remove-Item -LiteralPath $odd }
        }
        It 'treats a damaged file as an error, not as no accounts' {
            $broken = "$file.broken"
            Set-Content -LiteralPath $broken -Value '{'
            try { { Get-aDBAApprover -Path $broken } | Should Throw } finally { Remove-Item -LiteralPath $broken }
        }
    }

    Describe 'Sign-in' {
        It 'accepts the right password only' {
            Get-SignInStatus -Name 'asmith' -Secret $good | Should Be 'ok'
            Get-SignInStatus -Name 'asmith' -Secret 'wrong' | Should Be 'denied'
            Get-SignInStatus -Name 'nobody' -Secret $good | Should Be 'denied'
            Get-SignInStatus -Name '' -Secret '' | Should Be 'denied'
        }
        It 'locks the name and address after five failures, then lets them in after 15 minutes' {
            1..5 | ForEach-Object { [void](Get-SignInStatus -Name 'asmith' -Secret 'wrong' -From '10.0.0.9') }
            Get-SignInStatus -Name 'asmith' -Secret $good -From '10.0.0.9' | Should Be 'locked'
            Get-SignInStatus -Name 'asmith' -Secret $good -From '10.0.0.1' | Should Be 'ok'
            Get-SignInStatus -Name 'asmith' -Secret $good -From '10.0.0.9' -At $now.AddMinutes(16) | Should Be 'ok'
        }
        It 'stops an address that tries many names, and nobody else' {
            1..20 | ForEach-Object { [void](Get-SignInStatus -Name "guess$_" -Secret 'wrong' -From '10.0.0.66') }
            Get-SignInStatus -Name 'asmith' -Secret $good -From '10.0.0.66' | Should Be 'locked'
            Get-SignInStatus -Name 'asmith' -Secret $good -From '10.0.0.1' | Should Be 'ok'
        }
        It 'counts one IPv6 network as one address' {
            1..5 | ForEach-Object { [void](Get-SignInStatus -Name 'asmith' -Secret 'wrong' -From "2001:db8:0:1::$_") }
            Get-SignInStatus -Name 'asmith' -Secret $good -From '2001:db8:0:1::99' | Should Be 'locked'
            Get-SignInStatus -Name 'asmith' -Secret $good -From '2001:db8:0:2::1' | Should Be 'ok'
        }
        It 'believes only the address that the proxy itself added' {
            Get-aDBAClientAddress -RemoteAddress '127.0.0.1' -HeaderValue '1.2.3.4, 10.0.0.7' | Should Be '10.0.0.7'
            Get-aDBAClientAddress -RemoteAddress '127.0.0.1' -HeaderValue 'not-an-address' | Should Be '127.0.0.1'
            Get-aDBAClientAddress -RemoteAddress '127.0.0.1' -HeaderValue $null | Should Be '127.0.0.1'
        }
    }

    Describe 'Sessions' {
        It 'end after 30 idle minutes' {
            $id = New-aDBAApproverSession -Path $file -Name 'asmith' -Now $now
            Get-aDBAApproverSession -Path $file -SessionId $id -Now $now.AddMinutes(29) | Should Be 'asmith'
            Get-aDBAApproverSession -Path $file -SessionId $id -Now $now.AddMinutes(58) | Should Be 'asmith'
            [string](Get-aDBAApproverSession -Path $file -SessionId $id -Now $now.AddMinutes(89)) | Should Be ''
        }
        It 'end after 8 hours however busy' {
            $id = New-aDBAApproverSession -Path $file -Name 'asmith' -Now $now
            1..23 | ForEach-Object { [void](Get-aDBAApproverSession -Path $file -SessionId $id -Now $now.AddMinutes(20 * $_)) }
            Get-aDBAApproverSession -Path $file -SessionId $id -Now $now.AddMinutes(479) | Should Be 'asmith'
            [string](Get-aDBAApproverSession -Path $file -SessionId $id -Now $now.AddMinutes(480)) | Should Be ''
        }
        It 'end when the password changes or the account is removed' {
            $id = New-aDBAApproverSession -Path $file -Name 'asmith' -Now $now
            Set-aDBAApproverPassword -Path $file -Name 'asmith' -Password (ConvertTo-TestSecret ($good + '2'))
            [string](Get-aDBAApproverSession -Path $file -SessionId $id -Now $now) | Should Be ''
            $id = New-aDBAApproverSession -Path $file -Name 'asmith' -Now $now
            Remove-aDBAApprover -Path $file -Name 'asmith'
            [string](Get-aDBAApproverSession -Path $file -SessionId $id -Now $now) | Should Be ''
        }
    }

    Describe 'Server certificate rule' {
        It 'checks the certificate of any other machine' {
            Set-aDBACertificateTrust -TrustServerCertificate $false
            Get-aDBAConnectionSecurity -SqlInstance 'db01' | Should Be 'Encrypt=True;TrustServerCertificate=False'
            Get-aDBAConnectionSecurity -SqlInstance 'localhost.evil.example' | Should Be 'Encrypt=True;TrustServerCertificate=False'
        }
        It 'does not for this machine, or when told to trust' {
            Get-aDBAConnectionSecurity -SqlInstance 'tcp:localhost,1433' | Should Be 'Encrypt=True;TrustServerCertificate=True'
            Get-aDBAConnectionSecurity -SqlInstance '.\SQL2022' | Should Be 'Encrypt=True;TrustServerCertificate=True'
            Set-aDBACertificateTrust -TrustServerCertificate $true
            Get-aDBAConnectionSecurity -SqlInstance 'db01' | Should Be 'Encrypt=True;TrustServerCertificate=True'
            Set-aDBACertificateTrust -TrustServerCertificate $false
        }
    }
}
finally { if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file } }
