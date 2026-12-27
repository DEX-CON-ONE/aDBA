<#
.SYNOPSIS
    Adds, updates, lists or removes the people who may sign in to the aDBA app.

.DESCRIPTION
    Run this on the machine that runs Start-aDBAApp.ps1. Accounts are stored in
    approvers.json beside the scripts (or -Path / ADBA_APPROVERS_PATH), readable only by the
    current user and, on Windows, administrators and SYSTEM. If the app runs as another
    account, give that account read access to the file.

    Changes take effect at once; the app does not need a restart. Changing or removing an
    account ends its open sessions.

    Roles: an approver sees everything and decides, requests and cancels changes. An admin can also
    change settings and accept risks. Without -Role a new person is an approver, and an existing one
    keeps their role.

.EXAMPLE
    ./scripts/Set-aDBAApprover.ps1 -Name asmith -Role admin
    # The first person: prompts for a password and adds the account. For someone who already has an
    # account, changes the role and keeps the password.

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

    [Parameter(ParameterSetName = 'Set')]
    [ValidateSet('approver', 'admin')]
    [string]$Role,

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
    Get-aDBAApprover -Path $file | Select-Object name, @{ Name = 'role'; Expression = { Get-aDBAApproverRole -Path $file -Name $_.name } }, changedUtc
    return
}
if ($Remove) {
    Remove-aDBAApprover -Path $file -Name $Name
    Write-Host "Removed approver '$Name' from $file"
    return
}
if ($Role -and -not $Password -and (Get-aDBAApproverRole -Path $file -Name $Name)) {
    Set-aDBAApproverRole -Path $file -Name $Name -Role $Role
    Write-Host "'$Name' now has the role $Role. The password is unchanged."
    return
}
if (-not $Password) {
    $Password = Read-Host -Prompt "Password for $Name" -AsSecureString
    $again = Read-Host -Prompt 'Repeat the password' -AsSecureString
    if ([System.Net.NetworkCredential]::new('', $Password).Password -cne [System.Net.NetworkCredential]::new('', $again).Password) {
        throw 'The two passwords do not match.'
    }
}
$roleArgument = @{}
if ($Role) { $roleArgument['Role'] = $Role }
Set-aDBAApproverPassword -Path $file -Name $Name -Password $Password @roleArgument
Write-Host "'$Name' can now sign in as $(Get-aDBAApproverRole -Path $file -Name $Name). Accounts: $file"
