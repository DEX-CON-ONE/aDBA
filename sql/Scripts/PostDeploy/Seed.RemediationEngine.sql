/*
  Seed.RemediationEngine.sql — idempotent seed for the remediation engine STRUCTURE.
  Included by Script.PostDeployment.sql via :r. Safe to run repeatedly (MERGE inserts
  missing rows; does NOT overwrite an operator's edits on re-publish).

  SCOPE: the FULL canon §2 remediation action catalog content. Every action_code the
  v1 check catalog (adba.check_meta) references is defined here as a fully-specified
  adba.action_catalog row: safety tier (canon §2), maintenance-window gating, guard set,
  reversibility + how the undo is captured, per-platform availability (ADR-011), default
  thresholds, and a REAL parameterised script_template the worker executes.

  SECURITY (ADR-010): NO SECRETS. Every script_template is committed, code-reviewed,
  PARAMETERISED T-SQL. It is executed by adba.usp_remediation_worker via sp_executesql
  against a FIXED typed parameter contract:
      @sql_instance varchar(32), @database_name sysname, @schema_name sysname,
      @object_name sysname, @index_name sysname, @file_name sysname, @job_name sysname,
      @new_size_mb int, @blocker_spid int, @blocker_login_time datetime, @plan_handle varbinary(64),
      @before_snapshot nvarchar(max) OUTPUT, @after_snapshot nvarchar(max) OUTPUT
  No template EVER concatenates an untrusted value into executable SQL: scalar values are
  bound parameters; identifiers are QUOTENAME()'d before any dynamic use. Reversible actions
  WRITE their undo payload into @before_snapshot OUTPUT so the audit row carries the rollback.
  A statement that can fire a target database's own DDL triggers (UPDATE STATISTICS, ALTER INDEX)
  runs there as dbo, so a trigger cannot use the rights of the account that owns the worker job.
  No instance-specific environment data is seeded.

  IDEMPOTENT: MERGE inserts missing rows only; WHEN NOT MATCHED BY TARGET means an
  operator's edits to an existing row are never overwritten on re-publish.
*/

-------------------------------------------------------------------------------
-- Guards referenced by the seeded actions (ADR-005 "Guards").
-------------------------------------------------------------------------------
MERGE [adba].[guard_definition] AS tgt
USING (VALUES
        -- guard_name        display_name                         kind          description                                                          config_json
        (N'small_rollback',  N'Small rollback estimate',          N'scalar_fn', N'Blocker must not hold a large open transaction (cheap to kill).', N'{"max_rollback_log_bytes": 10485760}'),
        (N'app_allowlist',   N'Blocker app on safe allowlist',    N'allowlist', N'Blocker login/app must be on the safe-app allowlist.',           N'{"allowed_apps": []}'),
        (N'victim_count',    N'Victim count + duration threshold',N'threshold', N'Blocking duration AND victim count must exceed thresholds.',      N'{"min_victims": 3, "min_block_seconds": 30}')
      ) AS src ([guard_name], [display_name], [guard_kind], [description], [config_json])
    ON tgt.[guard_name] = src.[guard_name]
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([guard_name], [display_name], [guard_kind], [description], [config_json])
    VALUES (src.[guard_name], src.[display_name], src.[guard_kind], src.[description], src.[config_json]);
GO

-------------------------------------------------------------------------------
-- A default maintenance window (every day 01:00-05:00 server-local). Operators
-- retune; seeded so window-gated actions have something to test against.
-------------------------------------------------------------------------------
MERGE [adba].[maintenance_window] AS tgt
USING (VALUES
        -- name                 days_of_week(127=all) start    end      timezone
        (N'Default nightly',    CONVERT(TINYINT,127), '01:00', '05:00', N'server-local')
      ) AS src ([name], [days_of_week], [start_time], [end_time], [timezone])
    ON tgt.[name] = src.[name]
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([name], [days_of_week], [start_time], [end_time], [timezone])
    VALUES (src.[name], src.[days_of_week], src.[start_time], src.[end_time], src.[timezone]);
GO

-------------------------------------------------------------------------------
-- SAFE-AUTO maintenance actions (canon §2): update_statistics, cycle_errorlog.
-- APPROVAL DDL action: index_rebuild.
-- Each script_template is REAL, parameterised T-SQL run by the worker via sp_executesql
-- against the fixed typed contract; identifiers are QUOTENAME()'d; reversibility is
-- captured into @before_snapshot OUTPUT where applicable.
-------------------------------------------------------------------------------
MERGE [adba].[action_catalog] AS tgt
USING (VALUES
        -- update_statistics (J1): SAFE_AUTO, window-gated. Sampled UPDATE STATISTICS on a
        -- single object. QUOTENAME the db/schema/object; run in the target DB via the
        -- (parameterised) <db>.sys.sp_executesql two-part dynamic call. Reversibility is a
        -- NOTE (stats refresh has no destructive undo) — we record the prior modification
        -- counter snapshot for the audit.
        (N'update_statistics',
         N'Update statistics (auto, in-window)',
         N'SAFE_AUTO', CONVERT(BIT,1), NULL, CONVERT(BIT,1),
         N'prior stats modification snapshot captured into before_snapshot (refresh has no destructive undo)',
         N'-- update_statistics: sampled UPDATE STATISTICS on @database_name.@schema_name.@object_name.
SET NOCOUNT ON;
IF @database_name IS NULL OR @object_name IS NULL
    THROW 50010, ''update_statistics requires @database_name and @object_name'', 1;
DECLARE @schema sysname = ISNULL(@schema_name, N''dbo'');
-- Capture prior stats state for the audit (reversibility note: stats refresh is not destructive).
DECLARE @snap_sql nvarchar(max) =
    QUOTENAME(@database_name) + N''.sys.sp_executesql'';
DECLARE @cap nvarchar(max) =
    N''SELECT @out = (SELECT s.name AS stat, sp.modification_counter, sp.rows, sp.last_updated
                      FROM sys.stats s
                      CROSS APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
                      WHERE s.object_id = OBJECT_ID(QUOTENAME(@sch)+N''''.''''+QUOTENAME(@obj))
                      FOR JSON PATH);'';
EXEC @snap_sql @cap, N''@sch sysname, @obj sysname, @out nvarchar(max) OUTPUT'',
     @sch=@schema, @obj=@object_name, @out=@before_snapshot OUTPUT;
-- Perform the refresh. Identifiers QUOTENAME''d; no value concatenated as code.
DECLARE @do nvarchar(max) =
    N''UPDATE STATISTICS '' + QUOTENAME(@schema) + N''.'' + QUOTENAME(@object_name) + N'' WITH SAMPLE 100 PERCENT;'';
DECLARE @run nvarchar(max) = QUOTENAME(@database_name) + N''.sys.sp_executesql'';
EXEC @run N''EXEC (@do) AS USER = N''''dbo'''';'', N''@do nvarchar(max)'', @do = @do;
SET @after_snapshot = N''{"action":"update_statistics","object":"'' + @schema + N''.'' + @object_name + N''"}'';',
         N'{"min_modification_pct": 20, "sample": "100 PERCENT"}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1)),

        -- cycle_errorlog: SAFE_AUTO, window-gated. EXEC sp_cycle_errorlog (no params, no undo).
        (N'cycle_errorlog',
         N'Cycle SQL error log (auto, in-window)',
         N'SAFE_AUTO', CONVERT(BIT,1), NULL, CONVERT(BIT,0),
         NULL,
         N'-- cycle_errorlog: roll the SQL error log over (additive; no undo).
SET NOCOUNT ON;
EXEC sys.sp_cycle_errorlog;
SET @after_snapshot = N''{"action":"cycle_errorlog","cycled_utc":"'' + CONVERT(nvarchar(30), SYSUTCDATETIME(), 127) + N''"}'';',
         N'{"min_retained_logs": 6}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1)),

        -- index_rebuild (J2): APPROVAL (DDL, ADR-005). ALTER INDEX REBUILD/REORG; capture the
        -- pre-DDL index definition into before_snapshot for the audit/rollback note. Available
        -- on box/EC2/MI (ALTER INDEX is supported on MI).
        (N'index_rebuild',
         N'Rebuild/reorganize index (requires approval)',
         N'APPROVAL', CONVERT(BIT,1), NULL, CONVERT(BIT,1),
         N'pre-DDL index definition (name, type, fill_factor, fragmentation) captured into before_snapshot',
         N'-- index_rebuild: ALTER INDEX REBUILD on @database_name.@schema_name.@object_name.@index_name.
SET NOCOUNT ON;
IF @database_name IS NULL OR @object_name IS NULL OR @index_name IS NULL
    THROW 50011, ''index_rebuild requires @database_name, @object_name and @index_name'', 1;
DECLARE @schema sysname = ISNULL(@schema_name, N''dbo'');
-- Capture the pre-DDL index definition (reversibility: the prior physical layout / fill factor).
DECLARE @run nvarchar(max) = QUOTENAME(@database_name) + N''.sys.sp_executesql'';
DECLARE @cap nvarchar(max) =
    N''SELECT @out = (SELECT i.name AS index_name, i.type_desc, i.fill_factor, i.is_disabled
                      FROM sys.indexes i
                      WHERE i.object_id = OBJECT_ID(QUOTENAME(@sch)+N''''.''''+QUOTENAME(@obj))
                        AND i.name = @idx
                      FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);'';
EXEC @run @cap, N''@sch sysname, @obj sysname, @idx sysname, @out nvarchar(max) OUTPUT'',
     @sch=@schema, @obj=@object_name, @idx=@index_name, @out=@before_snapshot OUTPUT;
-- Perform the rebuild. All identifiers QUOTENAME''d.
DECLARE @do nvarchar(max) =
    N''ALTER INDEX '' + QUOTENAME(@index_name) + N'' ON '' + QUOTENAME(@schema) + N''.'' + QUOTENAME(@object_name)
    + N'' REBUILD WITH (ONLINE = OFF, SORT_IN_TEMPDB = ON);'';
EXEC @run N''EXEC (@do) AS USER = N''''dbo'''';'', N''@do nvarchar(max)'', @do = @do;
SET @after_snapshot = N''{"action":"index_rebuild","index":"'' + @index_name + N''"}'';',
         N'{"min_frag_pct": 30, "reorg_below_pct": 5}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1))
      ) AS src ([action_code], [display_name], [tier], [requires_window], [guard_set], [is_reversible],
                [rollback_capture], [script_template], [default_thresholds],
                [available_box], [available_ec2], [available_mi], [enabled])
    ON tgt.[action_code] = src.[action_code]
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([action_code], [display_name], [tier], [requires_window], [guard_set], [is_reversible],
            [rollback_capture], [script_template], [default_thresholds],
            [available_box], [available_ec2], [available_mi], [enabled])
    VALUES (src.[action_code], src.[display_name], src.[tier], src.[requires_window], src.[guard_set], src.[is_reversible],
            src.[rollback_capture], src.[script_template], src.[default_thresholds],
            src.[available_box], src.[available_ec2], src.[available_mi], src.[enabled]);
GO

-------------------------------------------------------------------------------
-- Canon §2 remediation actions linked to the v1 check catalog (domains A–J).
-- These are the OPERATIONAL_CANON §2 actions (NOT invented beyond the canon) that
-- adba.check_meta.action_code references. Tiers + guards + window-gating come straight
-- from the canon §2 table. script_template values are the parameterised T-SQL the worker runs.
-- Idempotent MERGE; does NOT overwrite an operator's edits.
--   run_backup        B1/B2  SAFE_AUTO, window-gated, additive/safe.
--   run_checkdb       C1     SAFE_AUTO, window-gated, off-peak, read-only.
--   retry_job         G1     SAFE_AUTO, idempotent-only.
--   clear_single_plan E2     SAFE_AUTO, never instance-wide.
--   kill_blocker      F1     SAFE_AUTO (guarded): app_allowlist + small_rollback + victim_count;
--                            any guard fail -> APPROVAL (Decision D2: on by default).
--   grow_file         D1     APPROVAL (disk headroom check; shrink is a separate approval). Never
--                            linked to D2: growing a file makes a full disk worse.
--   fix_config_drift  H1     APPROVAL, window-gated; the old values are captured.
--   remove_crash_dumps D4    APPROVAL; deletes files, so it can never be automatic.
--   repair_corruption C2     APPROVAL + ALWAYS pages a human; never auto-repair.
-------------------------------------------------------------------------------
MERGE [adba].[action_catalog] AS tgt
USING (VALUES
        -- run_backup (B1/B2): SAFE_AUTO, window-gated, additive. B1 => full, B2 => log.
        -- The body, including the platform branch (ADR-011), is adba.usp_run_backup.
        (N'run_backup',
         N'Run backup within window (B1/B2)',
         N'SAFE_AUTO', CONVERT(BIT,1), NULL, CONVERT(BIT,1),
         N'backup is additive (no undo); resulting backup set / LSN recorded into after_snapshot',
         N'-- run_backup: the body is adba.usp_run_backup (type, space check, platform branch).
EXEC adba.usp_run_backup @database_name = @database_name, @backup_type = @backup_type, @result = @after_snapshot OUTPUT;',
         N'{"full_max_age_hours": 25, "log_max_age_hours": 2, "provider": "BACKUP_TSQL|TO_URL(MI)"}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1)),

        -- run_checkdb (C1): SAFE_AUTO, window-gated, off-peak, READ-ONLY consistency check.
        -- No data change => non-reversible-but-safe (read-only). DBCC CHECKDB with no repair.
        (N'run_checkdb',
         N'Run scheduled CHECKDB (C1)',
         N'SAFE_AUTO', CONVERT(BIT,1), NULL, CONVERT(BIT,0),
         NULL,
         N'-- run_checkdb: read-only DBCC CHECKDB on @database_name (no repair clause => cannot modify data).
SET NOCOUNT ON;
IF @database_name IS NULL
    THROW 50014, ''run_checkdb requires @database_name'', 1;
DECLARE @do nvarchar(max) =
    N''DBCC CHECKDB ('' + QUOTENAME(@database_name) + N'') WITH NO_INFOMSGS, ALL_ERRORMSGS, DATA_PURITY;'';
EXEC sys.sp_executesql @do;
SET @after_snapshot = N''{"action":"run_checkdb","database":"'' + @database_name + N''","mode":"read-only"}'';',
         N'{"max_age_days": 7, "off_peak": true}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1)),

        -- retry_job (G1): SAFE_AUTO, idempotent jobs only, retry ONCE. adba.usp_process_remediations
        -- offers only aDBA's own jobs and those named in adba.config retry_job_names; the worker starts the
        -- job by NAME (bound parameter to sp_start_job — never concatenated). No undo.
        (N'retry_job',
         N'Retry idempotent maintenance job once (G1)',
         N'SAFE_AUTO', CONVERT(BIT,0), NULL, CONVERT(BIT,0),
         NULL,
         N'-- retry_job: start @job_name once via msdb. Job name is a BOUND parameter (no concat).
SET NOCOUNT ON;
IF @job_name IS NULL
    THROW 50015, ''retry_job requires @job_name'', 1;
-- Refuse if the job is already running (avoid a second concurrent run).
IF EXISTS (
    SELECT 1 FROM msdb.dbo.sysjobactivity a
    JOIN msdb.dbo.sysjobs j ON j.job_id = a.job_id
    WHERE j.name = @job_name AND a.run_requested_date IS NOT NULL AND a.stop_execution_date IS NULL)
    THROW 50016, ''retry_job: job already running; not retrying'', 1;
EXEC msdb.dbo.sp_start_job @job_name = @job_name;
SET @after_snapshot = N''{"action":"retry_job","job":"'' + @job_name + N''","retries":1}'';',
         N'{"max_retries": 1, "idempotent_only": true}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1)),

        -- clear_single_plan (E2): SAFE_AUTO. DBCC FREEPROCCACHE(@plan_handle) — a SINGLE plan
        -- handle, NEVER instance-wide. @plan_handle is a bound varbinary(64); we THROW if it is
        -- NULL so the template can never degrade to a cache-wide flush. No undo (plan recompiles).
        (N'clear_single_plan',
         N'Clear a single cached plan by handle (E2)',
         N'SAFE_AUTO', CONVERT(BIT,0), NULL, CONVERT(BIT,0),
         NULL,
         N'-- clear_single_plan: evict ONE cached plan by handle. NEVER instance-wide.
SET NOCOUNT ON;
IF @plan_handle IS NULL
    THROW 50017, ''clear_single_plan requires a single @plan_handle; refusing an instance-wide flush'', 1;
-- DBCC FREEPROCCACHE takes the plan handle as a parameter (no string built). Single handle only.
DBCC FREEPROCCACHE (@plan_handle) WITH NO_INFOMSGS;
SET @after_snapshot = N''{"action":"clear_single_plan","scope":"single_plan_only"}'';',
         N'{"scope": "single_plan_only"}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1)),

        -- kill_blocker (F1): SAFE_AUTO (guarded) — Decision D2 on by default. FULL guard set:
        -- app_allowlist + victim_count + not_system + small_rollback. Any guard fail -> APPROVAL
        -- (enforced by the dispatcher BEFORE this template ever runs). The template re-checks the
        -- spid is non-system and KILLs by @blocker_spid (bound int; KILL takes a literal so we
        -- build it from the validated integer only). Session-level reversible note.
        (N'kill_blocker',
         N'Kill confirmed lead blocker (F1, guarded)',
         N'SAFE_AUTO', CONVERT(BIT,0), N'app_allowlist,victim_count,not_system,small_rollback', CONVERT(BIT,1),
         N'session-level only; blocker session_id + program + login captured into before_snapshot before KILL (reversible = the victim transactions resume; the killed session''''s own tran rolls back)',
         N'-- kill_blocker: KILL the confirmed lead blocker @blocker_spid. Defense-in-depth re-check.
SET NOCOUNT ON;
IF @blocker_spid IS NULL OR @blocker_spid <= 50
    THROW 50018, ''kill_blocker requires a user @blocker_spid (> 50); refusing system/invalid spid'', 1;
-- Capture the blocker context for the audit (reversibility note: only this session is killed).
SELECT @before_snapshot = (
    SELECT s.session_id, s.login_name, s.program_name, s.host_name, r.status, r.command,
           open_tran = s.open_transaction_count
    FROM sys.dm_exec_sessions s
    LEFT JOIN sys.dm_exec_requests r ON r.session_id = s.session_id
    WHERE s.session_id = @blocker_spid
    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
-- Session numbers are reused, so check that this is still the session that was reported, and still blocking.
IF NOT EXISTS (SELECT 1 FROM sys.dm_exec_sessions WHERE session_id = @blocker_spid AND is_user_process = 1 AND login_time = @blocker_login_time)
   OR NOT EXISTS (SELECT 1 FROM sys.dm_os_waiting_tasks WHERE blocking_session_id = @blocker_spid)
    THROW 50019, ''kill_blocker: the reported session has ended or no longer blocks anything; refusing KILL'', 1;
-- KILL needs a literal session id; build it from the VALIDATED integer ONLY (CAST of an int,
-- never a string from a check). This cannot inject — @blocker_spid is typed int and range-checked.
DECLARE @do nvarchar(100) = N''KILL '' + CAST(@blocker_spid AS nvarchar(10)) + N'';'';
EXEC sys.sp_executesql @do;
SET @after_snapshot = N''{"action":"kill_blocker","killed_spid":'' + CAST(@blocker_spid AS nvarchar(10)) + N''}'';',
         N'{"min_block_seconds": 30, "min_victims": 3}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1)),

        -- grow_file (D1): APPROVAL. ALTER DATABASE MODIFY FILE (SIZE=). Capture prior size
        -- into before_snapshot (reversibility: prior size recorded; a shrink-back is a SEPARATE
        -- approval). Disk-headroom is a pre-check (must grow, never shrink, here). N/A on MI:
        -- MI storage is platform-managed (files auto-grow within the managed reserve), so
        -- grow_file is catalog-disabled on MI (available_mi = 0, ADR-011).
        (N'grow_file',
         N'Grow data/log file (D1, requires approval)',
         N'APPROVAL', CONVERT(BIT,0), NULL, CONVERT(BIT,1),
         N'prior file size (MB) captured into before_snapshot; SHRINK back is a SEPARATE approval (never auto)',
         N'-- grow_file: grow @file_name in @database_name to @new_size_mb. Grow-only; prior size captured.
SET NOCOUNT ON;
IF @database_name IS NULL OR @file_name IS NULL OR @new_size_mb IS NULL
    THROW 50020, ''grow_file requires @database_name, @file_name and @new_size_mb'', 1;
-- Read the current size (pages -> MB) from the target DB. Reversibility: record it.
DECLARE @run nvarchar(max) = QUOTENAME(@database_name) + N''.sys.sp_executesql'';
DECLARE @cur_mb int;
EXEC @run N''SELECT @out = CONVERT(int, size/128.0) FROM sys.database_files WHERE name = @fn;'',
     N''@fn sysname, @out int OUTPUT'', @fn=@file_name, @out=@cur_mb OUTPUT;
IF @cur_mb IS NULL
    THROW 50021, ''grow_file: file not found in target database'', 1;
IF @new_size_mb <= @cur_mb
    THROW 50022, ''grow_file: new size must be GREATER than current size (grow-only; shrink is a separate approval)'', 1;
-- Leave room on the disk: backup_min_free_mb, or a tenth of the disk where that is less.
DECLARE @free_mb bigint, @keep_mb bigint, @file_id int, @db_id int = DB_ID(@database_name), @msg nvarchar(400);
EXEC @run N''SELECT @out = file_id FROM sys.database_files WHERE name = @fn;'', N''@fn sysname, @out int OUTPUT'', @fn=@file_name, @out=@file_id OUTPUT;
SELECT @free_mb = vs.available_bytes / 1048576, @keep_mb = vs.total_bytes / 1048576 / 10 FROM sys.dm_os_volume_stats(@db_id, @file_id) vs;
SELECT @keep_mb = MIN(x.mb) FROM (VALUES (@keep_mb), (ISNULL(TRY_CONVERT(bigint, (SELECT config_value FROM adba.config WHERE config_key = N''backup_min_free_mb'')), 5120))) x (mb);
IF @free_mb - (@new_size_mb - @cur_mb) < @keep_mb
BEGIN
    SET @msg = CONCAT(N''grow_file: refused, because only '', @free_mb, N'' MB is free on the disk and '', @keep_mb, N'' MB must stay free'');
    THROW 50025, @msg, 1;
END;
SET @before_snapshot = N''{"action":"grow_file","file":"'' + @file_name + N''","prior_size_mb":'' + CAST(@cur_mb AS nvarchar(20)) + N''}'';
-- ALTER DATABASE MODIFY FILE: identifiers QUOTENAME''d; size is a validated int built into the
-- statement (typed int, cannot inject). Run in master scope (ALTER DATABASE is instance-scoped).
DECLARE @do nvarchar(max) =
    N''ALTER DATABASE '' + QUOTENAME(@database_name) + N'' MODIFY FILE (NAME = '' + QUOTENAME(@file_name)
    + N'', SIZE = '' + CAST(@new_size_mb AS nvarchar(20)) + N''MB);'';
EXEC sys.sp_executesql @do;
SET @after_snapshot = N''{"action":"grow_file","file":"'' + @file_name + N''","new_size_mb":'' + CAST(@new_size_mb AS nvarchar(20)) + N''}'';',
         N'{"headroom_check": true, "grow_only": true}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,0), CONVERT(BIT,1)),

        -- repair_corruption (C2): APPROVAL + ALWAYS pages a human; NEVER auto. The template
        -- itself REFUSES to run unattended: it is gated to APPROVAL in the catalog, and as a
        -- last-resort defense the body THROWs unless an explicit human-approval marker is bound
        -- (it never is for SAFE-AUTO). Catalog-disabled on MI (corruption auto-repair impossible
        -- on PaaS, ADR-011 — available_mi = 0). This row exists so the link from C2 resolves and
        -- the tier is auditable; the actual REPAIR runs only via the approved-execution path.
        (N'repair_corruption',
         N'Repair corruption (C2, approval + always pages a human)',
         N'APPROVAL', CONVERT(BIT,0), NULL, CONVERT(BIT,0),
         NULL,
         N'-- repair_corruption: NEVER auto. Defense-in-depth: refuse to run on the unattended worker path.
-- The real REPAIR (DBCC CHECKDB ... REPAIR_ALLOW_DATA_LOSS, which requires SINGLE_USER) executes
-- ONLY via the human-approved execution path AFTER a DBA has been paged, taken a backup, and
-- confirmed. The unattended worker must NEVER perform a data-loss repair, so this body THROWs.
SET NOCOUNT ON;
THROW 50099, ''repair_corruption is APPROVAL-only and always pages a human; it must never run on the unattended worker. Route via the approved-execution path.'', 1;',
         N'{"always_page_human": true, "never_auto": true}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,0), CONVERT(BIT,1)),

        -- fix_config_drift (H1): APPROVAL, window-gated. The body is adba.usp_fix_config_drift.
        (N'fix_config_drift',
         N'Set MAXDOP, cost threshold, auto-shrink, auto-close and page verify to best practice (H1)',
         N'APPROVAL', CONVERT(BIT,1), NULL, CONVERT(BIT,1),
         N'every setting it changes, with the old value, is recorded in before_snapshot',
         N'-- fix_config_drift: the body is adba.usp_fix_config_drift (what it changes, and the undo record).
EXEC adba.usp_fix_config_drift @before = @before_snapshot OUTPUT, @after = @after_snapshot OUTPUT;',
         N'{"cost_threshold": 50, "max_maxdop": 8}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,1)),

        -- remove_crash_dumps (D4): APPROVAL. The body is adba.usp_crash_dumps.
        (N'remove_crash_dumps',
         N'Delete SQL Server crash dumps older than 7 days, keeping the newest 2 (D4)',
         N'APPROVAL', CONVERT(BIT,0), NULL, CONVERT(BIT,0),
         NULL,
         N'-- remove_crash_dumps: the body is adba.usp_crash_dumps (what counts as a dump, and what is kept).
EXEC adba.usp_crash_dumps @remove = 1, @keep_days = 7, @keep_newest = 2, @result = @after_snapshot OUTPUT;',
         N'{"keep_days": 7, "keep_newest": 2}',
         CONVERT(BIT,1), CONVERT(BIT,1), CONVERT(BIT,0), CONVERT(BIT,1))
      ) AS src ([action_code], [display_name], [tier], [requires_window], [guard_set], [is_reversible],
                [rollback_capture], [script_template], [default_thresholds],
                [available_box], [available_ec2], [available_mi], [enabled])
    ON tgt.[action_code] = src.[action_code]
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([action_code], [display_name], [tier], [requires_window], [guard_set], [is_reversible],
            [rollback_capture], [script_template], [default_thresholds],
            [available_box], [available_ec2], [available_mi], [enabled])
    VALUES (src.[action_code], src.[display_name], src.[tier], src.[requires_window], src.[guard_set], src.[is_reversible],
            src.[rollback_capture], src.[script_template], src.[default_thresholds],
            src.[available_box], src.[available_ec2], src.[available_mi], src.[enabled]);
GO

-------------------------------------------------------------------------------
-- not_system guard referenced by kill_blocker's canon guard set (in addition to the
-- three already seeded above). A blocker that is a system/backup/replication/Agent/HADR
-- session must never be auto-killed.
-------------------------------------------------------------------------------
MERGE [adba].[guard_definition] AS tgt
USING (VALUES
        (N'not_system', N'Blocker is not a system session', N'allowlist',
         N'Blocker must NOT be a system/backup/replication/Agent/HADR session.',
         N'{"deny_programs": ["SQLAgent","Replication","Backup","HADR"]}')
      ) AS src ([guard_name], [display_name], [guard_kind], [description], [config_json])
    ON tgt.[guard_name] = src.[guard_name]
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([guard_name], [display_name], [guard_kind], [description], [config_json])
    VALUES (src.[guard_name], src.[display_name], src.[guard_kind], src.[description], src.[config_json]);
GO

-------------------------------------------------------------------------------
-- UPGRADE: the MERGE above never updates an existing row, so installs made before
-- adba.usp_run_backup keep a template that takes a full backup for a log-backup alert.
-- Repoint that shipped template only; one an operator has rewritten does not match.
-------------------------------------------------------------------------------
UPDATE [adba].[action_catalog]
   SET [script_template] = N'-- run_backup: the body is adba.usp_run_backup (type, space check, platform branch).
EXEC adba.usp_run_backup @database_name = @database_name, @backup_type = @backup_type, @result = @after_snapshot OUTPUT;',
       [modified_utc] = SYSUTCDATETIME(), [modified_by] = SUSER_SNAME()
 WHERE [action_code] = N'run_backup'
   AND [script_template] LIKE N'-- run_backup: platform-aware BACKUP of @database_name (full)%'
   AND [script_template] LIKE N'%WITH COPY_ONLY, CHECKSUM, INIT;%';
GO

-- UPGRADE: the same for two security fixes. REPLACE changes only the shipped lines and leaves
-- the rest of an edited template alone.
UPDATE [adba].[action_catalog]
   SET [script_template] = REPLACE([script_template], N'EXEC @run @do;',
           N'EXEC @run N''EXEC (@do) AS USER = N''''dbo'''';'', N''@do nvarchar(max)'', @do = @do;'),
       [modified_utc] = SYSUTCDATETIME(), [modified_by] = SUSER_SNAME()
 WHERE [action_code] IN (N'update_statistics', N'index_rebuild')
   AND [script_template] NOT LIKE N'%AS USER%';

UPDATE [adba].[action_catalog]
   SET [script_template] = REPLACE([script_template],
           N'IF NOT EXISTS (SELECT 1 FROM sys.dm_exec_sessions WHERE session_id = @blocker_spid AND is_user_process = 1)',
           N'IF NOT EXISTS (SELECT 1 FROM sys.dm_exec_sessions WHERE session_id = @blocker_spid AND is_user_process = 1 AND login_time = @blocker_login_time)
   OR NOT EXISTS (SELECT 1 FROM sys.dm_os_waiting_tasks WHERE blocking_session_id = @blocker_spid)'),
       [modified_utc] = SYSUTCDATETIME(), [modified_by] = SUSER_SNAME()
 WHERE [action_code] = N'kill_blocker'
   AND [script_template] NOT LIKE N'%@blocker_login_time%';
GO

-- UPGRADE: growing a file now leaves room on the disk.
UPDATE [adba].[action_catalog]
   SET [script_template] = REPLACE([script_template], N'SET @before_snapshot = N''{"action":"grow_file","file":"''',
N'-- Leave room on the disk: backup_min_free_mb, or a tenth of the disk where that is less.
DECLARE @free_mb bigint, @keep_mb bigint, @file_id int, @db_id int = DB_ID(@database_name), @msg nvarchar(400);
EXEC @run N''SELECT @out = file_id FROM sys.database_files WHERE name = @fn;'', N''@fn sysname, @out int OUTPUT'', @fn=@file_name, @out=@file_id OUTPUT;
SELECT @free_mb = vs.available_bytes / 1048576, @keep_mb = vs.total_bytes / 1048576 / 10 FROM sys.dm_os_volume_stats(@db_id, @file_id) vs;
SELECT @keep_mb = MIN(x.mb) FROM (VALUES (@keep_mb), (ISNULL(TRY_CONVERT(bigint, (SELECT config_value FROM adba.config WHERE config_key = N''backup_min_free_mb'')), 5120))) x (mb);
IF @free_mb - (@new_size_mb - @cur_mb) < @keep_mb
BEGIN
    SET @msg = CONCAT(N''grow_file: refused, because only '', @free_mb, N'' MB is free on the disk and '', @keep_mb, N'' MB must stay free'');
    THROW 50025, @msg, 1;
END;
SET @before_snapshot = N''{"action":"grow_file","file":"'''),
       [modified_utc] = SYSUTCDATETIME(), [modified_by] = SUSER_SNAME()
 WHERE [action_code] = N'grow_file'
   AND [script_template] NOT LIKE N'%must stay free%';
GO
