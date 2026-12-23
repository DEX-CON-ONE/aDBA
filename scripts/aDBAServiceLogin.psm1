<#
.SYNOPSIS
    Creates the limited login that owns aDBA's detection jobs (Install-aDBA.ps1 -LeastPrivilege).

.DESCRIPTION
    SQL Server Agent runs a job's T-SQL as the job's owner. This login is that owner. It is
    disabled and its random password is thrown away, so nobody can connect with it.

    It gets what detection has to read, and nothing that changes the server:
      * server:  VIEW SERVER STATE, VIEW ANY DEFINITION, CONNECT ANY DATABASE
      * msdb:    SELECT on the backup, job and corruption history tables aDBA checks
      * aDBA:    membership of the adba_service role

    CONNECT ANY DATABASE lets it enter each database to read its file and index metadata. It
    does not let it read tables there.
#>

Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'aDBASql.psm1')

function Set-aDBAServiceLogin {
    <#
    .SYNOPSIS
        Creates or repairs the login and its permissions. Safe to run again.
    .PARAMETER LoginName
        Default 'aDBA_jobs'. An existing login of that name is used and disabled. One that is a sysadmin
        or holds CONTROL SERVER is refused.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$SqlInstance,
        [Parameter(Mandatory = $true)][string]$Database,
        [System.Management.Automation.PSCredential]$SqlCredential,
        [ValidatePattern('^[A-Za-z0-9_\-]{1,64}$')][string]$LoginName = 'aDBA_jobs'
    )
    if (-not $PSCmdlet.ShouldProcess($SqlInstance, "Create or update the limited login '$LoginName'")) { return }
    $target = @{ SqlInstance = $SqlInstance; SqlCredential = $SqlCredential; SqlParameters = @{ login = $LoginName } }

    Invoke-aDBASqlNonQuery @target -Database 'master' -Query @'
IF IS_SRVROLEMEMBER(N'sysadmin', @login) = 1
    THROW 50040, N'The login chosen for the aDBA jobs is a sysadmin, which defeats its purpose. Remove it from sysadmin or drop it, then try again.', 1;
IF EXISTS (SELECT 1 FROM sys.server_permissions WHERE grantee_principal_id = SUSER_ID(@login) AND type = 'CL' AND state IN ('G', 'W'))
    THROW 50041, N'The login chosen for the aDBA jobs holds CONTROL SERVER, which defeats its purpose. Revoke it, then try again.', 1;
DECLARE @name NVARCHAR(130) = QUOTENAME(@login), @sql NVARCHAR(MAX);
IF SUSER_ID(@login) IS NULL
BEGIN
    SET @sql = N'CREATE LOGIN ' + @name + N' WITH PASSWORD = N''aA1!' + CONVERT(NVARCHAR(100), CRYPT_GEN_RANDOM(48), 2) + N''', CHECK_POLICY = ON;';
    EXEC (@sql);
END;
-- A login that was already there may be enabled, with a password someone knows.
SET @sql = N'ALTER LOGIN ' + @name + N' DISABLE;';
EXEC (@sql);
SET @sql = N'GRANT VIEW SERVER STATE, VIEW ANY DEFINITION, CONNECT ANY DATABASE TO ' + @name + N';';
EXEC (@sql);
'@ | Out-Null

    $ensureUser = @'
DECLARE @name NVARCHAR(130) = QUOTENAME(@login), @sql NVARCHAR(MAX);
IF USER_ID(@login) IS NULL
    SET @sql = N'CREATE USER ' + @name + N' FOR LOGIN ' + @name + N';';
ELSE -- after a restore on another server the user points at a login that is not there
    SET @sql = N'ALTER USER ' + @name + N' WITH LOGIN = ' + @name + N';';
EXEC (@sql);
'@
    Invoke-aDBASqlNonQuery @target -Database 'msdb' -Query ($ensureUser + @'

SELECT @sql = STRING_AGG(CONVERT(NVARCHAR(MAX), N'GRANT SELECT ON dbo.' + t.name + N' TO ' + @name + N';'), N' ')
FROM (VALUES (N'backupset'), (N'backupmediafamily'), (N'log_shipping_primary_databases'), (N'suspect_pages'),
             (N'sysjobs'), (N'sysjobsteps'), (N'sysjobactivity'), (N'sysjobhistory'), (N'syssessions')) t(name)
WHERE OBJECT_ID(N'msdb.dbo.' + t.name) IS NOT NULL;
SET @sql += N' GRANT EXECUTE ON dbo.agent_datetime TO ' + @name + N';';
EXEC (@sql);
'@) | Out-Null

    Invoke-aDBASqlNonQuery @target -Database $Database -Query ($ensureUser + @'

SET @sql = N'ALTER ROLE adba_service ADD MEMBER ' + @name + N';';
EXEC (@sql);
'@) | Out-Null
}

Export-ModuleMember -Function Set-aDBAServiceLogin
