<#
.SYNOPSIS
    Instant, strictly read-only SQL Server health audit. No install, no writes, no modules.

.DESCRIPTION
    Runs a zero-configuration health audit against one SQL Server instance and produces:
      * a coloured console summary with a 0-100 health score and a top-5 "fix first" list,
      * a self-contained HTML report (inline CSS, zero JavaScript, zero external assets),
      * a result object on the pipeline for scripting.

    Requirements: Windows PowerShell 5.1 or PowerShell 7+. Nothing else - no dbatools,
    no sqlpackage, no .NET SDK, no aDBA install. The only network connection this script
    ever opens is the SQL connection to -SqlInstance. No telemetry, no phone-home.

    When this script sits next to scripts/aDBASql.psm1 (a repo checkout) it reuses the
    shared aDBA connection helpers from that module. Downloaded on its own it is fully
    self-contained and falls back to equivalent built-in connection code.

    STRICTLY READ-ONLY: every embedded T-SQL batch is a pure SELECT over catalog views,
    DMVs and DATABASEPROPERTYEX. The script never writes to the server. It sets
    LOCK_TIMEOUT 5000 and READ UNCOMMITTED on its session so it can never block (or be
    blocked by) your workload for more than 5 seconds.

    The check catalog derives from aDBA's own operational canon
    (docs/OPERATIONAL_CANON_v1.md, sql/Scripts/PostDeploy/Seed.CheckCatalog.sql).
    No third-party tool code is used. Already running Ola Hallengren or the First
    Responder Kit? Keep them - aDBA complements both.

    HEALTH SCORE (deterministic v1 heuristic): start at 100, deduct
    30 per Emergency finding (capped at 30), 12 per Critical (capped at 40),
    4 per Warning (capped at 25) and 1 per Info (capped at 5); floor 0.
    Grade bands: A >= 90, B >= 75, C >= 60, D >= 40, F < 40.
    A finding is NOT a failure of the audit - exit code 0 means the audit ran.

.PARAMETER SqlInstance
    The instance to audit. Formats: 'localhost', 'SQL01\PROD', 'host,1433'.

.PARAMETER SqlCredential
    Optional PSCredential for SQL authentication (for example from Get-Credential).
    When omitted, Windows integrated authentication is used. The password is passed
    to the driver as a SqlCredential object - it never appears in the connection
    string or on a process command line.

.PARAMETER TrustServerCertificate
    Connect even when the server's certificate cannot be verified, for example a self-signed
    one. Connections are always encrypted, and the certificate is checked unless this is given
    or the server is this machine. Prefer installing a trusted certificate on the server.

.PARAMETER Database
    Optional: scope the per-database checks to one database. Server-level checks
    still run. On Azure SQL Database, pass the database you want audited.

.PARAMETER OutputPath
    Path for the HTML report. Default: .\aDBA-Audit-<instance>-<yyyyMMdd-HHmm>.html
    in the current directory.

.PARAMETER NoHtml
    Console output only - do not write the HTML report.

.PARAMETER ListChecks
    Print the check catalog (id, name, severity, platform support, aDBA mapping) and
    exit without opening any connection. -WhatIf does the same. Useful as an offline
    self-test that the script is intact.

.EXAMPLE
    .\Invoke-aDBAAudit.ps1 -SqlInstance localhost

    Audit the local default instance using Windows integrated authentication.

.EXAMPLE
    .\Invoke-aDBAAudit.ps1 -SqlInstance 'SQL01\PROD' -SqlCredential (Get-Credential)

    Audit a named instance using SQL authentication. Works against instances with
    a self-signed certificate, which this machine cannot verify.

.EXAMPLE
    .\Invoke-aDBAAudit.ps1 -SqlInstance 'host,1433' -Database SalesDb

    Audit one database only (plus the server-level checks), connecting on a fixed port.

.EXAMPLE
    .\Invoke-aDBAAudit.ps1 -SqlInstance localhost -ListChecks

    Show every check this script would run, without connecting to anything.

.NOTES
    Exit codes:
      0 - audit completed (findings, if any, are in the report - they are not errors)
      2 - could not connect / log in / find the requested database (message says what to fix)
      3 - unexpected fatal error (please report it)

    Detection-only by default: this audit only ever reads. aDBA (the installed product)
    also detects continuously. Install it with -DetectionOnly to keep it from changing
    anything; without that switch its safe fixes start switched on.
#>

#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$SqlInstance,

    [Parameter()]
    [System.Management.Automation.Credential()]
    [System.Management.Automation.PSCredential]
    $SqlCredential = [System.Management.Automation.PSCredential]::Empty,

    [Parameter()][string]$Database,
    [Parameter()][string]$OutputPath,
    [Parameter()][switch]$NoHtml,
    [Parameter()][switch]$ListChecks,
    # Accept a certificate this machine cannot verify (self-signed test servers).
    [Parameter()][switch]$TrustServerCertificate
)

# ---------------------------------------------------------------------------
# -- Owner-editable branding/links ------------------------------------------
# Edit these to rebrand the report CTAs. Nothing else in the script needs to
# change. ConsultUrl blank = the consult CTA uses a mailto: link.
# ---------------------------------------------------------------------------
$BrandLinks = @{
    ProductName   = 'aDBA by SQLOPTIMISE'
    QuickStartUrl = 'https://github.com/DEX-CON-ONE/aDBA/blob/main/QUICKSTART.md'
    CanonBaseUrl  = 'https://sqloptimise.com/adba/checks'    # per-finding: <base>/<check-id>
    ConsultEmail  = 'info@sqloptimise.com'
    ConsultUrl    = ''                                       # optional web link; blank = mailto only
}

$ErrorActionPreference = 'Stop'
$script:AuditVersion = '1.0.0'

# ===========================================================================
# Embedded T-SQL. STRICTLY READ-ONLY: pure SELECT over catalog views, DMVs and
# DATABASEPROPERTYEX. Keep it that way - the read-only guarantee of this whole
# script is assertable by inspecting this one function.
# ===========================================================================
function Get-AuditSql {
    [CmdletBinding()]
    param()

    $m = @{}

    $m['Prelude'] = @'
SET LOCK_TIMEOUT 5000; SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED; SET NOCOUNT ON;
'@

    $m['Platform'] = @'
SELECT
    engine_edition  = CONVERT(int, SERVERPROPERTY('EngineEdition')),
    edition         = CONVERT(nvarchar(128), SERVERPROPERTY('Edition')),
    product_version = CONVERT(nvarchar(64),  SERVERPROPERTY('ProductVersion')),
    product_level   = CONVERT(nvarchar(64),  SERVERPROPERTY('ProductLevel')),
    server_name     = CONVERT(nvarchar(256), SERVERPROPERTY('ServerName')),
    machine_name    = CONVERT(nvarchar(256), ISNULL(SERVERPROPERTY('MachineName'), SERVERPROPERTY('ServerName'))),
    collation       = CONVERT(nvarchar(128), SERVERPROPERTY('Collation')),
    cpu_count       = (SELECT cpu_count FROM sys.dm_os_sys_info),
    max_memory_mb   = (SELECT CONVERT(bigint, value_in_use) FROM sys.configurations WHERE name = N'max server memory (MB)');
'@

    # Fallback when the caller lacks VIEW SERVER STATE: SERVERPROPERTY needs no permission.
    $m['PlatformLite'] = @'
SELECT
    engine_edition  = CONVERT(int, SERVERPROPERTY('EngineEdition')),
    edition         = CONVERT(nvarchar(128), SERVERPROPERTY('Edition')),
    product_version = CONVERT(nvarchar(64),  SERVERPROPERTY('ProductVersion')),
    product_level   = CONVERT(nvarchar(64),  SERVERPROPERTY('ProductLevel')),
    server_name     = CONVERT(nvarchar(256), SERVERPROPERTY('ServerName')),
    machine_name    = CONVERT(nvarchar(256), ISNULL(SERVERPROPERTY('MachineName'), SERVERPROPERTY('ServerName'))),
    collation       = CONVERT(nvarchar(128), SERVERPROPERTY('Collation')),
    cpu_count       = CONVERT(int, NULL),
    max_memory_mb   = CONVERT(bigint, NULL);
'@

    $m['Agent'] = @'
SELECT agent_running = CASE WHEN EXISTS (SELECT 1 FROM sys.dm_server_services
    WHERE servicename LIKE N'SQL Server Agent%' AND status_desc = N'Running') THEN 1 ELSE 0 END;
'@

    $m['DbList'] = @'
SELECT name FROM sys.databases
WHERE database_id > 4 AND state_desc = N'ONLINE' AND source_database_id IS NULL
ORDER BY name;
'@

    $m['A2'] = @'
SELECT name, state_desc FROM sys.databases
WHERE database_id > 4 AND state_desc <> N'ONLINE'
  AND (@db IS NULL OR name = @db)
ORDER BY name;
'@

    $m['B1'] = @'
SELECT d.name,
       last_full = MAX(b.backup_finish_date),
       age_h     = DATEDIFF(HOUR, MAX(b.backup_finish_date), GETDATE())
FROM sys.databases d
LEFT JOIN msdb.dbo.backupset b ON b.database_name = d.name AND b.type = 'D'
WHERE d.database_id > 4 AND d.state_desc = N'ONLINE' AND d.source_database_id IS NULL
  AND (@db IS NULL OR d.name = @db)
GROUP BY d.name
ORDER BY d.name;
'@

    $m['B2'] = @'
SELECT d.name,
       last_log = MAX(b.backup_finish_date),
       age_h    = DATEDIFF(HOUR, MAX(b.backup_finish_date), GETDATE())
FROM sys.databases d
LEFT JOIN msdb.dbo.backupset b ON b.database_name = d.name AND b.type = 'L'
WHERE d.database_id > 4 AND d.state_desc = N'ONLINE' AND d.source_database_id IS NULL
  AND d.recovery_model_desc = N'FULL'
  AND (@db IS NULL OR d.name = @db)
GROUP BY d.name
ORDER BY d.name;
'@

    $m['B3'] = @'
SELECT TOP (10)
       database_name = b.database_name,
       finished_at   = b.backup_finish_date,
       backup_type   = b.type,
       damaged_total = COUNT(*) OVER ()
FROM msdb.dbo.backupset b
WHERE b.is_damaged = 1 AND b.backup_finish_date > DATEADD(DAY, -7, GETDATE())
ORDER BY b.backup_finish_date DESC;
'@

    $m['C1'] = @'
SELECT d.name,
       last_good = NULLIF(CONVERT(datetime, DATABASEPROPERTYEX(d.name, 'LastGoodCheckDbTime')), '1900-01-01'),
       age_d     = DATEDIFF(DAY, NULLIF(CONVERT(datetime, DATABASEPROPERTYEX(d.name, 'LastGoodCheckDbTime')), '1900-01-01'), GETDATE())
FROM sys.databases d
WHERE d.database_id > 4 AND d.state_desc = N'ONLINE' AND d.source_database_id IS NULL
  AND (@db IS NULL OR d.name = @db)
ORDER BY d.name;
'@

    $m['C2'] = @'
SELECT TOP (10)
       database_name = DB_NAME(sp.database_id),
       file_id       = sp.file_id,
       page_id       = sp.page_id,
       event_type    = sp.event_type,
       error_count   = sp.error_count,
       last_seen     = sp.last_update_date,
       pages_total   = COUNT(*) OVER ()
FROM msdb.dbo.suspect_pages sp
WHERE sp.event_type IN (1, 2, 3)
ORDER BY sp.last_update_date DESC;
'@

    # Runs INSIDE the target database context (FILEPROPERTY is current-DB only).
    $m['D1_Files'] = @'
SELECT file_name = f.name,
       type_desc = f.type_desc,
       size_mb   = CONVERT(decimal(18,1), f.size / 128.0),
       free_pct  = CONVERT(decimal(5,1), CASE WHEN f.size = 0 THEN 100.0
                   ELSE 100.0 * (f.size - CONVERT(bigint, FILEPROPERTY(f.name, 'SpaceUsed'))) / NULLIF(CONVERT(float, f.size), 0) END),
       growth    = f.growth,
       is_percent_growth = f.is_percent_growth,
       max_size  = f.max_size,
       size      = f.size
FROM sys.database_files f
WHERE f.type IN (0, 1);
'@

    $m['D2'] = @'
SELECT volume    = vs.volume_mount_point,
       free_pct  = CONVERT(decimal(5,1), MIN(100.0 * vs.available_bytes / NULLIF(vs.total_bytes, 0))),
       free_gb   = CONVERT(decimal(18,1), MIN(vs.available_bytes / 1073741824.0)),
       total_gb  = CONVERT(decimal(18,1), MIN(vs.total_bytes / 1073741824.0))
FROM sys.master_files mf
CROSS APPLY sys.dm_os_volume_stats(mf.database_id, mf.file_id) vs
GROUP BY vs.volume_mount_point
ORDER BY free_pct ASC;
'@

    $m['E3'] = @'
SELECT ple_seconds = (SELECT MIN(cntr_value) FROM sys.dm_os_performance_counters
                      WHERE counter_name LIKE N'Page life expectancy%'),
       grants_pending = (SELECT SUM(cntr_value) FROM sys.dm_os_performance_counters
                      WHERE counter_name LIKE N'Memory Grants Pending%');
'@

    $m['F1'] = @'
SELECT TOP (10)
       session_id           = wt.session_id,
       blocking_session_id  = wt.blocking_session_id,
       wait_duration_ms     = wt.wait_duration_ms,
       wait_type            = wt.wait_type,
       resource_description = LEFT(ISNULL(wt.resource_description, N''), 120),
       blocked_total        = COUNT(*) OVER ()
FROM sys.dm_os_waiting_tasks wt
WHERE wt.blocking_session_id IS NOT NULL AND wt.blocking_session_id <> 0
ORDER BY wt.wait_duration_ms DESC;
'@

    $m['G1'] = @'
SELECT TOP (10)
       job_name      = j.name,
       failed_at     = msdb.dbo.agent_datetime(h.run_date, h.run_time),
       last_message  = LEFT(ISNULL(h.message, N''), 200),
       failure_total = COUNT(*) OVER ()
FROM msdb.dbo.sysjobhistory h
JOIN msdb.dbo.sysjobs j ON j.job_id = h.job_id
WHERE h.step_id = 0 AND h.run_status = 0
  AND msdb.dbo.agent_datetime(h.run_date, h.run_time) > DATEADD(HOUR, -24, GETDATE())
ORDER BY failed_at DESC;
'@

    $m['H1_Server'] = @'
SELECT setting = c.name, value_in_use = CONVERT(bigint, c.value_in_use)
FROM sys.configurations c
WHERE c.name IN (N'max degree of parallelism', N'cost threshold for parallelism', N'max server memory (MB)');
'@

    $m['H1_TempDb'] = @'
SELECT file_count = COUNT(*), min_size = MIN(size), max_size = MAX(size)
FROM tempdb.sys.database_files
WHERE type = 0;
'@

    $m['H1_DbOptions'] = @'
SELECT name, page_verify_option_desc, is_auto_shrink_on, is_auto_close_on
FROM sys.databases
WHERE database_id > 4 AND (@db IS NULL OR name = @db)
ORDER BY name;
'@

    # instant_file_initialization_enabled column exists on SQL Server 2016 SP1+ only;
    # callers wrap this in try/catch.
    $m['H1_Ifi'] = @'
SELECT ifi = MAX(CASE WHEN instant_file_initialization_enabled = N'Y' THEN 1 ELSE 0 END)
FROM sys.dm_server_services
WHERE servicename LIKE N'SQL Server (%';
'@

    $m['VLF'] = @'
SELECT d.name, vlf_count = COUNT(*)
FROM sys.databases d
CROSS APPLY sys.dm_db_log_info(d.database_id) li
WHERE d.database_id > 4 AND d.state_desc = N'ONLINE'
  AND (@db IS NULL OR d.name = @db)
GROUP BY d.name
HAVING COUNT(*) > 300
ORDER BY vlf_count DESC;
'@

    # {DB}. is replaced with a bracket-quoted database name validated against
    # sys.databases (or stripped entirely on Azure SQL Database, where the
    # connection is already scoped to the target database).
    $m['J1'] = @'
SELECT TOP (10)
       table_name = o.name,
       stat_name  = s.name,
       row_count  = sp.rows,
       modifications = sp.modification_counter,
       mod_pct    = CONVERT(decimal(10,1), 100.0 * sp.modification_counter / NULLIF(CONVERT(float, sp.rows), 0))
FROM {DB}.sys.stats s
JOIN {DB}.sys.objects o ON o.object_id = s.object_id AND o.type = 'U' AND o.is_ms_shipped = 0
CROSS APPLY {DB}.sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
WHERE sp.rows > 10000 AND sp.modification_counter > 0.20 * sp.rows
ORDER BY mod_pct DESC;
'@

    $m['J2'] = @'
SELECT TOP (10)
       object_name    = OBJECT_NAME(ps.object_id, ps.database_id),
       index_id       = ps.index_id,
       frag_pct       = CONVERT(decimal(5,1), ps.avg_fragmentation_in_percent),
       page_count     = ps.page_count,
       affected_total = COUNT(*) OVER ()
FROM sys.dm_db_index_physical_stats(DB_ID(@db), NULL, NULL, NULL, 'LIMITED') ps
WHERE ps.page_count >= 1000 AND ps.avg_fragmentation_in_percent > 30 AND ps.index_id > 0
ORDER BY ps.avg_fragmentation_in_percent DESC;
'@

    $m['S1'] = @'
SELECT name, is_disabled FROM sys.sql_logins WHERE principal_id = 1;
'@

    $m['S2'] = @'
SELECT integrated_only = CONVERT(int, SERVERPROPERTY('IsIntegratedSecurityOnly'));
'@

    $m['S3'] = @'
SELECT TOP (20)
       member_name    = m.name,
       member_type    = m.type_desc,
       sysadmin_total = COUNT(*) OVER ()
FROM sys.server_role_members rm
JOIN sys.server_principals r ON r.principal_id = rm.role_principal_id AND r.name = N'sysadmin'
JOIN sys.server_principals m ON m.principal_id = rm.member_principal_id
ORDER BY m.name;
'@

    # Runs INSIDE the target database context.
    $m['S4'] = @'
SELECT user_name = dp.name
FROM sys.database_principals dp
LEFT JOIN sys.server_principals sp ON sp.sid = dp.sid
WHERE dp.type = 'S' AND dp.authentication_type_desc = N'INSTANCE'
  AND sp.sid IS NULL
  AND dp.name NOT IN (N'dbo', N'guest', N'INFORMATION_SCHEMA', N'sys')
ORDER BY dp.name;
'@

    $m['S5'] = @'
SELECT name FROM sys.databases
WHERE database_id > 4 AND is_encrypted = 0 AND (@db IS NULL OR name = @db)
ORDER BY name;
'@

    $m['S6'] = @'
SELECT TOP (10)
       database_name     = b.database_name,
       finished_at       = b.backup_finish_date,
       unencrypted_total = COUNT(*) OVER ()
FROM msdb.dbo.backupset b
WHERE b.type = 'D' AND b.backup_finish_date > DATEADD(DAY, -7, GETDATE())
  AND b.encryptor_type IS NULL
ORDER BY b.backup_finish_date DESC;
'@

    $m['S7'] = @'
SELECT value_in_use = CONVERT(int, value_in_use) FROM sys.configurations WHERE name = N'xp_cmdshell';
'@

    return $m
}

# ===========================================================================
# Connectivity + query helpers (System.Data.SqlClient - present in Windows
# PowerShell 5.1 and pwsh 7.x; same driver the rest of this repo uses).
# ===========================================================================
function Invoke-AuditQuery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Data.SqlClient.SqlConnection]$Connection,
        [Parameter(Mandatory = $true)][string]$Sql,
        [hashtable]$Parameters,
        [int]$TimeoutSec = 30
    )
    $cmd = $Connection.CreateCommand()
    try {
        $cmd.CommandText = $Sql
        $cmd.CommandTimeout = $TimeoutSec
        if ($Parameters) {
            foreach ($k in $Parameters.Keys) {
                $p = $cmd.Parameters.Add(('@' + $k.TrimStart('@')), [System.Data.SqlDbType]::NVarChar, -1)
                if ($null -eq $Parameters[$k]) { $p.Value = [System.DBNull]::Value } else { $p.Value = [string]$Parameters[$k] }
            }
        }
        $adapter = [System.Data.SqlClient.SqlDataAdapter]::new($cmd)
        $dt = [System.Data.DataTable]::new()
        [void]$adapter.Fill($dt)
        # Leading comma is load-bearing: it stops PowerShell enumerating the DataTable.
        return , $dt
    }
    finally { $cmd.Dispose() }
}

function Invoke-AuditDbQuery {
    <# Run a query in the context of a specific database. The database name MUST come
       from the sys.databases allowlist (never raw user input). On Azure SQL Database
       (-Direct) the connection is already scoped, so the statement runs as-is. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Data.SqlClient.SqlConnection]$Connection,
        [Parameter(Mandatory = $true)][string]$DatabaseName,
        [Parameter(Mandatory = $true)][string]$Sql,
        [switch]$Direct,
        [int]$TimeoutSec = 30
    )
    if ($Direct) {
        return Invoke-AuditQuery -Connection $Connection -Sql $Sql -TimeoutSec $TimeoutSec
    }
    $qdb = '[' + ($DatabaseName -replace '\]', ']]') + ']'
    $wrapper = 'EXEC ' + $qdb + '.sys.sp_executesql @stmt'
    return Invoke-AuditQuery -Connection $Connection -Sql $wrapper -Parameters @{ stmt = $Sql } -TimeoutSec $TimeoutSec
}

function Get-AuditPlatform {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Data.SqlClient.SqlConnection]$Connection,
        [Parameter(Mandatory = $true)][hashtable]$SqlMap
    )
    try {
        $dt = Invoke-AuditQuery -Connection $Connection -Sql $SqlMap['Platform']
    }
    catch {
        Write-Verbose ('Full platform probe unavailable ({0}); falling back to SERVERPROPERTY-only.' -f $_.Exception.Message)
        $dt = Invoke-AuditQuery -Connection $Connection -Sql $SqlMap['PlatformLite']
    }
    $r = $dt.Rows[0]
    $engine = [int]$r.engine_edition
    if ($engine -eq 5) { $platformName = 'AzureDb' }
    elseif ($engine -eq 8) { $platformName = 'MI' }
    else { $platformName = 'Box' }

    $productVersion = [string]$r.product_version
    $major = 0
    [void][int]::TryParse(($productVersion.Split('.')[0]), [ref]$major)

    $cpu = 0
    if (-not ($r.cpu_count -is [System.DBNull])) { $cpu = [int]$r.cpu_count }
    $maxMem = $null
    if (-not ($r.max_memory_mb -is [System.DBNull])) { $maxMem = [long]$r.max_memory_mb }

    $agent = $false
    if ($engine -eq 8) { $agent = $true }
    elseif ($engine -ne 5 -and $engine -ne 4) {
        try {
            $adt = Invoke-AuditQuery -Connection $Connection -Sql $SqlMap['Agent']
            $agent = ([int]$adt.Rows[0].agent_running -eq 1)
        }
        catch {
            Write-Verbose ('Agent service probe unavailable: {0}' -f $_.Exception.Message)
            $agent = ($engine -in @(2, 3))
        }
    }

    return [pscustomobject]@{
        EngineEdition  = $engine
        PlatformName   = $platformName
        Edition        = [string]$r.edition
        ProductVersion = $productVersion
        ProductLevel   = [string]$r.product_level
        MajorVersion   = $major
        ServerName     = [string]$r.server_name
        MachineName    = [string]$r.machine_name
        Collation      = [string]$r.collation
        CpuCount       = $cpu
        MaxMemoryMB    = $maxMem
        AgentPresent   = $agent
    }
}

# ===========================================================================
# Finding + formatting helpers
# ===========================================================================
function New-AuditFinding {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$CheckId,
        [Parameter(Mandatory = $true)][string]$CheckName,
        [Parameter(Mandatory = $true)][ValidateSet('Emergency', 'Critical', 'Warning', 'Info')][string]$Severity,
        [Parameter(Mandatory = $true)][string]$Message,
        [object[]]$Evidence,
        [int]$FixPriority = 90,
        [switch]$IsCheckError
    )
    return [pscustomobject]@{
        CheckId      = $CheckId
        CheckName    = $CheckName
        Severity     = $Severity
        Message      = $Message
        Evidence     = @($Evidence)
        FixPriority  = $FixPriority
        IsCheckError = [bool]$IsCheckError
    }
}

function Format-AuditNameList {
    [CmdletBinding()]
    param([string[]]$Names, [int]$Max = 10)
    if (-not $Names -or $Names.Count -eq 0) { return '' }
    if ($Names.Count -le $Max) { return ($Names -join ', ') }
    return (($Names[0..($Max - 1)] -join ', ') + (' and {0} more' -f ($Names.Count - $Max)))
}

function ConvertTo-AuditEvidence {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.Data.DataTable]$Table, [int]$Max = 20)
    $rows = @()
    $i = 0
    foreach ($r in $Table.Rows) {
        if ($i -ge $Max) { break }
        $o = [ordered]@{}
        foreach ($col in $Table.Columns) {
            $v = $r[$col.ColumnName]
            if ($v -is [System.DBNull]) { $v = '' }
            $o[$col.ColumnName] = $v
        }
        $rows += [pscustomobject]$o
        $i++
    }
    return , $rows
}

# ===========================================================================
# Check catalog. Thresholds are the aDBA operational-canon statics
# (docs/OPERATIONAL_CANON_v1.md section 1) - do not invent new numbers here.
# ===========================================================================
function Get-AuditCheckCatalog {
    [CmdletBinding()]
    param()

    $safeAuto = 'SAFE_AUTO within maintenance windows'
    $approval = 'APPROVAL (one-click, human-approved)'

    $catalog = @(

        [pscustomobject]@{
            Id = 'A1'; Name = 'Instance reachable'; Domain = 'Availability'; Severity = 'Emergency'
            Platforms = @('Box', 'MI', 'AzureDb'); MinVersion = 0; Mode = 'Static'; CanonRef = 'A1'
            ActionCode = ''; ActionTier = ''
            FixPriority = 1
            WhyItMatters = 'If the instance is unreachable nothing else matters. This audit connecting successfully is itself the check.'
            NaReason = ''
            PassText = 'Instance reachable and responsive (the audit connected and ran).'
            Run = $null
        }

        [pscustomobject]@{
            Id = 'A2'; Name = 'Database state'; Domain = 'Availability'; Severity = 'Critical'
            Platforms = @('Box', 'MI', 'AzureDb'); MinVersion = 0; Mode = 'Static'; CanonRef = 'A2'
            ActionCode = ''; ActionTier = ''
            FixPriority = 5
            WhyItMatters = 'A database that is SUSPECT, RECOVERY_PENDING or OFFLINE is invisible to applications right now. This is an outage, not a warning sign.'
            NaReason = ''
            PassText = 'All user databases are ONLINE.'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['A2'] -Parameters @{ db = $Ctx.DatabaseFilter } -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                $names = @($dt.Rows | ForEach-Object { ('{0} ({1})' -f $_.name, $_.state_desc) })
                New-AuditFinding -CheckId 'A2' -CheckName 'Database state' -Severity 'Critical' -FixPriority 5 -Evidence (ConvertTo-AuditEvidence -Table $dt) -Message ('{0} user database(s) are not ONLINE: {1}. Applications cannot use these databases right now - investigate before anything else on this list.' -f $dt.Rows.Count, (Format-AuditNameList -Names $names))
            }
        }

        [pscustomobject]@{
            Id = 'B1'; Name = 'Full backup age'; Domain = 'Backups'; Severity = 'Critical'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = 'B1'
            ActionCode = 'run_backup'; ActionTier = $safeAuto
            FixPriority = 20
            WhyItMatters = 'A database without a recent full backup cannot be recovered past its last backup. Canon thresholds: warn over 25h, critical over 49h; a database with no full backup at all is unrecoverable.'
            NaReason = 'Azure SQL Database backups are managed by the platform (automated backups) - n/a.'
            PassText = 'Every user database has a full backup within the last 25 hours.'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['B1'] -Parameters @{ db = $Ctx.DatabaseFilter } -TimeoutSec $Ctx.QueryTimeoutSec
                $never = @(); $crit = @(); $warn = @()
                foreach ($row in $dt.Rows) {
                    if ($row.age_h -is [System.DBNull]) { $never += $row }
                    elseif ([int]$row.age_h -gt 49) { $crit += $row }
                    elseif ([int]$row.age_h -gt 25) { $warn += $row }
                }
                if ($never.Count -gt 0) {
                    New-AuditFinding -CheckId 'B1' -CheckName 'Full backup age' -Severity 'Critical' -FixPriority 10 -Evidence @($never | ForEach-Object { [pscustomobject]@{ Database = [string]$_.name; LastFullBackup = 'never'; AgeHours = 'n/a' } }) -Message ('{0} user database(s) have NEVER had a full backup: {1}. If a disk fails today this data is gone. Take a full backup now.' -f $never.Count, (Format-AuditNameList -Names @($never | ForEach-Object { [string]$_.name })))
                }
                $overdue = @($crit) + @($warn)
                if ($overdue.Count -gt 0) {
                    if ($crit.Count -gt 0) { $sev = 'Critical' } else { $sev = 'Warning' }
                    New-AuditFinding -CheckId 'B1' -CheckName 'Full backup age' -Severity $sev -FixPriority 20 -Evidence @($overdue | ForEach-Object { [pscustomobject]@{ Database = [string]$_.name; LastFullBackup = $_.last_full; AgeHours = [int]$_.age_h } }) -Message ('{0} user database(s) have an overdue full backup (canon: warn >25h, critical >49h): {1}.' -f $overdue.Count, (Format-AuditNameList -Names @($overdue | ForEach-Object { ('{0} ({1}h)' -f $_.name, $_.age_h) })))
                }
            }
        }

        [pscustomobject]@{
            Id = 'B2'; Name = 'Log backup age (FULL recovery)'; Domain = 'Backups'; Severity = 'Critical'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = 'B2'
            ActionCode = 'run_backup'; ActionTier = $safeAuto
            FixPriority = 40
            WhyItMatters = 'In FULL recovery the log grows until it is backed up, and the recovery point objective is only as good as the last log backup. Canon thresholds: warn over 2h, critical over 4h.'
            NaReason = 'Azure SQL Database backups are managed by the platform (automated backups) - n/a.'
            PassText = 'Every FULL-recovery database has a log backup within the last 2 hours.'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['B2'] -Parameters @{ db = $Ctx.DatabaseFilter } -TimeoutSec $Ctx.QueryTimeoutSec
                $bad = @()
                foreach ($row in $dt.Rows) {
                    if ($row.age_h -is [System.DBNull]) { $bad += @{ Row = $row; Sev = 'Critical'; Age = 'never' } }
                    elseif ([int]$row.age_h -gt 4) { $bad += @{ Row = $row; Sev = 'Critical'; Age = ('{0}h' -f $row.age_h) } }
                    elseif ([int]$row.age_h -gt 2) { $bad += @{ Row = $row; Sev = 'Warning'; Age = ('{0}h' -f $row.age_h) } }
                }
                if ($bad.Count -eq 0) { return }
                if (@($bad | Where-Object { $_.Sev -eq 'Critical' }).Count -gt 0) { $sev = 'Critical' } else { $sev = 'Warning' }
                New-AuditFinding -CheckId 'B2' -CheckName 'Log backup age (FULL recovery)' -Severity $sev -FixPriority 40 -Evidence @($bad | ForEach-Object { [pscustomobject]@{ Database = [string]$_.Row.name; LastLogBackup = $_.Row.last_log; Age = $_.Age } }) -Message ('{0} FULL-recovery database(s) have overdue (or missing) log backups (canon: warn >2h, critical >4h): {1}. Their transaction logs are growing and the recovery point is slipping.' -f $bad.Count, (Format-AuditNameList -Names @($bad | ForEach-Object { ('{0} ({1})' -f $_.Row.name, $_.Age) })))
            }
        }

        [pscustomobject]@{
            Id = 'B3'; Name = 'Damaged backups (last 7 days)'; Domain = 'Backups'; Severity = 'Critical'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = 'B3'
            ActionCode = ''; ActionTier = ''
            FixPriority = 15
            WhyItMatters = 'A backup flagged damaged is a backup you cannot restore from. You will only find out it was your last good copy when you need it.'
            NaReason = 'Azure SQL Database backups are managed by the platform - n/a.'
            PassText = 'No backups flagged damaged in the last 7 days.'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['B3'] -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                $total = [int]$dt.Rows[0].damaged_total
                New-AuditFinding -CheckId 'B3' -CheckName 'Damaged backups (last 7 days)' -Severity 'Critical' -FixPriority 15 -Evidence (ConvertTo-AuditEvidence -Table $dt) -Message ('{0} backup(s) in the last 7 days are flagged damaged in msdb. Re-take these backups and verify your backup target (disk/network) health.' -f $total)
            }
        }

        [pscustomobject]@{
            Id = 'C1'; Name = 'CHECKDB age'; Domain = 'Integrity'; Severity = 'Critical'
            Platforms = @('Box', 'MI', 'AzureDb'); MinVersion = 13; Mode = 'Static'; CanonRef = 'C1'
            ActionCode = 'run_checkdb'; ActionTier = $safeAuto
            FixPriority = 35
            WhyItMatters = 'Corruption that is not looked for is corruption that spreads into your backups. Canon thresholds: warn over 7 days, critical over 14 days since the last known-good integrity check. This audit reads the recorded timestamp only - it never runs the integrity check itself.'
            NaReason = ''
            PassText = 'Every user database has a known-good integrity check within 7 days.'
            Run = {
                param($Ctx)
                if ($Ctx.IsAzureDb -and -not $Ctx.DatabaseFilter) {
                    return (New-AuditFinding -CheckId 'C1' -CheckName 'CHECKDB age' -Severity 'Info' -FixPriority 35 -Message 'On Azure SQL Database, re-run this audit with -Database <name> to read the integrity-check timestamp of a specific database.')
                }
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['C1'] -Parameters @{ db = $Ctx.DatabaseFilter } -TimeoutSec $Ctx.QueryTimeoutSec
                $never = @(); $crit = @(); $warn = @()
                foreach ($row in $dt.Rows) {
                    if ($row.age_d -is [System.DBNull]) { $never += $row }
                    elseif ([int]$row.age_d -gt 14) { $crit += $row }
                    elseif ([int]$row.age_d -gt 7) { $warn += $row }
                }
                $all = @($never) + @($crit) + @($warn)
                if ($all.Count -eq 0) { return }
                if ($never.Count -gt 0 -or $crit.Count -gt 0) { $sev = 'Critical' } else { $sev = 'Warning' }
                New-AuditFinding -CheckId 'C1' -CheckName 'CHECKDB age' -Severity $sev -FixPriority 35 -Evidence @($all | ForEach-Object { $ageTxt = 'never'; if (-not ($_.age_d -is [System.DBNull])) { $ageTxt = ('{0}d' -f $_.age_d) }; [pscustomobject]@{ Database = [string]$_.name; LastKnownGood = $_.last_good; Age = $ageTxt } }) -Message ('{0} database(s) are overdue an integrity check (canon: warn >7d, critical >14d; {1} have never had one recorded): {2}.' -f $all.Count, $never.Count, (Format-AuditNameList -Names @($all | ForEach-Object { [string]$_.name })))
            }
        }

        [pscustomobject]@{
            Id = 'C2'; Name = 'Corruption detected (suspect pages)'; Domain = 'Integrity'; Severity = 'Emergency'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = 'C2'
            ActionCode = 'repair_corruption'; ActionTier = 'special'
            FixPriority = 1
            WhyItMatters = 'The server has already hit 823/824/825 errors reading these pages. This is active corruption: act now, starting with verifying your last good backups. Never run repair options as a first response.'
            NaReason = 'suspect_pages lives in msdb, which Azure SQL Database does not expose - the platform monitors page integrity itself.'
            PassText = 'No suspect pages recorded (no 823/824/825 errors).'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['C2'] -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                $total = [int]$dt.Rows[0].pages_total
                New-AuditFinding -CheckId 'C2' -CheckName 'Corruption detected (suspect pages)' -Severity 'Emergency' -FixPriority 1 -Evidence (ConvertTo-AuditEvidence -Table $dt) -Message ('{0} suspect page(s) recorded in msdb.dbo.suspect_pages - the server has hit real I/O corruption errors (823/824/825). Verify your backups NOW and plan a restore or page-level recovery with a human in the loop.' -f $total)
            }
        }

        [pscustomobject]@{
            Id = 'D1'; Name = 'Data/log file free space + autogrowth'; Domain = 'Space'; Severity = 'Critical'
            Platforms = @('Box', 'MI', 'AzureDb'); MinVersion = 0; Mode = 'Static'; CanonRef = 'D1'
            ActionCode = 'grow_file'; ActionTier = $approval
            FixPriority = 30
            WhyItMatters = 'A data or log file that cannot grow and is nearly full stops the database dead. Canon floors: warn under 20% free, critical under 10% free for growth-constrained files. Bad autogrowth settings (percent growth on logs, 1MB increments, near a max_size cap) cause stalls and outages later.'
            NaReason = ''
            PassText = 'No growth-constrained file is low on space, and no risky autogrowth settings found.'
            Run = {
                param($Ctx)
                if ($Ctx.IsAzureDb -and $Ctx.Databases.Count -eq 0) {
                    return (New-AuditFinding -CheckId 'D1' -CheckName 'Data/log file free space + autogrowth' -Severity 'Info' -FixPriority 30 -Message 'On Azure SQL Database, re-run this audit with -Database <name> to inspect file space for a specific database.')
                }
                $lowFiles = @(); $growthIssues = @()
                foreach ($db in $Ctx.Databases) {
                    try {
                        $dt = Invoke-AuditDbQuery -Connection $Ctx.Connection -DatabaseName $db -Sql $Ctx.Sql['D1_Files'] -Direct:$Ctx.IsAzureDb -TimeoutSec $Ctx.QueryTimeoutSec
                        foreach ($r in $dt.Rows) {
                            $maxSize = [long]$r.max_size; $size = [long]$r.size; $growth = [long]$r.growth
                            $isPct = [bool]$r.is_percent_growth
                            $freePct = $null
                            if (-not ($r.free_pct -is [System.DBNull])) { $freePct = [double]$r.free_pct }
                            $capped = ($maxSize -gt 0 -and $maxSize -ne 268435456 -and $size -ge (0.9 * $maxSize))
                            $constrained = (($growth -eq 0) -or $capped)
                            if ($constrained -and $null -ne $freePct -and $freePct -lt 20) {
                                if ($growth -eq 0) { $why = 'autogrowth disabled' } else { $why = 'within 10% of max_size cap' }
                                $lowFiles += [pscustomobject]@{ Database = $db; File = [string]$r.file_name; Type = [string]$r.type_desc; SizeMB = $r.size_mb; FreePct = $freePct; Constraint = $why }
                            }
                            if ($isPct -and ([string]$r.type_desc) -eq 'LOG') {
                                $growthIssues += [pscustomobject]@{ Database = $db; File = [string]$r.file_name; Issue = 'percent autogrowth on a log file (growth events get bigger and slower over time)' }
                            }
                            if (-not $isPct -and $growth -eq 128) {
                                $growthIssues += [pscustomobject]@{ Database = $db; File = [string]$r.file_name; Issue = '1MB fixed autogrowth (causes constant tiny growth events)' }
                            }
                            if ($capped) {
                                $growthIssues += [pscustomobject]@{ Database = $db; File = [string]$r.file_name; Issue = 'file size is within 10% of its max_size cap' }
                            }
                        }
                    }
                    catch {
                        $Ctx.Notes.Add(('D1: could not inspect files in database [{0}]: {1}' -f $db, $_.Exception.Message))
                    }
                }
                if ($lowFiles.Count -gt 0) {
                    if (@($lowFiles | Where-Object { $_.FreePct -lt 10 }).Count -gt 0) { $sev = 'Critical' } else { $sev = 'Warning' }
                    New-AuditFinding -CheckId 'D1' -CheckName 'Data/log file free space' -Severity $sev -FixPriority 30 -Evidence $lowFiles -Message ('{0} database file(s) are low on free space AND cannot grow freely (canon floors: warn <20%, critical <10%). These are out-of-space outages waiting to happen.' -f $lowFiles.Count)
                }
                if ($growthIssues.Count -gt 0) {
                    New-AuditFinding -CheckId 'D1' -CheckName 'Autogrowth configuration' -Severity 'Warning' -FixPriority 58 -Evidence $growthIssues -Message ('{0} file(s) have risky autogrowth settings. Fix these in quiet hours - each one is a future stall or outage.' -f $growthIssues.Count)
                }
            }
        }

        [pscustomobject]@{
            Id = 'D2'; Name = 'Volume free space'; Domain = 'Space'; Severity = 'Critical'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = 'D2'
            ActionCode = ''; ActionTier = ''
            FixPriority = 25
            WhyItMatters = 'When the volume fills, every database with a file on it stops at once - autogrowth cannot save you. Canon thresholds: warn under 15% free, critical under 7% free.'
            NaReason = 'Azure SQL Database storage is managed by the platform - n/a.'
            PassText = 'Every volume hosting database files has at least 15% free space.'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['D2'] -TimeoutSec $Ctx.QueryTimeoutSec
                $bad = @()
                foreach ($r in $dt.Rows) {
                    if ($r.free_pct -is [System.DBNull]) { continue }
                    if ([double]$r.free_pct -lt 15) { $bad += $r }
                }
                if ($bad.Count -eq 0) { return }
                if (@($bad | Where-Object { [double]$_.free_pct -lt 7 }).Count -gt 0) { $sev = 'Critical' } else { $sev = 'Warning' }
                New-AuditFinding -CheckId 'D2' -CheckName 'Volume free space' -Severity $sev -FixPriority 25 -Evidence @($bad | ForEach-Object { [pscustomobject]@{ Volume = [string]$_.volume; FreePct = $_.free_pct; FreeGB = $_.free_gb; TotalGB = $_.total_gb } }) -Message ('{0} volume(s) hosting database files are low on space (canon: warn <15%, critical <7%): {1}. Free space or extend the volume before autogrowth hits the wall.' -f $bad.Count, (Format-AuditNameList -Names @($bad | ForEach-Object { ('{0} ({1}% free)' -f $_.volume, $_.free_pct) })))
            }
        }

        [pscustomobject]@{
            Id = 'E3'; Name = 'Memory pressure snapshot (PLE)'; Domain = 'Performance'; Severity = 'Warning'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = 'E3'
            ActionCode = ''; ActionTier = ''
            FixPriority = 50
            WhyItMatters = 'Very low page life expectancy plus pending memory grants means the buffer pool is churning and queries are waiting for memory. The 300s floor used here is a crude static hint, not a verdict - aDBA replaces it with a per-instance baseline after install (this is deliberately NOT the "PLE 300" myth treated as gospel).'
            NaReason = 'The relevant performance counters are not exposed on Azure SQL Database - the platform monitors memory health.'
            PassText = 'Page life expectancy is above the 300s static floor and no memory grants are pending.'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['E3'] -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                $r = $dt.Rows[0]
                if ($r.ple_seconds -is [System.DBNull]) { return }
                $ple = [long]$r.ple_seconds
                $grants = 0
                if (-not ($r.grants_pending -is [System.DBNull])) { $grants = [long]$r.grants_pending }
                if ($ple -gt 300 -and $grants -eq 0) { return }
                $msgParts = @()
                if ($ple -le 300) { $msgParts += ('page life expectancy is {0}s (static floor 300s - a hint, not a verdict; aDBA baselines this per instance after install)' -f $ple) }
                if ($grants -gt 0) { $msgParts += ('{0} memory grant(s) are pending right now (queries waiting for workspace memory)' -f $grants) }
                New-AuditFinding -CheckId 'E3' -CheckName 'Memory pressure snapshot (PLE)' -Severity 'Warning' -FixPriority 50 -Evidence @([pscustomobject]@{ PleSeconds = $ple; MemoryGrantsPending = $grants }) -Message ('Possible memory pressure: {0}.' -f ($msgParts -join '; '))
            }
        }

        [pscustomobject]@{
            Id = 'F1'; Name = 'Blocking snapshot'; Domain = 'Blocking'; Severity = 'Warning'
            Platforms = @('Box', 'MI', 'AzureDb'); MinVersion = 0; Mode = 'Static'; CanonRef = 'F1'
            ActionCode = 'kill_blocker'; ActionTier = 'APPROVAL (guarded, human-approved)'
            FixPriority = 45
            WhyItMatters = 'This is a point-in-time snapshot taken while the audit ran. A lead blocker holding others for 30+ seconds usually means an open transaction someone forgot about. Canon thresholds: warn at 30s, critical at 120s of blocked wait.'
            NaReason = ''
            PassText = 'No significant blocking observed at audit time (point-in-time snapshot).'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['F1'] -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                $maxWait = 0
                foreach ($r in $dt.Rows) { if ([long]$r.wait_duration_ms -gt $maxWait) { $maxWait = [long]$r.wait_duration_ms } }
                if ($maxWait -lt 30000) { return }
                if ($maxWait -ge 120000) { $sev = 'Critical' } else { $sev = 'Warning' }
                $total = [int]$dt.Rows[0].blocked_total
                New-AuditFinding -CheckId 'F1' -CheckName 'Blocking snapshot' -Severity $sev -FixPriority 45 -Evidence (ConvertTo-AuditEvidence -Table $dt) -Message ('Blocking observed (point-in-time snapshot): {0} blocked task(s), longest wait {1}s (canon: warn >=30s, critical >=120s). Find the lead blocker session and check for an open transaction.' -f $total, [int]($maxWait / 1000))
            }
        }

        [pscustomobject]@{
            Id = 'G1'; Name = 'Agent job failures (24h)'; Domain = 'Jobs'; Severity = 'Warning'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = 'G1'
            ActionCode = 'retry_job'; ActionTier = $safeAuto
            FixPriority = 55
            WhyItMatters = 'Failed Agent jobs are usually failed maintenance: backups, integrity checks or ETL that silently stopped. Yesterday''s failed backup job is tomorrow''s unrecoverable database.'
            NaReason = 'Azure SQL Database has no SQL Server Agent - use Elastic Jobs or external scheduling.'
            PassText = 'No Agent job failures in the last 24 hours.'
            Run = {
                param($Ctx)
                if (-not $Ctx.Platform.AgentPresent) {
                    return (New-AuditFinding -CheckId 'G1' -CheckName 'Agent job failures (24h)' -Severity 'Info' -FixPriority 55 -Message 'SQL Server Agent is not present or not running on this instance (Express edition has no Agent). Scheduled maintenance cannot run through Agent here - aDBA supports external scheduling for exactly this case.')
                }
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['G1'] -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                $total = [int]$dt.Rows[0].failure_total
                New-AuditFinding -CheckId 'G1' -CheckName 'Agent job failures (24h)' -Severity 'Warning' -FixPriority 55 -Evidence (ConvertTo-AuditEvidence -Table $dt) -Message ('{0} Agent job failure(s) in the last 24 hours: {1}. Check whether any of these are backup or integrity-check jobs first.' -f $total, (Format-AuditNameList -Names @($dt.Rows | ForEach-Object { [string]$_.job_name } | Select-Object -Unique)))
            }
        }

        [pscustomobject]@{
            Id = 'H1'; Name = 'Configuration drift'; Domain = 'Configuration'; Severity = 'Warning'
            Platforms = @('Box', 'MI', 'AzureDb'); MinVersion = 0; Mode = 'Static'; CanonRef = 'H1'
            ActionCode = 'fix_config_drift'; ActionTier = $approval
            FixPriority = 62
            WhyItMatters = 'Defaults that made sense in 2005 (MAXDOP 0, cost threshold 5, unlimited max memory, one tempdb file) hurt on modern hardware. Auto-shrink actively damages performance. Each item here is a known, well-documented best practice.'
            NaReason = ''
            PassText = 'No configuration drift found against the checked best practices.'
            Run = {
                param($Ctx)
                $items = @(); $shrinkDbs = @()
                if (-not $Ctx.IsAzureDb) {
                    try {
                        $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['H1_Server'] -TimeoutSec $Ctx.QueryTimeoutSec
                        foreach ($r in $dt.Rows) {
                            $name = [string]$r.setting; $val = [long]$r.value_in_use
                            if ($name -eq 'max degree of parallelism' -and $val -eq 0 -and $Ctx.Platform.CpuCount -gt 8) {
                                $items += [pscustomobject]@{ Scope = 'server'; Item = ('MAXDOP is 0 on a {0}-core server - one query can flood every scheduler' -f $Ctx.Platform.CpuCount) }
                            }
                            if ($name -eq 'cost threshold for parallelism' -and $val -eq 5) {
                                $items += [pscustomobject]@{ Scope = 'server'; Item = 'cost threshold for parallelism is still the legacy default (5) - trivial queries go parallel' }
                            }
                            if ($name -eq 'max server memory (MB)' -and $val -eq 2147483647) {
                                $items += [pscustomobject]@{ Scope = 'server'; Item = 'max server memory is unlimited (default) - SQL Server can starve the OS' }
                            }
                        }
                    }
                    catch { $Ctx.Notes.Add(('H1: server configuration probe skipped: {0}' -f $_.Exception.Message)) }
                    try {
                        $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['H1_TempDb'] -TimeoutSec $Ctx.QueryTimeoutSec
                        if ($dt.Rows.Count -gt 0) {
                            $r = $dt.Rows[0]
                            $fileCount = [int]$r.file_count
                            $expected = [Math]::Min(8, [Math]::Max(1, $Ctx.Platform.CpuCount))
                            if ($Ctx.Platform.CpuCount -gt 0 -and $fileCount -lt $expected) {
                                $items += [pscustomobject]@{ Scope = 'tempdb'; Item = ('tempdb has {0} data file(s); {1} recommended for {2} logical CPUs (reduces allocation contention)' -f $fileCount, $expected, $Ctx.Platform.CpuCount) }
                            }
                            if ($fileCount -gt 1 -and (-not ($r.min_size -is [System.DBNull])) -and ([long]$r.min_size -ne [long]$r.max_size)) {
                                $items += [pscustomobject]@{ Scope = 'tempdb'; Item = 'tempdb data files are unevenly sized - proportional fill skews to the biggest file' }
                            }
                        }
                    }
                    catch { $Ctx.Notes.Add(('H1: tempdb probe skipped: {0}' -f $_.Exception.Message)) }
                    try {
                        $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['H1_Ifi'] -TimeoutSec $Ctx.QueryTimeoutSec
                        if ($dt.Rows.Count -gt 0 -and (-not ($dt.Rows[0].ifi -is [System.DBNull])) -and ([int]$dt.Rows[0].ifi -eq 0)) {
                            $items += [pscustomobject]@{ Scope = 'server'; Item = 'instant file initialization is disabled - data-file growth and restores zero every byte first' }
                        }
                    }
                    catch { Write-Verbose ('H1: IFI probe not available on this build: {0}' -f $_.Exception.Message) }
                }
                try {
                    $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['H1_DbOptions'] -Parameters @{ db = $Ctx.DatabaseFilter } -TimeoutSec $Ctx.QueryTimeoutSec
                    foreach ($r in $dt.Rows) {
                        $dbn = [string]$r.name
                        if (([string]$r.page_verify_option_desc) -ne 'CHECKSUM') {
                            $items += [pscustomobject]@{ Scope = $dbn; Item = ('page verify is {0} (should be CHECKSUM to catch storage corruption)' -f $r.page_verify_option_desc) }
                        }
                        if ([bool]$r.is_auto_shrink_on) { $shrinkDbs += $dbn }
                        if ([bool]$r.is_auto_close_on) {
                            $items += [pscustomobject]@{ Scope = $dbn; Item = 'auto_close is ON (connection storms pay a full open/close cycle)' }
                        }
                    }
                }
                catch { $Ctx.Notes.Add(('H1: database options probe skipped: {0}' -f $_.Exception.Message)) }
                if ($shrinkDbs.Count -gt 0) {
                    New-AuditFinding -CheckId 'H1' -CheckName 'Auto-shrink enabled' -Severity 'Warning' -FixPriority 60 -Evidence @($shrinkDbs | ForEach-Object { [pscustomobject]@{ Database = $_; Option = 'is_auto_shrink_on = 1' } }) -Message ('{0} database(s) have auto-shrink enabled: {1}. Auto-shrink fragments every index it touches and the space just grows back - turn it off.' -f $shrinkDbs.Count, (Format-AuditNameList -Names $shrinkDbs))
                }
                if ($items.Count -gt 0) {
                    if ($items.Count -ge 3) { $sev = 'Warning' } else { $sev = 'Info' }
                    New-AuditFinding -CheckId 'H1' -CheckName 'Configuration drift' -Severity $sev -FixPriority 62 -Evidence $items -Message ('{0} configuration deviation(s) from well-documented best practice. Each one is listed in the evidence with what to change and why.' -f $items.Count)
                }
            }
        }

        [pscustomobject]@{
            Id = 'VLF'; Name = 'Log file VLF count'; Domain = 'Space'; Severity = 'Warning'
            Platforms = @('Box', 'MI', 'AzureDb'); MinVersion = 13; Mode = 'Static'; CanonRef = 'D1'
            ActionCode = ''; ActionTier = ''
            FixPriority = 65
            WhyItMatters = 'Thousands of virtual log files slow recovery, restores and log backups dramatically. It usually means the log grew in many tiny increments (see the autogrowth findings).'
            NaReason = ''
            PassText = 'No user database has more than 300 virtual log files.'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['VLF'] -Parameters @{ db = $Ctx.DatabaseFilter } -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                $worst = 0
                foreach ($r in $dt.Rows) { if ([int]$r.vlf_count -gt $worst) { $worst = [int]$r.vlf_count } }
                $extra = ''
                if ($worst -gt 1000) { $extra = ' Counts above 1000 measurably slow crash recovery and restores - schedule a log rebuild (shrink + regrow in sensible increments) in a maintenance window.' }
                New-AuditFinding -CheckId 'VLF' -CheckName 'Log file VLF count' -Severity 'Warning' -FixPriority 65 -Evidence (ConvertTo-AuditEvidence -Table $dt) -Message ('{0} database(s) have more than 300 virtual log files (worst: {1}).{2}' -f $dt.Rows.Count, $worst, $extra)
            }
        }

        [pscustomobject]@{
            Id = 'S1'; Name = 'sa login status'; Domain = 'Security'; Severity = 'Warning'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = ''
            ActionCode = ''; ActionTier = ''
            FixPriority = 24
            WhyItMatters = 'The sa login is the first thing every attacker and every scanner tries. Best practice: disable it (or at minimum rename it) and use named sysadmin logins instead.'
            NaReason = 'Azure SQL Database uses a different administrative login model - n/a.'
            PassText = 'The built-in sa login is disabled.'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['S1'] -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                $r = $dt.Rows[0]
                if ([bool]$r.is_disabled) { return }
                $loginName = [string]$r.name
                if ($loginName -eq 'sa') {
                    New-AuditFinding -CheckId 'S1' -CheckName 'sa login status' -Severity 'Warning' -FixPriority 24 -Evidence @([pscustomobject]@{ Login = $loginName; Enabled = $true }) -Message 'The sa login is ENABLED and still named sa - the single most-attacked account name in SQL Server. Disable it (or rename it) and use named sysadmin logins.'
                }
                else {
                    New-AuditFinding -CheckId 'S1' -CheckName 'sa login status' -Severity 'Info' -FixPriority 24 -Evidence @([pscustomobject]@{ Login = $loginName; Enabled = $true }) -Message ('The built-in sa login is enabled but has been renamed (to [{0}]) - better than the default, though disabling it entirely is safer still.' -f $loginName)
                }
            }
        }

        [pscustomobject]@{
            Id = 'S2'; Name = 'Authentication mode'; Domain = 'Security'; Severity = 'Info'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = ''
            ActionCode = ''; ActionTier = ''
            FixPriority = 80
            WhyItMatters = 'Mixed-mode authentication is legitimate and often required, but every SQL login is a password to brute-force. Worth confirming it is intentional and that SQL login passwords have real policies.'
            NaReason = 'Azure SQL Database manages authentication differently - n/a.'
            PassText = 'Windows-only authentication is in force.'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['S2'] -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                if ([int]$dt.Rows[0].integrated_only -eq 1) { return }
                New-AuditFinding -CheckId 'S2' -CheckName 'Authentication mode' -Severity 'Info' -FixPriority 80 -Message 'Mixed-mode (SQL + Windows) authentication is enabled. Legitimate in many estates - just confirm it is intentional and that SQL logins enforce password policy.'
            }
        }

        [pscustomobject]@{
            Id = 'S3'; Name = 'sysadmin membership'; Domain = 'Security'; Severity = 'Warning'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = ''
            ActionCode = ''; ActionTier = ''
            FixPriority = 26
            WhyItMatters = 'Every sysadmin member can do anything, including deleting backups and reading every row of every database. More than a handful usually means rights were granted to make an error go away and never revoked.'
            NaReason = 'Azure SQL Database uses a different role model - n/a.'
            PassText = 'sysadmin membership is small (5 or fewer members).'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['S3'] -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                $total = [int]$dt.Rows[0].sysadmin_total
                if ($total -le 5) { return }
                New-AuditFinding -CheckId 'S3' -CheckName 'sysadmin membership' -Severity 'Warning' -FixPriority 26 -Evidence (ConvertTo-AuditEvidence -Table $dt) -Message ('{0} principals hold sysadmin - review whether each still needs unrestricted control of this instance.' -f $total)
            }
        }

        [pscustomobject]@{
            Id = 'S4'; Name = 'Orphaned database users'; Domain = 'Security'; Severity = 'Info'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = ''
            ActionCode = ''; ActionTier = ''
            FixPriority = 82
            WhyItMatters = 'Orphaned users are leftovers from restores between servers. They clutter security reviews and occasionally mask real access problems.'
            NaReason = 'Azure SQL Database favours contained users - server-login orphan checks do not apply.'
            PassText = 'No orphaned SQL users found in the audited databases.'
            Run = {
                param($Ctx)
                $orphans = @()
                foreach ($db in $Ctx.Databases) {
                    try {
                        $dt = Invoke-AuditDbQuery -Connection $Ctx.Connection -DatabaseName $db -Sql $Ctx.Sql['S4'] -Direct:$Ctx.IsAzureDb -TimeoutSec $Ctx.QueryTimeoutSec
                        foreach ($r in $dt.Rows) { $orphans += [pscustomobject]@{ Database = $db; User = [string]$r.user_name } }
                    }
                    catch {
                        $Ctx.Notes.Add(('S4: could not check users in database [{0}]: {1}' -f $db, $_.Exception.Message))
                    }
                }
                if ($orphans.Count -eq 0) { return }
                New-AuditFinding -CheckId 'S4' -CheckName 'Orphaned database users' -Severity 'Info' -FixPriority 82 -Evidence @($orphans | Select-Object -First 20) -Message ('{0} orphaned SQL user(s) (database user without a matching server login) across the audited databases - typically restore leftovers worth cleaning up.' -f $orphans.Count)
            }
        }

        [pscustomobject]@{
            Id = 'S5'; Name = 'Transparent data encryption'; Domain = 'Security'; Severity = 'Info'
            Platforms = @('Box', 'MI', 'AzureDb'); MinVersion = 0; Mode = 'Static'; CanonRef = ''
            ActionCode = ''; ActionTier = ''
            FixPriority = 84
            WhyItMatters = 'Without at-rest encryption, anyone with the data files or backup files has the data. Whether that matters depends on your data and your compliance obligations - this is a prompt, not a verdict.'
            NaReason = ''
            PassText = 'All user databases are encrypted at rest (TDE).'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['S5'] -Parameters @{ db = $Ctx.DatabaseFilter } -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                New-AuditFinding -CheckId 'S5' -CheckName 'Transparent data encryption' -Severity 'Info' -FixPriority 84 -Evidence (ConvertTo-AuditEvidence -Table $dt) -Message ('{0} user database(s) are not encrypted at rest. Consider whether at-rest encryption is required for this data (compliance, laptops/edge hardware, backup handling).' -f $dt.Rows.Count)
            }
        }

        [pscustomobject]@{
            Id = 'S6'; Name = 'Backup encryption'; Domain = 'Security'; Severity = 'Info'
            Platforms = @('Box', 'MI'); MinVersion = 12; Mode = 'Static'; CanonRef = ''
            ActionCode = ''; ActionTier = ''
            FixPriority = 86
            WhyItMatters = 'Backup files travel: to shares, to tape, to cloud storage. An unencrypted backup is a full copy of your database that anyone holding the file can restore.'
            NaReason = 'Azure SQL Database backups are managed and encrypted by the platform - n/a.'
            PassText = 'Recent full backups are encrypted.'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['S6'] -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                $total = [int]$dt.Rows[0].unencrypted_total
                New-AuditFinding -CheckId 'S6' -CheckName 'Backup encryption' -Severity 'Info' -FixPriority 86 -Evidence (ConvertTo-AuditEvidence -Table $dt) -Message ('{0} full backup(s) in the last 7 days were written unencrypted. If backup files leave this server, consider backup encryption or an encrypted backup target.' -f $total)
            }
        }

        [pscustomobject]@{
            Id = 'S7'; Name = 'xp_cmdshell'; Domain = 'Security'; Severity = 'Warning'
            Platforms = @('Box', 'MI'); MinVersion = 0; Mode = 'Static'; CanonRef = ''
            ActionCode = ''; ActionTier = ''
            FixPriority = 18
            WhyItMatters = 'xp_cmdshell lets anyone who can call it run operating-system commands as the SQL Server service account. If it is on without a documented reason, it is attack surface.'
            NaReason = 'xp_cmdshell does not exist on Azure SQL Database - n/a.'
            PassText = 'xp_cmdshell is disabled.'
            Run = {
                param($Ctx)
                $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['S7'] -TimeoutSec $Ctx.QueryTimeoutSec
                if ($dt.Rows.Count -eq 0) { return }
                if ([int]$dt.Rows[0].value_in_use -ne 1) { return }
                New-AuditFinding -CheckId 'S7' -CheckName 'xp_cmdshell' -Severity 'Warning' -FixPriority 18 -Message 'xp_cmdshell is ENABLED. It allows OS command execution under the service account - disable it unless a documented process depends on it.'
            }
        }

        [pscustomobject]@{
            Id = 'J1'; Name = 'Stale statistics (advisory)'; Domain = 'Statistics'; Severity = 'Info'
            Platforms = @('Box', 'MI', 'AzureDb'); MinVersion = 11; Mode = 'Static'; CanonRef = 'J1'
            ActionCode = 'update_statistics'; ActionTier = $safeAuto
            FixPriority = 70
            WhyItMatters = 'Statistics with heavy churn feed the optimizer bad row estimates, which become bad plans. This static snapshot (>20% modified rows on 10k+ row tables) is advisory - aDBA baselines statistics churn per instance after install (~14 days) and only then judges it properly.'
            NaReason = ''
            PassText = 'No statistics with heavy churn found (static advisory scan).'
            Run = {
                param($Ctx)
                $stale = @()
                foreach ($db in $Ctx.Databases) {
                    try {
                        if ($Ctx.IsAzureDb) {
                            $sql = $Ctx.Sql['J1'].Replace('{DB}.', '')
                        }
                        else {
                            $qdb = '[' + ($db -replace '\]', ']]') + ']'
                            $sql = $Ctx.Sql['J1'].Replace('{DB}', $qdb)
                        }
                        $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $sql -TimeoutSec $Ctx.QueryTimeoutSec
                        foreach ($r in $dt.Rows) {
                            $stale += [pscustomobject]@{ Database = $db; TableName = [string]$r.table_name; Statistic = [string]$r.stat_name; RowCount = $r.row_count; Modifications = $r.modifications; ModPct = $r.mod_pct }
                        }
                    }
                    catch {
                        $Ctx.Notes.Add(('J1: could not read statistics metadata in database [{0}]: {1}' -f $db, $_.Exception.Message))
                    }
                }
                if ($stale.Count -eq 0) { return }
                New-AuditFinding -CheckId 'J1' -CheckName 'Stale statistics (advisory)' -Severity 'Info' -FixPriority 70 -Evidence @($stale | Select-Object -First 20) -Message ('{0} statistic(s) have churned more than 20% of their rows since last refresh (advisory - this is an adaptive check that aDBA baselines properly after install, ~14 days).' -f $stale.Count)
            }
        }

        [pscustomobject]@{
            Id = 'J2'; Name = 'Index fragmentation (advisory)'; Domain = 'Indexes'; Severity = 'Info'
            Platforms = @('Box', 'MI', 'AzureDb'); MinVersion = 0; Mode = 'Static'; CanonRef = 'J2'
            ActionCode = 'index_rebuild'; ActionTier = $approval
            FixPriority = 75
            WhyItMatters = 'Heavy fragmentation on large indexes wastes space and I/O. The classic >30% advisory literal is used here; whether it actually hurts depends on your workload - aDBA baselines fragmentation impact per instance after install. This is the one potentially expensive scan, so it runs last inside a strict time budget.'
            NaReason = ''
            PassText = 'No large index over 30% fragmented (LIMITED scan, advisory).'
            Run = {
                param($Ctx)
                $frag = @(); $skipped = @()
                foreach ($db in $Ctx.Databases) {
                    if ($Ctx.Stopwatch.Elapsed.TotalSeconds -gt 45) { $skipped += $db; continue }
                    try {
                        $dt = Invoke-AuditQuery -Connection $Ctx.Connection -Sql $Ctx.Sql['J2'] -Parameters @{ db = $db } -TimeoutSec $Ctx.LongQueryTimeoutSec
                        foreach ($r in $dt.Rows) {
                            $frag += [pscustomobject]@{ Database = $db; ObjectName = [string]$r.object_name; IndexId = $r.index_id; FragPct = $r.frag_pct; PageCount = $r.page_count; DbAffectedTotal = $r.affected_total }
                        }
                    }
                    catch {
                        $Ctx.Notes.Add(('J2: could not scan fragmentation in database [{0}]: {1}' -f $db, $_.Exception.Message))
                    }
                }
                if ($skipped.Count -gt 0) {
                    $Ctx.Notes.Add(('J2: fragmentation scan skipped for {0} database(s) to stay inside the 60s audit budget - fragmentation is advisory; aDBA''s installed collectors baseline it properly. Re-run with -Database <name> to scan a specific database.' -f $skipped.Count))
                }
                if ($frag.Count -eq 0) { return }
                New-AuditFinding -CheckId 'J2' -CheckName 'Index fragmentation (advisory)' -Severity 'Info' -FixPriority 75 -Evidence @($frag | Select-Object -First 20) -Message ('{0} large index(es) (1000+ pages) are over 30% fragmented (LIMITED scan, advisory - aDBA baselines real impact per instance after install).' -f $frag.Count)
            }
        }

        # -- Adaptive checks: listed for honesty, not run. They need a learned
        #    per-instance baseline that only exists after aDBA is installed. -----
        [pscustomobject]@{
            Id = 'D3'; Name = 'tempdb pressure'; Domain = 'Space'; Severity = 'Warning'
            Platforms = @(); MinVersion = 0; Mode = 'Adaptive'; CanonRef = 'D3'
            ActionCode = ''; ActionTier = ''; FixPriority = 99
            WhyItMatters = 'Needs a learned per-instance baseline of normal tempdb usage.'
            NaReason = ''; PassText = ''; Run = $null
        }
        [pscustomobject]@{
            Id = 'E1'; Name = 'Wait-stat regression'; Domain = 'Performance'; Severity = 'Warning'
            Platforms = @(); MinVersion = 0; Mode = 'Adaptive'; CanonRef = 'E1'
            ActionCode = ''; ActionTier = ''; FixPriority = 99
            WhyItMatters = 'Wait totals mean nothing without this instance''s baseline to compare against.'
            NaReason = ''; PassText = ''; Run = $null
        }
        [pscustomobject]@{
            Id = 'E2'; Name = 'Plan regression'; Domain = 'Performance'; Severity = 'Warning'
            Platforms = @(); MinVersion = 0; Mode = 'Adaptive'; CanonRef = 'E2'
            ActionCode = 'clear_single_plan'; ActionTier = 'SAFE_AUTO within maintenance windows'; FixPriority = 99
            WhyItMatters = 'A regressed plan is only visible against a history of the same query running well.'
            NaReason = ''; PassText = ''; Run = $null
        }
        [pscustomobject]@{
            Id = 'F2'; Name = 'Deadlock rate'; Domain = 'Blocking'; Severity = 'Warning'
            Platforms = @(); MinVersion = 0; Mode = 'Adaptive'; CanonRef = 'F2'
            ActionCode = ''; ActionTier = ''; FixPriority = 99
            WhyItMatters = 'One deadlock a week may be normal here; the same rate elsewhere is a fire. Baseline required.'
            NaReason = ''; PassText = ''; Run = $null
        }
        [pscustomobject]@{
            Id = 'G2'; Name = 'Long-running / hung jobs'; Domain = 'Jobs'; Severity = 'Warning'
            Platforms = @(); MinVersion = 0; Mode = 'Adaptive'; CanonRef = 'G2'
            ActionCode = ''; ActionTier = ''; FixPriority = 99
            WhyItMatters = 'A job is only "hung" relative to how long it normally takes on this instance.'
            NaReason = ''; PassText = ''; Run = $null
        }
    )

    return $catalog
}

# ===========================================================================
# Scoring
# ===========================================================================
function Get-AuditScore {
    [CmdletBinding()]
    param([object[]]$Findings)
    $counts = @{ Emergency = 0; Critical = 0; Warning = 0; Info = 0 }
    foreach ($f in @($Findings)) {
        if ($counts.ContainsKey($f.Severity)) { $counts[$f.Severity] = $counts[$f.Severity] + 1 }
    }
    $deduct = [Math]::Min(30, $counts['Emergency'] * 30) +
              [Math]::Min(40, $counts['Critical'] * 12) +
              [Math]::Min(25, $counts['Warning'] * 4) +
              [Math]::Min(5, $counts['Info'] * 1)
    $scoreValue = [Math]::Max(0, 100 - $deduct)
    if ($scoreValue -ge 90) { $grade = 'A' }
    elseif ($scoreValue -ge 75) { $grade = 'B' }
    elseif ($scoreValue -ge 60) { $grade = 'C' }
    elseif ($scoreValue -ge 40) { $grade = 'D' }
    else { $grade = 'F' }
    return [pscustomobject]@{ Score = $scoreValue; Grade = $grade; Counts = $counts }
}

function Get-AuditAdbaHandling {
    <# Detection-only messaging (safety default): remediation is always described
       as opt-in. Never word this as "aDBA will automatically ...". #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Check)
    $base = 'aDBA detects this out of the box'
    if ($Check.CanonRef) { $base += (' (canon check {0}, static detection tier)' -f $Check.CanonRef) }
    $base += '.'
    if ($Check.Id -eq 'C2') {
        return ($base + ' Corruption is never auto-repaired - it always pages a human. The repair_corruption workflow requires explicit human approval at every step.')
    }
    if ($Check.ActionCode) {
        return ($base + (' The ''{0}'' remediation is available as {1} once you enable remediation - detection-only is the default posture.' -f $Check.ActionCode, $Check.ActionTier))
    }
    return ($base + ' aDBA alerts and surfaces guidance to a human for this one; there is no automated action.')
}

# ===========================================================================
# Console output
# ===========================================================================
function Write-AuditConsole {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$Report,
        [Parameter(Mandatory = $true)][hashtable]$CatalogById,
        [Parameter(Mandatory = $true)][hashtable]$Brand
    )

    $sevColor = @{ Emergency = 'Magenta'; Critical = 'Red'; Warning = 'Yellow'; Info = 'Gray' }
    $gradeColor = @{ A = 'Green'; B = 'Green'; C = 'Yellow'; D = 'Red'; F = 'Red' }

    Write-Host ''
    Write-Host ('=' * 76) -ForegroundColor Cyan
    Write-Host ('  {0} - instant audit v{1}' -f $Brand.ProductName, $Report.ScriptVersion) -ForegroundColor Cyan
    Write-Host ('=' * 76) -ForegroundColor Cyan
    Write-Host ('  Instance : {0}  ({1} {2}, {3})' -f $Report.SqlInstance, $Report.Platform.Edition, $Report.Platform.ProductVersion, $Report.Platform.PlatformName)
    Write-Host ('  Auth     : {0}' -f $Report.AuthMode)
    Write-Host ('  Scope    : {0} of {1} user database(s) audited' -f $Report.AuditedDbCount, $Report.TotalUserDbCount)
    Write-Host ('  When     : {0}  (took {1}s)' -f $Report.GeneratedAt.ToString('yyyy-MM-dd HH:mm:ss'), [Math]::Round($Report.DurationSeconds, 1))
    Write-Host ''

    foreach ($sev in @('Emergency', 'Critical', 'Warning', 'Info')) {
        $group = @($Report.Findings | Where-Object { $_.Severity -eq $sev })
        if ($group.Count -eq 0) { continue }
        Write-Host ('  {0} ({1})' -f $sev.ToUpper(), $group.Count) -ForegroundColor $sevColor[$sev]
        foreach ($f in $group) {
            Write-Host ('    [{0}] {1}' -f $f.CheckId, $f.Message) -ForegroundColor $sevColor[$sev]
        }
        Write-Host ''
    }

    if ($Report.PassChecks.Count -gt 0) {
        Write-Host ('  PASSED ({0}): {1}' -f $Report.PassChecks.Count, (($Report.PassChecks | ForEach-Object { $_.Id }) -join ', ')) -ForegroundColor Green
    }
    if ($Report.NaChecks.Count -gt 0) {
        Write-Host ('  N/A on this platform ({0}): {1}' -f $Report.NaChecks.Count, (($Report.NaChecks | ForEach-Object { $_.Id }) -join ', ')) -ForegroundColor DarkGray
    }
    foreach ($note in $Report.Notes) {
        Write-Host ('  NOTE: {0}' -f $note) -ForegroundColor DarkGray
    }
    Write-Host ''

    $sc = $Report.ScoreInfo
    Write-Host ('  HEALTH SCORE: {0}/100 ({1})' -f $sc.Score, $sc.Grade) -ForegroundColor $gradeColor[$sc.Grade]
    Write-Host ('  Findings: {0} emergency, {1} critical, {2} warning, {3} info' -f $sc.Counts['Emergency'], $sc.Counts['Critical'], $sc.Counts['Warning'], $sc.Counts['Info'])
    Write-Host ''

    if ($Report.Top5.Count -gt 0) {
        Write-Host '  FIX FIRST:' -ForegroundColor White
        $n = 0
        foreach ($f in $Report.Top5) {
            $n++
            $color = 'Gray'
            if ($sevColor.ContainsKey($f.Severity)) { $color = $sevColor[$f.Severity] }
            Write-Host ('    {0}. [{1}] {2}' -f $n, $f.CheckId, $f.Message) -ForegroundColor $color
        }
        Write-Host ''
    }

    Write-Host ('  {0}' -f $Report.AdaptiveTeaser) -ForegroundColor DarkCyan
    Write-Host ''
    Write-Host ('  Install aDBA to monitor and fix this continuously - {0}' -f $Brand.QuickStartUrl) -ForegroundColor Cyan
    if ([string]::IsNullOrWhiteSpace([string]$Brand.ConsultUrl)) { $consult = $Brand.ConsultEmail } else { $consult = $Brand.ConsultUrl }
    Write-Host ('  Get a professional review of this audit - {0}' -f $consult) -ForegroundColor Cyan
    Write-Host ''

    # Keep the catalog handle warm for callers that want per-check context on the console.
    Write-Verbose ('Console summary rendered for {0} catalog checks.' -f $CatalogById.Count)
}

# ===========================================================================
# HTML report (self-contained: inline CSS, zero JavaScript, zero external assets)
# ===========================================================================
function Get-AuditHtmlText {
    [CmdletBinding()]
    param([object]$Value)
    if ($null -eq $Value) { return '' }
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function Get-AuditEvidenceHtml {
    [CmdletBinding()]
    param([object[]]$Evidence)
    $rows = @($Evidence | Where-Object { $null -ne $_ })
    if ($rows.Count -eq 0) { return '' }
    $cols = @($rows[0].PSObject.Properties | ForEach-Object { $_.Name })
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append('<details><summary>Evidence (' + $rows.Count + ' row(s))</summary><div class="tbl"><table><tr>')
    foreach ($c in $cols) { [void]$sb.Append('<th>' + (Get-AuditHtmlText -Value $c) + '</th>') }
    [void]$sb.Append('</tr>')
    foreach ($row in $rows) {
        [void]$sb.Append('<tr>')
        foreach ($c in $cols) { [void]$sb.Append('<td>' + (Get-AuditHtmlText -Value $row.$c) + '</td>') }
        [void]$sb.Append('</tr>')
    }
    [void]$sb.Append('</table></div></details>')
    return $sb.ToString()
}

function ConvertTo-AuditHtml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$Report,
        [Parameter(Mandatory = $true)][hashtable]$CatalogById,
        [Parameter(Mandatory = $true)][hashtable]$Brand
    )

    $css = @'
body { font-family: "Segoe UI", Arial, sans-serif; margin: 0; background: #f4f6f8; color: #222; }
.wrap { max-width: 960px; margin: 0 auto; padding: 24px 16px 48px 16px; }
.card { background: #fff; border-radius: 8px; box-shadow: 0 1px 3px rgba(0,0,0,0.12); padding: 20px 24px; margin-bottom: 20px; }
h1 { font-size: 22px; margin: 0 0 4px 0; }
h2 { font-size: 17px; margin: 26px 0 10px 0; border-bottom: 1px solid #ddd; padding-bottom: 4px; }
h3 { font-size: 15px; margin: 0 0 6px 0; }
.meta { color: #555; font-size: 13px; }
.meta td { padding: 2px 14px 2px 0; }
.scorebox { display: flex; align-items: center; gap: 24px; }
.scorenum { font-size: 56px; font-weight: 700; line-height: 1; }
.grade-A, .grade-B { color: #2e7d32; }
.grade-C { color: #b7791f; }
.grade-D, .grade-F { color: #c0392b; }
.sevstrip { font-size: 14px; margin-top: 8px; }
.sevstrip span { margin-right: 16px; font-weight: 600; }
.finding { border-left: 6px solid #999; background: #fff; border-radius: 6px; box-shadow: 0 1px 2px rgba(0,0,0,0.10); padding: 14px 18px; margin-bottom: 14px; }
.sev-Emergency { border-left-color: #8e24aa; }
.sev-Critical { border-left-color: #c0392b; }
.sev-Warning { border-left-color: #b7791f; }
.sev-Info { border-left-color: #607d8b; }
.sevtag { display: inline-block; font-size: 11px; font-weight: 700; padding: 2px 8px; border-radius: 10px; color: #fff; vertical-align: middle; margin-right: 8px; }
.tag-Emergency { background: #8e24aa; }
.tag-Critical { background: #c0392b; }
.tag-Warning { background: #b7791f; }
.tag-Info { background: #607d8b; }
.msg { margin: 8px 0; font-size: 14px; }
.why, .adba { font-size: 13px; color: #444; margin: 6px 0; }
.tbl { overflow-x: auto; }
table { border-collapse: collapse; font-size: 12px; margin: 8px 0; }
th, td { border: 1px solid #ddd; padding: 4px 8px; text-align: left; }
th { background: #f0f2f4; }
details { margin: 8px 0; }
summary { cursor: pointer; font-size: 13px; color: #336; }
ul.plain { margin: 6px 0; padding-left: 20px; font-size: 13px; }
.passline { color: #2e7d32; font-size: 13px; margin: 3px 0; }
.naline { color: #777; font-size: 13px; margin: 3px 0; }
.note { color: #777; font-size: 12px; margin: 3px 0; }
.cta { background: #eef4fb; border: 1px solid #cbdcf0; border-radius: 8px; padding: 16px 20px; font-size: 14px; }
.cta a { color: #1a5da8; }
.footer { color: #888; font-size: 12px; margin-top: 22px; }
.fixfirst li { margin-bottom: 6px; font-size: 14px; }
'@

    $sb = [System.Text.StringBuilder]::new()
    $enc = { param($v) Get-AuditHtmlText -Value $v }

    $instanceEnc = & $enc $Report.SqlInstance
    [void]$sb.Append('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">')
    [void]$sb.Append('<meta name="viewport" content="width=device-width, initial-scale=1">')
    [void]$sb.Append('<title>aDBA instant audit - ' + $instanceEnc + '</title>')
    [void]$sb.Append('<style>' + $css + '</style></head><body><div class="wrap">')

    # (1) Header card + score
    $sc = $Report.ScoreInfo
    [void]$sb.Append('<div class="card"><div class="scorebox">')
    [void]$sb.Append('<div><div class="scorenum grade-' + $sc.Grade + '">' + $sc.Score + '</div>')
    [void]$sb.Append('<div class="grade-' + $sc.Grade + '" style="font-weight:700;text-align:center;">grade ' + $sc.Grade + '</div></div>')
    [void]$sb.Append('<div><h1>' + (& $enc $Brand.ProductName) + ' - instant health audit</h1>')
    [void]$sb.Append('<table class="meta">')
    [void]$sb.Append('<tr><td>Instance</td><td>' + $instanceEnc + '</td></tr>')
    [void]$sb.Append('<tr><td>Server</td><td>' + (& $enc $Report.Platform.ServerName) + '</td></tr>')
    [void]$sb.Append('<tr><td>Version</td><td>' + (& $enc ($Report.Platform.Edition + ' ' + $Report.Platform.ProductVersion + ' ' + $Report.Platform.ProductLevel)) + '</td></tr>')
    [void]$sb.Append('<tr><td>Platform</td><td>' + (& $enc $Report.Platform.PlatformName) + '</td></tr>')
    if ($Report.Platform.CpuCount -gt 0) {
        [void]$sb.Append('<tr><td>CPUs</td><td>' + $Report.Platform.CpuCount + '</td></tr>')
    }
    if ($null -ne $Report.Platform.MaxMemoryMB) {
        [void]$sb.Append('<tr><td>Max memory</td><td>' + $Report.Platform.MaxMemoryMB + ' MB</td></tr>')
    }
    [void]$sb.Append('<tr><td>Collation</td><td>' + (& $enc $Report.Platform.Collation) + '</td></tr>')
    [void]$sb.Append('<tr><td>Authentication</td><td>' + (& $enc $Report.AuthMode) + '</td></tr>')
    [void]$sb.Append('<tr><td>Databases</td><td>' + $Report.AuditedDbCount + ' of ' + $Report.TotalUserDbCount + ' user database(s) audited</td></tr>')
    [void]$sb.Append('<tr><td>Generated</td><td>' + $Report.GeneratedAt.ToString('yyyy-MM-dd HH:mm:ss') + ' (took ' + [Math]::Round($Report.DurationSeconds, 1) + 's)</td></tr>')
    [void]$sb.Append('</table></div></div>')

    # (2) severity summary strip
    [void]$sb.Append('<div class="sevstrip">')
    [void]$sb.Append('<span style="color:#8e24aa;">Emergency: ' + $sc.Counts['Emergency'] + '</span>')
    [void]$sb.Append('<span style="color:#c0392b;">Critical: ' + $sc.Counts['Critical'] + '</span>')
    [void]$sb.Append('<span style="color:#b7791f;">Warning: ' + $sc.Counts['Warning'] + '</span>')
    [void]$sb.Append('<span style="color:#607d8b;">Info: ' + $sc.Counts['Info'] + '</span>')
    [void]$sb.Append('<span style="color:#2e7d32;">Passed: ' + $Report.PassChecks.Count + '</span>')
    [void]$sb.Append('</div></div>')

    # (3) Fix first
    if ($Report.Top5.Count -gt 0) {
        [void]$sb.Append('<div class="card"><h2 style="margin-top:0;">Fix these first</h2><ol class="fixfirst">')
        foreach ($f in $Report.Top5) {
            [void]$sb.Append('<li><span class="sevtag tag-' + $f.Severity + '">' + $f.Severity + '</span><strong>[' + (& $enc $f.CheckId) + ']</strong> ' + (& $enc $f.Message) + '</li>')
        }
        [void]$sb.Append('</ol></div>')
    }

    # (4) Findings by severity
    foreach ($sev in @('Emergency', 'Critical', 'Warning', 'Info')) {
        $group = @($Report.Findings | Where-Object { $_.Severity -eq $sev })
        if ($group.Count -eq 0) { continue }
        [void]$sb.Append('<h2>' + $sev + ' (' + $group.Count + ')</h2>')
        foreach ($f in $group) {
            [void]$sb.Append('<div class="finding sev-' + $f.Severity + '">')
            [void]$sb.Append('<h3><span class="sevtag tag-' + $f.Severity + '">' + $f.Severity + '</span>[' + (& $enc $f.CheckId) + '] ' + (& $enc $f.CheckName) + '</h3>')
            [void]$sb.Append('<p class="msg">' + (& $enc $f.Message) + '</p>')
            [void]$sb.Append((Get-AuditEvidenceHtml -Evidence $f.Evidence))
            $check = $null
            if ($CatalogById.ContainsKey($f.CheckId)) { $check = $CatalogById[$f.CheckId] }
            if ($null -ne $check -and -not $f.IsCheckError) {
                [void]$sb.Append('<p class="why"><strong>Why it matters:</strong> ' + (& $enc $check.WhyItMatters) + '</p>')
                $handling = Get-AuditAdbaHandling -Check $check
                $link = ([string]$Brand.CanonBaseUrl).TrimEnd('/') + '/' + $f.CheckId
                [void]$sb.Append('<p class="adba"><strong>How aDBA handles it:</strong> ' + (& $enc $handling) + ' <a href="' + (& $enc $link) + '">More on this check</a></p>')
            }
            [void]$sb.Append('</div>')
        }
    }

    # (5) Passed checks
    [void]$sb.Append('<h2>Checks that passed (' + $Report.PassChecks.Count + ')</h2><div class="card">')
    if ($Report.PassChecks.Count -eq 0) {
        [void]$sb.Append('<p class="naline">No checks passed cleanly on this run.</p>')
    }
    foreach ($c in $Report.PassChecks) {
        [void]$sb.Append('<p class="passline">[' + (& $enc $c.Id) + '] ' + (& $enc $c.Name) + ' - ' + (& $enc $c.PassText) + '</p>')
    }
    [void]$sb.Append('</div>')

    # (6) n/a on this platform
    if ($Report.NaChecks.Count -gt 0) {
        [void]$sb.Append('<h2>Not applicable on this platform (' + $Report.NaChecks.Count + ')</h2><div class="card">')
        foreach ($c in $Report.NaChecks) {
            [void]$sb.Append('<p class="naline">[' + (& $enc $c.Id) + '] ' + (& $enc $c.Name) + ' - ' + (& $enc $c.Reason) + '</p>')
        }
        [void]$sb.Append('</div>')
    }

    # (6b) Notes / skipped work
    if ($Report.Notes.Count -gt 0) {
        [void]$sb.Append('<h2>Notes</h2><div class="card">')
        foreach ($note in $Report.Notes) {
            [void]$sb.Append('<p class="note">' + (& $enc $note) + '</p>')
        }
        [void]$sb.Append('</div>')
    }

    # (7) adaptive teaser
    [void]$sb.Append('<h2>What this one-shot audit cannot see</h2><div class="card"><p style="font-size:14px;">' + (& $enc $Report.AdaptiveTeaser) + '</p></div>')

    # (8) CTA footer
    [void]$sb.Append('<div class="cta">')
    [void]$sb.Append('<p><strong>Install aDBA to monitor and fix this continuously.</strong> Detection-only is the default posture - remediation stays opt-in. <a href="' + (& $enc $Brand.QuickStartUrl) + '">Quick start</a></p>')
    if ([string]::IsNullOrWhiteSpace([string]$Brand.ConsultUrl)) {
        $consultHref = 'mailto:' + $Brand.ConsultEmail
        $consultText = $Brand.ConsultEmail
    }
    else {
        $consultHref = [string]$Brand.ConsultUrl
        $consultText = [string]$Brand.ConsultUrl
    }
    [void]$sb.Append('<p><strong>Want a second pair of eyes?</strong> Get a professional review of this audit - <a href="' + (& $enc $consultHref) + '">' + (& $enc $consultText) + '</a></p>')
    [void]$sb.Append('</div>')

    [void]$sb.Append('<p class="footer">Generated by ' + (& $enc $Brand.ProductName) + ' instant audit v' + (& $enc $Report.ScriptVersion) + '. Strictly read-only; no data left this machine. Already running Ola Hallengren / First Responder Kit? Keep them - aDBA complements both.</p>')
    [void]$sb.Append('</div></body></html>')
    return $sb.ToString()
}

# ===========================================================================
# MAIN
# ===========================================================================
$catalog = Get-AuditCheckCatalog
$catalogById = @{}
foreach ($c in $catalog) { $catalogById[$c.Id] = $c }

$adaptiveTeaser = '7 more adaptive checks (tempdb pressure, wait regression, plan regression, deadlock rate, hung jobs, per-DB space and stats baselines) activate after install as aDBA learns this instance''s baseline (~14 days). Static one-shot tools cannot see these at all.'

# ----- -ListChecks / -WhatIf: print the catalog and exit. NO connection. -----
if ($ListChecks -or -not $PSCmdlet.ShouldProcess($SqlInstance, 'Run read-only audit')) {
    Write-Host ''
    Write-Host ('aDBA instant audit v{0} - check catalog ({1} checks). No connection was opened.' -f $script:AuditVersion, $catalog.Count) -ForegroundColor Cyan
    Write-Host ''
    foreach ($c in $catalog) {
        if ($c.Mode -eq 'Adaptive') {
            $runsOn = 'after install (adaptive)'
        }
        elseif ($c.Platforms.Count -ge 3) {
            $runsOn = 'all platforms'
        }
        else {
            $runsOn = ($c.Platforms -join ', ')
        }
        if ($c.ActionCode) { $adbaAction = ('{0} ({1})' -f $c.ActionCode, $c.ActionTier) } else { $adbaAction = 'detect + alert only' }
        $entry = [pscustomobject]@{
            Id       = $c.Id
            Name     = $c.Name
            Domain   = $c.Domain
            Severity = $c.Severity
            RunsOn   = $runsOn
            CanonRef = $c.CanonRef
            Action   = $adbaAction
        }
        $displaySet = New-Object System.Management.Automation.PSPropertySet('DefaultDisplayPropertySet', [string[]]@('Id', 'Name', 'Severity', 'RunsOn'))
        Add-Member -InputObject $entry -MemberType MemberSet -Name PSStandardMembers -Value ([System.Management.Automation.PSMemberInfo[]]@($displaySet))
        $entry
    }
    exit 0
}

$exitCode = 0
$conn = $null
try {
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $sqlMap = Get-AuditSql

    # ----- Connect (single connection for the whole audit) --------------------
    # Connection plumbing is shared with the rest of the aDBA tooling via
    # scripts/aDBASql.psm1 when this script runs from a repo checkout. When it
    # travels alone (one curl'd file - the whole point of the instant audit) it
    # falls back to the equivalent built-in code below; behaviour is identical.
    if ($Database) { $initialDb = $Database } else { $initialDb = 'master' }
    $useSharedModule = $false
    if ($PSScriptRoot) {
        $sharedModulePath = Join-Path -Path $PSScriptRoot -ChildPath 'aDBASql.psm1'
        if (Test-Path -LiteralPath $sharedModulePath) {
            try {
                Import-Module -Name $sharedModulePath -Force
                $useSharedModule = $true
            }
            catch {
                Write-Verbose ('Shared module aDBASql.psm1 could not be loaded ({0}); using the built-in connection code.' -f $_.Exception.Message)
            }
        }
    }
    # The connection is encrypted and the server's certificate is checked, except on this
    # machine or with -TrustServerCertificate. Same rule as Get-aDBAConnectionSecurity in
    # aDBASql.psm1, repeated here because this script can travel alone.
    $serverName = ((($SqlInstance.Trim() -replace '^(?i)(tcp|lpc|np|admin):', '') -split '[\\,]')[0]).Trim()
    $isLocal = $SqlInstance -match '^(?i)\(localdb\)' -or
        $serverName -in @('.', '(local)', 'localhost', '127.0.0.1', '::1', [Environment]::MachineName, [System.Net.Dns]::GetHostName())
    $security = "Encrypt=True;TrustServerCertificate=$([bool]($TrustServerCertificate -or $isLocal))"
    $useSqlAuth = ($SqlCredential -and $SqlCredential -ne [System.Management.Automation.PSCredential]::Empty)
    try {
        if ($useSqlAuth) {
            # SQL auth always uses this path: the password reaches the driver as a
            # SqlCredential OBJECT and never appears in the connection string (the
            # shared builder embeds it in the string, which this audit avoids).
            $connStr = "Server=$SqlInstance;Database=$initialDb;Application Name=aDBA-Audit;$security;Connect Timeout=15"
            $securePw = $SqlCredential.Password.Copy()
            $securePw.MakeReadOnly()
            $driverCred = [System.Data.SqlClient.SqlCredential]::new($SqlCredential.UserName, $securePw)
            $conn = [System.Data.SqlClient.SqlConnection]::new($connStr, $driverCred)
            $authMode = ('SQL authentication (login: {0})' -f $SqlCredential.UserName)
        }
        else {
            $connStr = "Server=$SqlInstance;Database=$initialDb;Application Name=aDBA-Audit;$security;Connect Timeout=15;Integrated Security=SSPI"
            $conn = [System.Data.SqlClient.SqlConnection]::new($connStr)
            $authMode = ('Windows integrated ({0}\{1})' -f $env:USERDOMAIN, $env:USERNAME)
        }
        $conn.Open()

        # Session prelude: never block anyone, never wait on a lock for more than 5s.
        $preludeCmd = $conn.CreateCommand()
        try {
            $preludeCmd.CommandText = $sqlMap['Prelude']
            [void]$preludeCmd.ExecuteNonQuery()
        }
        finally { $preludeCmd.Dispose() }
    }
    catch {
        $reason = $_.Exception.Message
        # Classify the failure. The shared module's classifier (walks to the
        # SqlException and switches on the error number) beats regex matching;
        # standalone we fall back to matching the message text.
        if ($useSharedModule) {
            $failureKind = Get-aDBASqlErrorKind -Exception $_.Exception
        }
        elseif ($_.Exception.ToString() -match 'certificate') { $failureKind = 'certificate' }
        elseif ($reason -match 'Login failed') { $failureKind = 'auth' }
        elseif ($reason -match 'Cannot open database') { $failureKind = 'database' }
        else { $failureKind = 'network' }
        Write-Host ''
        Write-Host ('Could not connect to ''{0}'': {1}' -f $SqlInstance, $reason) -ForegroundColor Red
        Write-Host ''
        Write-Host 'What to try next:' -ForegroundColor Yellow
        if ($failureKind -eq 'auth') {
            Write-Host '  * Login failed: check the username/password, that the login exists and is enabled,'
            Write-Host '    and that the instance allows SQL authentication (Mixed Mode) if you used -SqlCredential.'
            Write-Host '  * Using Windows auth? Your current Windows account may have no login on that instance;'
            Write-Host '    try -SqlCredential (Get-Credential) with a SQL login instead.'
        }
        elseif ($failureKind -eq 'database') {
            Write-Host ('  * The database ''{0}'' was not found or your login has no access to it.' -f $initialDb)
            Write-Host '    Check the -Database spelling, or omit -Database to audit the whole instance.'
        }
        elseif ($failureKind -eq 'certificate') {
            Write-Host '  * The server''s certificate could not be verified. Install a trusted certificate on the'
            Write-Host '    server, or for a test server add -TrustServerCertificate.'
        }
        else {
            Write-Host '  * Check the instance name: ''HOST'' for a default instance, ''HOST\INSTANCE'' for a named'
            Write-Host '    instance, or ''host,port'' to skip name resolution entirely.'
            Write-Host '  * Named instance? The SQL Browser service must be running on the server, and UDP 1434'
            Write-Host '    must be open - or connect with ''host,port'' to bypass Browser altogether.'
            Write-Host '  * Check the firewall allows the SQL port (default TCP 1433) and that the instance has'
            Write-Host '    TCP/IP enabled and remote connections allowed.'
        }
        Write-Host ''
        exit 2
    }

    # ----- Platform + database inventory --------------------------------------
    $platform = Get-AuditPlatform -Connection $conn -SqlMap $sqlMap
    $isAzureDb = ($platform.PlatformName -eq 'AzureDb')

    $dbListTable = Invoke-AuditQuery -Connection $conn -Sql $sqlMap['DbList']
    $allDbs = @($dbListTable.Rows | ForEach-Object { [string]$_.name })

    # NOTE: ::new(), never New-Object, for these collections. New-Object returns the
    # list PSObject-WRAPPED, and @(...) over a wrapped generic List throws
    # 'Argument types do not match' (observed on PS 5.1 and 7.5) when the report
    # object is assembled. Found by live verification; guarded by the Pester test.
    $notes = [System.Collections.Generic.List[string]]::new()
    $dbFilter = $null
    if ($Database) {
        $match = @($allDbs | Where-Object { $_ -eq $Database })
        if ($match.Count -eq 0 -and -not $isAzureDb) {
            Write-Host ''
            Write-Host ('Database ''{0}'' was not found among the ONLINE user databases on {1}.' -f $Database, $SqlInstance) -ForegroundColor Red
            Write-Host ('Available user databases: {0}' -f (Format-AuditNameList -Names $allDbs -Max 20)) -ForegroundColor Yellow
            Write-Host 'Check the spelling (or whether the database is OFFLINE), then re-run.' -ForegroundColor Yellow
            exit 2
        }
        if ($match.Count -gt 0) { $dbFilter = $match[0] } else { $dbFilter = $Database }
    }

    if ($isAzureDb) {
        if ($dbFilter) { $targetDbs = @($dbFilter) }
        else {
            $targetDbs = @()
            $notes.Add('Azure SQL Database: per-database checks need a database-scoped connection. Re-run with -Database <name> to audit a specific database; server-level checks ran against the logical server.')
        }
    }
    elseif ($dbFilter) { $targetDbs = @($dbFilter) }
    else { $targetDbs = $allDbs }

    if ($targetDbs.Count -gt 50) {
        $notes.Add(('{0} further database(s) beyond the first 50 were skipped to stay inside the time budget - re-run with -Database <name> for full coverage of a specific database.' -f ($targetDbs.Count - 50)))
        $targetDbs = @($targetDbs[0..49])
    }

    $ctx = [pscustomobject]@{
        Connection          = $conn
        Sql                 = $sqlMap
        Platform            = $platform
        Databases           = $targetDbs
        DatabaseFilter      = $dbFilter
        QueryTimeoutSec     = 30
        LongQueryTimeoutSec = 60
        Stopwatch           = $stopwatch
        Notes               = $notes
        IsAzureDb           = $isAzureDb
    }

    # ----- Run the checks ------------------------------------------------------
    # ::new(), never New-Object - see the note at $notes above.
    $findings = [System.Collections.Generic.List[object]]::new()
    $passChecks = [System.Collections.Generic.List[object]]::new()
    $naChecks = [System.Collections.Generic.List[object]]::new()

    foreach ($check in $catalog) {
        if ($check.Mode -eq 'Adaptive') { continue }
        if ($check.Platforms -notcontains $platform.PlatformName) {
            $naChecks.Add([pscustomobject]@{ Id = $check.Id; Name = $check.Name; Reason = $check.NaReason })
            continue
        }
        if ($check.MinVersion -gt 0 -and $platform.MajorVersion -gt 0 -and $platform.MajorVersion -lt $check.MinVersion -and -not $isAzureDb) {
            $naChecks.Add([pscustomobject]@{ Id = $check.Id; Name = $check.Name; Reason = ('Requires SQL Server version {0}+ (this instance is version {1}).' -f $check.MinVersion, $platform.MajorVersion) })
            continue
        }
        if ($null -eq $check.Run) {
            $passChecks.Add($check)   # A1: connecting successfully IS the check.
            continue
        }
        try {
            $out = @(& $check.Run $ctx)
            if ($out.Count -eq 0) { $passChecks.Add($check) }
            else { foreach ($f in $out) { $findings.Add($f) } }
        }
        catch {
            $findings.Add((New-AuditFinding -CheckId $check.Id -CheckName $check.Name -Severity 'Info' -FixPriority 95 -IsCheckError -Message ('Check {0} could not run: {1}. This is usually a permissions gap - grant VIEW SERVER STATE and read access to msdb for full coverage. The rest of the audit continued.' -f $check.Id, $_.Exception.Message)))
        }
    }

    # ----- Score + fix-first ---------------------------------------------------
    $scoreInfo = Get-AuditScore -Findings $findings
    $sevRank = @{ Emergency = 4; Critical = 3; Warning = 2; Info = 1 }
    $top5 = @($findings | Where-Object { -not $_.IsCheckError } |
        Sort-Object -Property @{ Expression = { $sevRank[$_.Severity] }; Descending = $true }, @{ Expression = { $_.FixPriority }; Descending = $false } |
        Select-Object -First 5)

    $stopwatch.Stop()

    $report = [pscustomobject]@{
        SqlInstance      = $SqlInstance
        AuthMode         = $authMode
        Platform         = $platform
        ScoreInfo        = $scoreInfo
        Findings         = @($findings)
        Top5             = $top5
        PassChecks       = @($passChecks)
        NaChecks         = @($naChecks)
        Notes            = @($notes)
        AdaptiveTeaser   = $adaptiveTeaser
        DurationSeconds  = $stopwatch.Elapsed.TotalSeconds
        GeneratedAt      = (Get-Date)
        ScriptVersion    = $script:AuditVersion
        TotalUserDbCount = $allDbs.Count
        AuditedDbCount   = $targetDbs.Count
    }

    # ----- Output --------------------------------------------------------------
    Write-AuditConsole -Report $report -CatalogById $catalogById -Brand $BrandLinks

    $reportPath = ''
    if (-not $NoHtml) {
        if (-not $OutputPath) {
            $safeName = $SqlInstance -replace '[\\/:*?"<>|, ]', '-'
            $OutputPath = ('.\aDBA-Audit-{0}-{1}.html' -f $safeName, (Get-Date -Format 'yyyyMMdd-HHmm'))
        }
        if ([System.IO.Path]::IsPathRooted($OutputPath)) { $reportPath = $OutputPath }
        else { $reportPath = Join-Path -Path (Get-Location).Path -ChildPath $OutputPath }
        $html = ConvertTo-AuditHtml -Report $report -CatalogById $catalogById -Brand $BrandLinks
        [System.IO.File]::WriteAllText($reportPath, $html, [System.Text.UTF8Encoding]::new($false))
        Write-Host ('  Report written: {0}' -f $reportPath) -ForegroundColor Green
        Write-Host ''
    }

    # Result object for the pipeline (scripting/orchestration).
    [pscustomobject]@{
        SqlInstance     = $SqlInstance
        Score           = $scoreInfo.Score
        Grade           = $scoreInfo.Grade
        Findings        = @($findings)
        Skipped         = @($notes)
        DurationSeconds = [Math]::Round($report.DurationSeconds, 1)
        ReportPath      = $reportPath
    }
}
catch {
    Write-Host ''
    Write-Host ('aDBA audit failed unexpectedly: [{0}] {1}' -f $_.Exception.GetType().FullName, $_.Exception.Message) -ForegroundColor Red
    Write-Host ('  At: {0}' -f $_.InvocationInfo.PositionMessage) -ForegroundColor DarkGray
    Write-Host ('  Stack: {0}' -f $_.ScriptStackTrace) -ForegroundColor DarkGray
    Write-Host '  This should not happen - the audit degrades per-check, not as a whole.' -ForegroundColor Yellow
    Write-Host ('  Please report it: {0}' -f $BrandLinks.QuickStartUrl) -ForegroundColor Yellow
    $exitCode = 3
}
finally {
    if ($null -ne $conn) { $conn.Dispose() }
}
exit $exitCode
