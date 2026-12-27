<#
AppListener.Tests.ps1

Starts scripts/Start-aDBAApp.ps1 for real and checks who it answers. No database is needed: only
/healthz is asked for. Pester 3 syntax, like the other suites here. On Windows, run as administrator.

  Invoke-Pester -Path tests/AppListener.Tests.ps1
#>

#Requires -Version 5.1

$repoRoot = Split-Path -Parent $PSScriptRoot

function Get-HealthStatus {
    # The status for /healthz at an address, asked for under a host name of our choice.
    param([string]$Address, [int]$Port, [string]$HostName)
    $request = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create("http://${Address}:$Port/healthz")
    $request.Host = $HostName
    $request.Proxy = $null
    $request.Timeout = 5000
    try { $response = $request.GetResponse() }
    catch {
        $e = $_.Exception
        while ($e -and $e -isnot [System.Net.WebException]) { $e = $e.InnerException }
        if (-not $e -or -not $e.Response) { return 0 }
        $response = $e.Response
    }
    $status = [int]$response.StatusCode
    $response.Close()
    return $status
}

Describe 'The app behind a proxy on the same machine' {
    $free = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $free.Start(); $port = $free.LocalEndpoint.Port; $free.Stop()
    $command = "& '{0}' -Prefix 'http://+:{1}/' -LocalProxyOnly -SqlInstance 'nowhere.invalid' -ApproverPath '{2}'" -f
        (Join-Path $repoRoot 'scripts/Start-aDBAApp.ps1'), $port, (Join-Path ([IO.Path]::GetTempPath()) 'no-such-approvers.json')
    $app = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -ArgumentList '-NoProfile', '-EncodedCommand',
        ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command)))
    try {
        $status = 0
        for ($i = 0; $i -lt 60 -and $status -eq 0; $i++) {
            $status = Get-HealthStatus -Address '127.0.0.1' -Port $port -HostName 'adba.example.test'
            if ($status -eq 0) { Start-Sleep -Milliseconds 500 }
        }
        It 'answers to the name the visitor used' { $status | Should Be 200 }

        $outside = @([System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
            Where-Object { $_.AddressFamily -eq 'InterNetwork' -and -not [System.Net.IPAddress]::IsLoopback($_) })
        It 'refuses a connection that does not come from this machine' -Skip:($outside.Count -eq 0) {
            Get-HealthStatus -Address $outside[0] -Port $port -HostName 'adba.example.test' | Should Be 403
        }
    }
    finally { if (-not $app.HasExited) { $app.Kill() } }
}
