<#
Notifications.Tests.ps1 -- Pester 4 tests for the mail settings and for the names used in email.
#>
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $repoRoot 'scripts/aDBANotifySecrets.psm1') -Force
Import-Module (Join-Path $repoRoot 'scripts/aDBAReportHtml.psm1') -Force
$setEmail = Join-Path $repoRoot 'scripts/Set-aDBAEmail.ps1'

Describe 'Set-aDBAEmail.ps1' {
    $path = Join-Path $TestDrive 'notify.secrets.json'
    Mock Read-Host { $s = [System.Security.SecureString]::new(); foreach ($c in 'typed-value'.ToCharArray()) { $s.AppendChar($c) }; $s }

    It 'saves Microsoft 365 settings and keeps the rest of the file' {
        '{"hmac":{"signingKey":"keep"},"smtp":{"host":"old","_doc":"note"}}' | Set-Content -LiteralPath $path
        & $setEmail -From 'adba@example.com' -To 'a@example.com, b@example.com' -TenantId 't' -ClientId 'c' -ConfigPath $path
        $s = Get-aDBANotifySecrets -ConfigPath $path
        $s.Graph.TenantId | Should -Be 't'
        $s.Graph.ClientSecret | Should -Be 'typed-value'
        $s.Smtp.From | Should -Be 'adba@example.com'
        $s.HmacSigningKey | Should -Be 'keep'
        Test-aDBAEmailConfigured -Secrets $s | Should -Be $true
    }
    It 'goes back to an SMTP server, encrypted unless told otherwise' {
        & $setEmail -From 'adba@example.com' -To 'a@example.com' -SmtpHost 'smtp.example.com' -User 'u' -ConfigPath $path
        $s = Get-aDBANotifySecrets -ConfigPath $path
        [string]$s.Graph.TenantId | Should -BeNullOrEmpty
        $s.Smtp.UseSsl | Should -Be $true
        $s.Smtp.Port | Should -Be 587
        $s.Smtp.Pass | Should -Be 'typed-value'
    }
    It 'refuses a password without encryption, a bad address and a broken file' {
        { & $setEmail -From 'a@example.com' -To 'b@example.com' -SmtpHost 'h' -User 'u' -NoTls -ConfigPath $path } | Should -Throw 'without encryption'
        { & $setEmail -From 'nobody' -To 'b@example.com' -SmtpHost 'h' -ConfigPath $path } | Should -Throw 'not an email address'
        'not json' | Set-Content -LiteralPath $path
        { & $setEmail -From 'a@example.com' -To 'b@example.com' -SmtpHost 'h' -ConfigPath $path } | Should -Throw 'left alone'
        (Get-Content -LiteralPath $path -Raw).Trim() | Should -Be 'not json'
    }
    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) {
        It 'lets only the owner read the file' {
            $new = Join-Path $TestDrive 'new.json'
            & $setEmail -From 'a@example.com' -To 'b@example.com' -SmtpHost 'h' -ConfigPath $new
            (Get-Item -LiteralPath $new).UnixMode | Should -Be '-rw-------'
        }
    }
}

Describe 'Names in email' {
    It 'are the ones the app uses' {
        $sql = Get-Content -LiteralPath (Join-Path $repoRoot 'sql/Programmability/adba.ufn_action_title.sql') -Raw
        $pairs = [regex]::Matches($sql, "WHEN N'(\w+)' THEN N'([^']+)'")
        $pairs.Count | Should -BeGreaterThan 10
        foreach ($m in $pairs) { Get-ReportActionTitle -ActionCode $m.Groups[1].Value | Should -Be $m.Groups[2].Value }
    }
}
