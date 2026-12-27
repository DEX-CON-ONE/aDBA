<#
.SYNOPSIS
    Sets up the account aDBA sends its email with, on the machine that runs the sender.

.DESCRIPTION
    Writes the mail settings to notify.secrets.json beside the scripts, and leaves everything else
    in that file as it is. The password or client secret is asked for without showing it: it is
    never a parameter, so it does not end up in the command history. Nothing goes to the database.

    Two ways to send:
      Microsoft 365   -TenantId and -ClientId of an app that may send as one mailbox. See
                      'Email through Microsoft 365' in docs/notification-fabric-impl.md.
      SMTP server     -SmtpHost, with -User if it wants a sign-in.

    Then send yourself a test:
      ./scripts/Send-aDBANotifications.ps1 -SqlInstance 'HOST\INSTANCE' -TestMessage

.EXAMPLE
    ./scripts/Set-aDBAEmail.ps1 -From adba@example.com -To dba@example.com -TenantId <directory id> -ClientId <application id>

.EXAMPLE
    ./scripts/Set-aDBAEmail.ps1 -From adba@example.com -To dba@example.com -SmtpHost smtp.example.com -User adba
#>
[CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = 'Smtp')]
param(
    # The address the email comes from. With Microsoft 365, the mailbox the app sends as.
    [Parameter(Mandatory = $true)] [string]$From,
    # One reader, or several separated by commas.
    [Parameter(Mandatory = $true)] [string]$To,

    [Parameter(Mandatory = $true, ParameterSetName = 'Graph')] [string]$TenantId,
    [Parameter(Mandatory = $true, ParameterSetName = 'Graph')] [string]$ClientId,

    [Parameter(Mandatory = $true, ParameterSetName = 'Smtp')] [string]$SmtpHost,
    [Parameter(ParameterSetName = 'Smtp')] [ValidateRange(1, 65535)] [int]$Port = 587,
    [Parameter(ParameterSetName = 'Smtp')] [string]$User,
    # Send without encryption. Only for a mail server on this machine or a trusted network.
    [Parameter(ParameterSetName = 'Smtp')] [switch]$NoTls,

    [string]$ConfigPath = (Join-Path $PSScriptRoot 'notify.secrets.json')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($address in @($From) + @($To -split '[,;]')) {
    try { [void][System.Net.Mail.MailAddress]::new($address.Trim()) }
    catch { throw "'$address' is not an email address." }
}
if ($User -and $NoTls) { throw 'A password must not be sent without encryption. Leave out -NoTls or -User.' }

function Read-HiddenText {
    param([string]$Prompt)
    $secure = Read-Host -Prompt $Prompt -AsSecureString
    $text = [System.Net.NetworkCredential]::new('', $secure).Password
    if ([string]::IsNullOrWhiteSpace($text)) { throw 'Nothing was entered. The settings are unchanged.' }
    return $text
}

function Set-Section {
    param([psobject]$Root, [string]$Name, [hashtable]$Values)
    if (-not $Root.PSObject.Properties[$Name]) { $Root | Add-Member -NotePropertyName $Name -NotePropertyValue ([pscustomobject]@{}) }
    foreach ($key in $Values.Keys) { $Root.$Name | Add-Member -NotePropertyName $key -NotePropertyValue $Values[$key] -Force }
}

$config = [pscustomobject]@{}
if (Test-Path -LiteralPath $ConfigPath) {
    try { $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json }
    catch { throw "'$ConfigPath' is not valid JSON, so it was left alone: $($_.Exception.Message)" }
}

if ($PSCmdlet.ParameterSetName -eq 'Graph') {
    $secret = Read-HiddenText -Prompt 'Client secret (the value, not its id)'
    Set-Section -Root $config -Name 'smtp' -Values @{ from = $From; to = $To }
    Set-Section -Root $config -Name 'graph' -Values @{ tenantId = $TenantId; clientId = $ClientId; clientSecret = $secret }
}
else {
    $pass = if ($User) { Read-HiddenText -Prompt "Password for $User" } else { '' }
    Set-Section -Root $config -Name 'smtp' -Values @{ from = $From; to = $To; host = $SmtpHost; port = $Port; useSsl = (-not $NoTls); user = [string]$User; pass = $pass }
    Set-Section -Root $config -Name 'graph' -Values @{ tenantId = ''; clientId = ''; clientSecret = '' }
}

if ($PSCmdlet.ShouldProcess($ConfigPath, 'Save the mail settings')) {
    $onUnix = $PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows
    # Closed to others before the secret goes in, not after.
    if ($onUnix) {
        if (-not (Test-Path -LiteralPath $ConfigPath)) { [void](New-Item -ItemType File -Path $ConfigPath) }
        & chmod 600 $ConfigPath
        if ($LASTEXITCODE -ne 0) { throw "Could not limit who can read '$ConfigPath'. Nothing was saved." }
    }
    [System.IO.File]::WriteAllText($ConfigPath, ($config | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
    Write-Host "Saved to $ConfigPath."
    if (-not $onUnix) { Write-Host 'The account that runs the sender must be able to read it, and nobody else should.' }
    Write-Host "Now send a test: ./scripts/Send-aDBANotifications.ps1 -SqlInstance '<server>' -TestMessage"
}
