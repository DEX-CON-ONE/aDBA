<#
.SYNOPSIS
    Adds, updates, lists or removes the people who may sign in to the aDBA approvals page.

.DESCRIPTION
    Run this on the machine that runs Start-aDBAApprovalEndpoint.ps1. Accounts are stored in
    approvers.json beside the scripts (or -Path / ADBA_APPROVERS_PATH), readable only by the
    current user and, on Windows, administrators and SYSTEM. If the endpoint runs as another
    account, give that account read access to the file.

    Changes take effect at once; the endpoint does not need a restart. Changing or removing an
    account ends its open sessions.

.EXAMPLE
    ./scripts/Set-aDBAApprover.ps1 -Name asmith
    # Prompts for a password (12 characters or more) and adds the account.

.EXAMPLE
    ./scripts/Set-aDBAApprover.ps1 -List

.EXAMPLE
    ./scripts/Set-aDBAApprover.ps1 -Name asmith -Remove
#>
[CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = 'Set')]
param(
    [Parameter(Mandatory = $true, Position = 0, ParameterSetName = 'Set')]
    [Parameter(Mandatory = $true, Position = 0, ParameterSetName = 'Remove')]
    [string]$Name,

    # Omit to be prompted. For unattended setup only.
    [Parameter(ParameterSetName = 'Set')]
    [securestring]$Password,

    [Parameter(Mandatory = $true, ParameterSetName = 'Remove')]
    [switch]$Remove,

    [Parameter(Mandatory = $true, ParameterSetName = 'List')]
    [switch]$List,

    [string]$Path
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'aDBAApproverAuth.psm1') -Force
$file = Get-aDBAApproverPath -Path $Path

if ($List) {
    Get-aDBAApprover -Path $file | Select-Object name, changedUtc
    return
}
if ($Remove) {
    Remove-aDBAApprover -Path $file -Name $Name
    Write-Host "Removed approver '$Name' from $file"
    return
}
if (-not $Password) {
    $Password = Read-Host -Prompt "Password for $Name" -AsSecureString
    $again = Read-Host -Prompt 'Repeat the password' -AsSecureString
    if ([System.Net.NetworkCredential]::new('', $Password).Password -cne [System.Net.NetworkCredential]::new('', $again).Password) {
        throw 'The two passwords do not match.'
    }
}
Set-aDBAApproverPassword -Path $file -Name $Name -Password $Password
Write-Host "Approver '$Name' can now sign in to the approvals page. Accounts: $file"
