<#
FakeNotifyServer.psm1 -- a mail server and a webhook on this machine, for tests.

One listener thread accepts mail on one port and HTTP posts on another, both on the loopback
address. Everything received is added to .Received as { Kind; Body }: Kind is 'mail', or the
path that was posted to; a post also has its Auth header. A post to /down gets a 500, like a broken webhook.
#>
Set-StrictMode -Version Latest

function Start-FakeNotifyServer {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test helper: opens two loopback ports in this process.')]
    param()
    $received = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $state = [hashtable]::Synchronized(@{ Stop = $false; SmtpPort = 0; HttpPort = 0 })
    $listener = Start-ThreadJob -ScriptBlock {
        $received = $using:received
        $state = $using:state
        $smtp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $smtp.Start()
        $http = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $http.Start()
        $state.SmtpPort = $smtp.LocalEndpoint.Port
        $state.HttpPort = $http.LocalEndpoint.Port
        while (-not $state.Stop) {
            # A client that connects and then says nothing, or hangs up, must not end this thread.
            try {
                if ($smtp.Pending()) {
                    $client = $smtp.AcceptTcpClient(); $client.ReceiveTimeout = 3000
                    $reader = [System.IO.StreamReader]::new($client.GetStream())
                    $writer = [System.IO.StreamWriter]::new($client.GetStream()); $writer.NewLine = "`r`n"; $writer.AutoFlush = $true
                    $writer.WriteLine('220 test')
                    while ($null -ne ($line = $reader.ReadLine())) {
                        if ($line -like 'DATA*') {
                            $writer.WriteLine('354 go'); $lines = [System.Collections.Generic.List[string]]::new()
                            while (($line = $reader.ReadLine()) -ne '.') { $lines.Add($line) }
                            $blank = $lines.IndexOf('')
                            $body = ($lines.GetRange($blank + 1, $lines.Count - $blank - 1)) -join "`n"
                            # Undo the two encodings .NET uses for a mail body.
                            if ($lines -match '^Content-Transfer-Encoding: base64') { $body = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($body)) }
                            else { $body = $body -replace "=`n", '' -replace '=3D', '=' }
                            $received.Enqueue([pscustomobject]@{ Kind = 'mail'; Body = $body }); $writer.WriteLine('250 ok')
                        }
                        elseif ($line -like 'QUIT*') { $writer.WriteLine('221 bye'); break }
                        else { $writer.WriteLine('250 ok') }
                    }
                    $client.Dispose()
                }
                elseif ($http.Pending()) {
                    $client = $http.AcceptTcpClient(); $client.ReceiveTimeout = 3000
                    $reader = [System.IO.StreamReader]::new($client.GetStream(), [System.Text.Encoding]::Latin1)
                    $path = ($reader.ReadLine() -split ' ')[1]; $length = 0
                    $auth = ''
                    while ($line = $reader.ReadLine()) {
                        if ($line -match '^Content-Length:\s*(\d+)') { $length = [int]$Matches[1] }
                        elseif ($line -match '^Authorization:\s*(.+)$') { $auth = $Matches[1] }
                    }
                    $buffer = [char[]]::new($length); [void]$reader.ReadBlock($buffer, 0, $length)
                    $status = if ($path -eq '/down') { '500 Internal Server Error' } else { '200 OK' }
                    $received.Enqueue([pscustomobject]@{ Kind = $path; Body = [string]::new($buffer); Auth = $auth })
                    # Enough of Microsoft's sign-in for the sender to get a token.
                    $answer = if ($path -like '*/oauth2/v2.0/token') { '{"token_type":"Bearer","expires_in":3599,"access_token":"fake-token"}' } else { '' }
                    $reply = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $status`r`nContent-Type: application/json`r`nContent-Length: $($answer.Length)`r`nConnection: close`r`n`r`n$answer")
                    $client.GetStream().Write($reply, 0, $reply.Length)
                    $client.Dispose()
                }
                else { Start-Sleep -Milliseconds 20 }
            }
            catch { Write-Output "Connection dropped: $($_.Exception.Message)"; if ($client) { $client.Dispose() } }
        }
        $smtp.Stop(); $http.Stop()
    }
    for ($i = 0; $i -lt 250 -and $state.HttpPort -eq 0; $i++) { Start-Sleep -Milliseconds 20 }
    if ($state.HttpPort -eq 0) { throw "The fake server did not start: $(Receive-Job $listener 2>&1)" }
    return [pscustomobject]@{ Received = $received; SmtpPort = $state.SmtpPort; HttpPort = $state.HttpPort; State = $state; Job = $listener }
}

function Stop-FakeNotifyServer {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test helper: closes the ports Start-FakeNotifyServer opened.')]
    param([Parameter(Mandatory)] [psobject]$Server)
    $Server.State.Stop = $true
    Wait-Job $Server.Job -Timeout 15 | Out-Null
    Remove-Job $Server.Job -Force
}

Export-ModuleMember -Function Start-FakeNotifyServer, Stop-FakeNotifyServer
