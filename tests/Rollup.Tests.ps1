# Pester 3.4+ tests for scripts/aDBARollup.psm1: what may be posted, and what the receiver believes.
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'scripts/aDBARollup.psm1') -Force

Describe 'Test-aDBARollupSignature' {
    $now = [datetime]::UtcNow
    $at = [DateTimeOffset]::new($now).ToUnixTimeSeconds()
    $keys = @{ 'srv-1' = 'secret-one'; 'srv-2' = 'secret-two' }
    $sign = { param($time = $at, $key = 'secret-one', $id = 'srv-1', $body = '{"a":1}') Get-aDBARollupSignature -KeyId $id -Timestamp $time -Body $body -Key $key }

    It 'matches a value worked out independently' {
        # printf 'v1\nsrv-1\n1700000000\n{"a":1}' | openssl dgst -sha256 -hmac secret-one
        Get-aDBARollupSignature -KeyId 'srv-1' -Timestamp 1700000000 -Body '{"a":1}' -Key 'secret-one' | Should Be 'sha256=1ad14946d5e0dc7bd83297affd78c22f960233c5686f9bd502d2ba04e20fa243'
    }
    It 'accepts the right key and refuses everything else' {
        Test-aDBARollupSignature -KeyId 'srv-1' -Timestamp $at -Signature (& $sign) -Body '{"a":1}' -Keys $keys -UtcNow $now | Should Be 'ok'
        Test-aDBARollupSignature -KeyId 'srv-1' -Timestamp $at -Signature (& $sign) -Body '{"a":2}' -Keys $keys -UtcNow $now | Should Be 'invalid'
        Test-aDBARollupSignature -KeyId 'srv-2' -Timestamp $at -Signature (& $sign) -Body '{"a":1}' -Keys $keys -UtcNow $now | Should Be 'invalid'
        Test-aDBARollupSignature -KeyId 'srv-1' -Timestamp ($at + 1) -Signature (& $sign) -Body '{"a":1}' -Keys $keys -UtcNow $now | Should Be 'invalid'
        Test-aDBARollupSignature -KeyId 'ghost' -Timestamp $at -Signature (& $sign $at 'unknown' 'ghost') -Body '{"a":1}' -Keys $keys -UtcNow $now | Should Be 'invalid'
        Test-aDBARollupSignature -KeyId '' -Timestamp '' -Signature '' -Body '' -Keys $keys | Should Be 'invalid'
        Test-aDBARollupSignature -KeyId 'srv-1' -Timestamp 'soon' -Signature (& $sign) -Body '{"a":1}' -Keys $keys | Should Be 'invalid'
    }
    It 'refuses a request more than five minutes old or early' {
        foreach ($shift in -301, 301) {
            Test-aDBARollupSignature -KeyId 'srv-1' -Timestamp ($at + $shift) -Signature (& $sign ($at + $shift)) -Body '{"a":1}' -Keys $keys -UtcNow $now | Should Be 'clock'
        }
        Test-aDBARollupSignature -KeyId 'srv-1' -Timestamp ($at - 290) -Signature (& $sign ($at - 290)) -Body '{"a":1}' -Keys $keys -UtcNow $now | Should Be 'ok'
    }
}

Describe 'Test-aDBARollupUrl' {
    It 'wants HTTPS unless the address is this machine or the operator allows HTTP' {
        Test-aDBARollupUrl -Url 'https://central.example.com/rollup' | Should Be $true
        Test-aDBARollupUrl -Url 'http://localhost:8620/rollup' | Should Be $true
        Test-aDBARollupUrl -Url 'http://central.example.com/rollup' | Should Be $false
        Test-aDBARollupUrl -Url 'http://central.example.com/rollup' -AllowHttp $true | Should Be $true
        Test-aDBARollupUrl -Url 'ftp://central.example.com/rollup' -AllowHttp $true | Should Be $false
        Test-aDBARollupUrl -Url 'central' | Should Be $false
    }
}

Describe 'Key file' {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) "rollup-$PID.keys.json"
    It 'keeps keys, and never hands out the reserved name' {
        $key = New-aDBARollupKey
        [Convert]::FromBase64String($key).Length | Should Be 32
        Write-aDBARollupKeyFile -Path $path -Keys @{ 'srv-1' = $key; 'local' = 'planted' }
        $read = Read-aDBARollupKeyFile -Path $path
        $read['srv-1'] | Should Be $key
        $read.ContainsKey('local') | Should Be $false
        $read.ContainsKey('SRV-1') | Should Be $true
        Remove-Item -LiteralPath $path
        (Read-aDBARollupKeyFile -Path $path).Count | Should Be 0
    }
    It 'survives a key that is called Keys' {
        Write-aDBARollupKeyFile -Path $path -Keys @{ 'Keys' = 'k1'; 'srv-1' = 'k2' }
        $read = Read-aDBARollupKeyFile -Path $path
        $read['srv-1'] | Should Be 'k2'
        $read['Keys'] | Should Be 'k1'
        Remove-Item -LiteralPath $path
    }
    It 'says so when the file could not be written' {
        { Write-aDBARollupKeyFile -Path (Join-Path $path 'no/such/folder.json') -Keys @{ 'srv-1' = 'k' } } | Should Throw 'was not changed'
    }
    if ($env:OS -ne 'Windows_NT') {
        It 'keeps the permissions the operator set' {
            Write-aDBARollupKeyFile -Path $path -Keys @{ 'srv-1' = 'k' }
            & stat -c '%a' $path | Should Be '600'
            & chmod 640 $path
            Write-aDBARollupKeyFile -Path $path -Keys @{ 'srv-1' = 'k'; 'srv-2' = 'k' }
            & stat -c '%a' $path | Should Be '640'
            Remove-Item -LiteralPath $path
        }
    }
}
