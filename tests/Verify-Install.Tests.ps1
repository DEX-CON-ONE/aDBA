Import-Module Pester -ErrorAction Stop

# Determine whether the environment supports running the verification tests.
$pw = Join-Path $Env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$skipReason = $null
if (-not (Test-Path $pw)) {
    $skipReason = "Windows PowerShell not found at $pw"
} else {
    try {
        # Set ADBA_VERIFY_INSTANCE to the test instance to check; the tests are skipped without it.
        if (-not $env:ADBA_VERIFY_INSTANCE) { throw 'ADBA_VERIFY_INSTANCE is not set.' }
        Import-Module dbatools -ErrorAction Stop
        Test-DbaConnection -SqlInstance $env:ADBA_VERIFY_INSTANCE -ErrorAction Stop | Out-Null
    } catch {
        $skipReason = "Prerequisites not met: $($_.Exception.Message)"
    }
}

Describe 'Verify-Install smoke tests' {
    It 'runs tools\Verify-Install.ps1 and finds aDBA database line' -Skip:([bool]$skipReason) {
        $script = Join-Path $PSScriptRoot '..\tools\Verify-Install.ps1'
        $script = Resolve-Path $script -ErrorAction Stop

        # Run the script as a child PowerShell process and capture all output
        $args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script.Path)
        $process = Start-Process -FilePath $pw -ArgumentList $args -NoNewWindow -RedirectStandardOutput ([System.IO.Path]::GetTempFileName()) -RedirectStandardError ([System.IO.Path]::GetTempFileName()) -Wait -PassThru
        $raw = Get-Content $process.StandardOutputFileName, $process.StandardErrorFileName -Raw

        # Assert the verify script checked the operability objects and the aDBA jobs.
        $raw | Should -Match 'Schema \+ operability objects' -Because 'verify output should list the operability object checks'
        $raw | Should -Match 'aDBA Agent jobs' -Because 'verify output should include the aDBA Agent-job section'
    }
}

