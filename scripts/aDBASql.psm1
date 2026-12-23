<#
.SYNOPSIS
    aDBASql.psm1 — module-free SQL access helpers for the aDBA tooling.

.DESCRIPTION
    Thin wrappers over System.Data.SqlClient (present in both Windows PowerShell 5.1
    and PowerShell 7 out of the box) so the default install/verify/config path needs
    NO PowerShell modules — no dbatools, no SqlServer module, nothing to install.

    Pattern proven in-repo by scripts/Send-aDBANotifications.ps1. Windows auth is the
    default; pass a PSCredential for SQL auth.

    Every connection is encrypted, and the server's certificate is checked unless the server
    is this machine or the calling script was given -TrustServerCertificate. Without that
    check, anyone between the two machines could pose as the server and read the password.

    This is a LIBRARY: no Write-Host, no console UX. Errors throw with the original
    SqlException intact so callers can classify them (see Get-aDBASqlErrorKind).
#>

Set-StrictMode -Version Latest

# Set once per run by the calling script's -TrustServerCertificate switch.
$script:TrustAnyCertificate = $false

function Set-aDBACertificateTrust {
    <#
    .SYNOPSIS
        Applies a script's -TrustServerCertificate switch to every later connection in this run.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][bool]$TrustServerCertificate)
    $script:TrustAnyCertificate = $TrustServerCertificate
}

function Test-aDBALocalInstance {
    <#
    .SYNOPSIS
        True when the instance name can only mean this machine (its traffic never leaves it).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory = $true)][string]$SqlInstance)
    $name = ($SqlInstance.Trim() -replace '^(?i)(tcp|lpc|np|admin):', '')
    if ($name -match '^(?i)\(localdb\)') { return $true }
    $name = ($name -split '[\\,]')[0].Trim()
    # Whole names only: 'thishost.other.example' is not this machine.
    return ($name -in @('.', '(local)', 'localhost', '127.0.0.1', '::1', [Environment]::MachineName, [System.Net.Dns]::GetHostName()))
}

function Get-aDBAConnectionSecurity {
    <#
    .SYNOPSIS
        The encryption part of a connection string for an instance.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][string]$SqlInstance)
    $trust = $script:TrustAnyCertificate -or (Test-aDBALocalInstance -SqlInstance $SqlInstance)
    return "Encrypt=True;TrustServerCertificate=$trust"
}

function Get-aDBAConnectionString {
    <#
    .SYNOPSIS
        Builds a SqlClient connection string for a target instance/database.
    .DESCRIPTION
        Windows auth (Integrated Security) by default; SQL auth when -SqlCredential is
        supplied. The password is extracted only inside this function and the returned
        string is passed straight to SqlConnection — never log or echo it.
    .PARAMETER SqlInstance
        Target instance, e.g. 'HOST\INSTANCE' or 'host,1433'.
    .PARAMETER Database
        Initial catalog. Default 'master'.
    .PARAMETER SqlCredential
        Optional PSCredential for SQL authentication.
    .PARAMETER ApplicationName
        Name the server shows for the session. Default 'aDBA'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$SqlInstance,
        [string]$Database = 'master',
        [System.Management.Automation.PSCredential]$SqlCredential,
        [string]$ApplicationName = 'aDBA'
    )
    $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new((Get-aDBAConnectionSecurity -SqlInstance $SqlInstance))
    $builder['Data Source'] = $SqlInstance
    $builder['Initial Catalog'] = $Database
    $builder['Application Name'] = $ApplicationName
    if ($SqlCredential) {
        $builder['User ID'] = $SqlCredential.UserName
        $builder['Password'] = $SqlCredential.GetNetworkCredential().Password
    } else {
        $builder['Integrated Security'] = $true
    }
    return $builder.ConnectionString
}

function Invoke-aDBASqlQuery {
    <#
    .SYNOPSIS
        Runs a parameterised query and returns rows as [pscustomobject]s.
    .DESCRIPTION
        Values in -SqlParameters are bound as @name parameters (never concatenated into
        the SQL text). $null values are bound as DBNull. DBNull column values come back
        as $null so call sites can test them naturally.
    .PARAMETER SqlInstance
        Target instance.
    .PARAMETER Query
        T-SQL text with @name parameter markers.
    .PARAMETER Database
        Database context. Default 'master'.
    .PARAMETER SqlCredential
        Optional PSCredential for SQL authentication.
    .PARAMETER SqlParameters
        Hashtable of parameter name -> value (names without the leading '@').
    .PARAMETER QueryTimeoutSeconds
        Command timeout. Default 60.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$SqlInstance,
        [Parameter(Mandatory = $true)][string]$Query,
        [string]$Database = 'master',
        [System.Management.Automation.PSCredential]$SqlCredential,
        [hashtable]$SqlParameters,
        [int]$QueryTimeoutSeconds = 60
    )
    $connString = Get-aDBAConnectionString -SqlInstance $SqlInstance -Database $Database -SqlCredential $SqlCredential
    $conn = [System.Data.SqlClient.SqlConnection]::new($connString)
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = $QueryTimeoutSeconds
        if ($SqlParameters) {
            foreach ($k in $SqlParameters.Keys) {
                $val = $SqlParameters[$k]
                if ($null -eq $val) { $val = [System.DBNull]::Value }
                [void]$cmd.Parameters.AddWithValue("@$k", $val)
            }
        }
        $adapter = [System.Data.SqlClient.SqlDataAdapter]::new($cmd)
        $dt = [System.Data.DataTable]::new()
        [void]$adapter.Fill($dt)
        foreach ($row in $dt.Rows) {
            $obj = [ordered]@{}
            foreach ($col in $dt.Columns) {
                $v = $row[$col]
                if ($v -is [System.DBNull]) { $v = $null }
                $obj[$col.ColumnName] = $v
            }
            [pscustomobject]$obj
        }
    }
    finally { $conn.Dispose() }
}

function Invoke-aDBASqlNonQuery {
    <#
    .SYNOPSIS
        Runs a parameterised non-query statement; returns the affected-row count.
    .PARAMETER SqlInstance
        Target instance.
    .PARAMETER Query
        T-SQL text with @name parameter markers.
    .PARAMETER Database
        Database context. Default 'master'.
    .PARAMETER SqlCredential
        Optional PSCredential for SQL authentication.
    .PARAMETER SqlParameters
        Hashtable of parameter name -> value (names without the leading '@').
    .PARAMETER QueryTimeoutSeconds
        Command timeout. Default 60.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $true)][string]$SqlInstance,
        [Parameter(Mandatory = $true)][string]$Query,
        [string]$Database = 'master',
        [System.Management.Automation.PSCredential]$SqlCredential,
        [hashtable]$SqlParameters,
        [int]$QueryTimeoutSeconds = 60
    )
    $connString = Get-aDBAConnectionString -SqlInstance $SqlInstance -Database $Database -SqlCredential $SqlCredential
    $conn = [System.Data.SqlClient.SqlConnection]::new($connString)
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = $QueryTimeoutSeconds
        if ($SqlParameters) {
            foreach ($k in $SqlParameters.Keys) {
                $val = $SqlParameters[$k]
                if ($null -eq $val) { $val = [System.DBNull]::Value }
                [void]$cmd.Parameters.AddWithValue("@$k", $val)
            }
        }
        return $cmd.ExecuteNonQuery()
    }
    finally { $conn.Dispose() }
}

function Get-aDBASqlErrorKind {
    <#
    .SYNOPSIS
        Classifies a SQL connection/query exception: auth | database | certificate | network | other.
    .DESCRIPTION
        Used by callers (e.g. Install-aDBA.ps1 preflight) to pick an actionable message
        and exit code. Walks inner exceptions to find the SqlException.
    .PARAMETER Exception
        The caught exception ($_.Exception).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][System.Exception]$Exception
    )
    if ($Exception.ToString() -match '(?i)certificate') { return 'certificate' }
    $ex = $Exception
    while ($ex -and -not ($ex -is [System.Data.SqlClient.SqlException])) {
        $ex = $ex.InnerException
    }
    if ($ex -is [System.Data.SqlClient.SqlException]) {
        switch ($ex.Number) {
            18456 { return 'auth' }       # Login failed for user
            18452 { return 'auth' }       # Not associated with a trusted connection
            4060  { return 'database' }   # Cannot open database
            916   { return 'database' }   # Cannot access database under current context
            -2    { return 'network' }    # Timeout
            53    { return 'network' }    # Network path not found
            2     { return 'network' }    # Instance not found / not listening
            10060 { return 'network' }
            10061 { return 'network' }
            11001 { return 'network' }
            default {
                if ($ex.Class -ge 20) { return 'network' }
                return 'other'
            }
        }
    }
    if ($Exception -is [System.ComponentModel.Win32Exception] -or
        $Exception.Message -match '(?i)timeout|network|provider: ') { return 'network' }
    return 'other'
}

function Test-aDBAConnection {
    <#
    .SYNOPSIS
        Tests connectivity (SELECT 1 against master, 15s timeout). Never throws.
    .DESCRIPTION
        Returns [pscustomobject] @{ Ok = [bool]; Error = [string]; ErrorKind = [string] }.
        ErrorKind is one of auth | database | certificate | network | other ('' when Ok).
    .PARAMETER SqlInstance
        Target instance.
    .PARAMETER SqlCredential
        Optional PSCredential for SQL authentication.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$SqlInstance,
        [System.Management.Automation.PSCredential]$SqlCredential
    )
    try {
        $connString = Get-aDBAConnectionString -SqlInstance $SqlInstance -Database 'master' -SqlCredential $SqlCredential
        $connString = "$connString;Connect Timeout=15"
        $conn = [System.Data.SqlClient.SqlConnection]::new($connString)
        try {
            $conn.Open()
            $cmd = $conn.CreateCommand()
            $cmd.CommandText = 'SELECT 1'
            $cmd.CommandTimeout = 15
            [void]$cmd.ExecuteScalar()
        }
        finally { $conn.Dispose() }
        return [pscustomobject]@{ Ok = $true; Error = ''; ErrorKind = '' }
    }
    catch {
        return [pscustomobject]@{
            Ok        = $false
            Error     = $_.Exception.Message
            ErrorKind = (Get-aDBASqlErrorKind -Exception $_.Exception)
        }
    }
}

Export-ModuleMember -Function Set-aDBACertificateTrust, Test-aDBALocalInstance, Get-aDBAConnectionSecurity, Get-aDBAConnectionString, Invoke-aDBASqlQuery, Invoke-aDBASqlNonQuery, Test-aDBAConnection, Get-aDBASqlErrorKind
