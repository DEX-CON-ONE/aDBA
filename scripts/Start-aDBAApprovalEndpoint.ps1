<#
.SYNOPSIS
    The former name of Start-aDBAApp.ps1, kept so that existing scheduled tasks and services work.
.DESCRIPTION
    Passes every parameter on. The approvals page is now the Changes page of the app, still at
    /approvals, and emailed links work as before.
#>
& (Join-Path $PSScriptRoot 'Start-aDBAApp.ps1') @args
