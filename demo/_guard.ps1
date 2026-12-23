<#
.SYNOPSIS
    aDBA demo PowerShell safety guard (mirror of demo/_guard.sql).

.DESCRIPTION
    Dot-sourced by every demo .ps1. Exposes Assert-aDBADemoTarget which THROWS
    (case-insensitive) if the target database is the live 'aDBA', BEFORE any
    connection is opened. The product auto-modifies servers; this guard makes the
    demo tooling incapable of pointing at production.

    Source-only / pure: dot-sourcing this file opens no connection and changes
    nothing. It only defines the assertion function.
#>

Set-StrictMode -Version Latest

function Assert-aDBADemoTarget {
    <#
    .SYNOPSIS
        Refuse to operate against the live 'aDBA' database.
    .PARAMETER Database
        The target database name. Must NOT be 'aDBA' (case-insensitive).
        Defaults to 'aDBA_demo' when blank.
    .OUTPUTS
        The resolved (and asserted-safe) database name.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$Database = 'aDBA_demo'
    )

    if ([string]::IsNullOrWhiteSpace($Database)) {
        $Database = 'aDBA_demo'
    }

    if ($Database.Trim().ToLowerInvariant() -eq 'adba') {
        throw "aDBA demo safety guard tripped: refusing to operate against the live 'aDBA' database (Database='$Database'). The demo only ever targets 'aDBA_demo'."
    }

    Write-Host "[guard] OK - demo target database = '$Database' (live 'aDBA' is forbidden)." -ForegroundColor DarkGray
    return $Database
}
