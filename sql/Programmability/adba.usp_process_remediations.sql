-- =============================================================================
-- adba.usp_process_remediations — the breach -> dispatch bridge (ADR-005, ADR-006).
-- =============================================================================
-- Closes the detect -> remediate seam. The vendored check engine
-- (dbo.usp_sqlwatch_internal_process_checks) evaluates every check and records the
-- latest result in dbo.sqlwatch_meta_check (last_check_status / last_check_value).
-- This proc runs RIGHT AFTER it (same Agent job step / cadence), finds the checks that
-- BREACHED (WARNING/CRITICAL) and are LINKED to a remediation action via
-- adba.check_meta.action_code, builds the per-action CONTEXT JSON the guards/templates
-- need from the live finding, and calls adba.usp_remediation_dispatch (which tier-routes:
-- SAFE_AUTO -> window/guards/enqueue, APPROVAL -> incident/approval/notify). It NEVER
-- executes an action itself.
--
-- INPUTS:
--   @debug      1 = PRINT what it WOULD dispatch (with the built context) and skip the
--               actual EXEC adba.usp_remediation_dispatch (dry-run aid for tests/ops).
--   @at_local   evaluation instant passed through to the dispatcher (testability);
--               defaults to SYSDATETIME().
--
-- PER-DB FAN-OUT (D1/J1/J2 expand_by='Database'): the breach set is resolved the SAME way
--   adba.usp_process_alerts resolves it — a DIRECT check_id match for instance-scoped checks,
--   OR (for an expanded positive-id per-DB check) via the bridged canon row whose
--   check_template_id matches dbo.sqlwatch_config_check.check_template_id. mc.base_object_name
--   carries the DATABASE name; for an expanded check the per-DB context's database_name is that
--   DB (the DMV/catalog lookups are DB-qualified to it) and the trigger_ref is 'chk:<canon>:<db>'
--   so the per-DB remediation modulates the matching per-DB alert (LIKE 'chk:<canon>:%').
--
-- IDEMPOTENCY (must not re-dispatch a still-open action for the same object):
--   The trigger_ref is a STABLE per-(check, object) key — e.g. 'chk:F1' or 'chk:J1:DBX.dbo.T1'
--   (direct), or 'chk:J1:aDBA_demo' (expanded per-DB; the database is the dedup granularity).
--   Before dispatching we skip a check whose action already has an OPEN attempt for the SAME
--   trigger_ref: a SAFE_AUTO item still on the queue (exec_status NULL/PROCESSING), OR a recent
--   dispatch audit row (success/deferred within the look-back), OR an open APPROVAL incident.
--   A change that a person denied or cancelled for the same trigger_ref is not proposed again for
--   adba.config 'refused_change_pause_days' (default 7). The check keeps alerting meanwhile.
--   So a blocker that stays blocked across consecutive 2-min ticks is dispatched ONCE, not every tick.
--
-- CONTEXT POPULATION (canon §2 — the facts each linked action needs):
--   F1 kill_blocker      : blocker_spid, blocker_login_time, victim_count, block_seconds, blocker_app,
--                          blocker_login, blocker_is_system, log_bytes  (the kill_blocker guards).
--   E2 clear_single_plan : plan_handle (hex) of the worst-offending cached plan.
--   J1 update_statistics : database_name, schema_name, object_name (worst stale-stats object).
--   J2 index_rebuild     : database_name, schema_name, object_name, index_name (worst frag index).
--   B1/B2 run_backup     : database_name, backup_type (FULL for B1, LOG for B2) — the most
--                          overdue database that is itself past the check's warning age.
--   C1 run_checkdb       : database_name (most overdue CHECKDB, itself past the check's warning age).
--   D1 grow_file         : database_name, file_name, new_size_mb (file nearest full; +25% headroom).
--   G1 retry_job         : job_name (a job that is safe to repeat and whose last run failed).
--                          Safe means aDBA's own jobs, plus those named in adba.config
--                          retry_job_names. Any other job could load data twice. Once per 24 hours.
--   Detection-only checks (no action_code) are ignored here.
--
-- RUN AHEAD OF THE DEADLINE (B1, C1): these run only inside a maintenance window. Acting only
--   once a check has already failed made each nightly backup later than the last, until one fell
--   due after the window closed and that night was missed. So while a window is open, a database
--   that would pass the check's warning age before the NEXT window opens is dealt with now. It
--   must already be past half that age, or have been done outside a window (by hand, say), so an
--   ordinary nightly window never does it twice and an evening backup does not leave a gap.
--   Only where aDBA did the last one: a server with its own backup or CHECKDB job is left to it
--   until the check fails. A copy-only backup by someone else is a one-off, such as one before
--   an upgrade, and does not count as such a job. Only while the action is SAFE_AUTO: nobody is asked to approve work
--   on a healthy database.
--
-- A FAILED or put-off attempt is passed over for the look-back, so one database cannot hold up the rest.
--
-- A DEFERRAL ("no window open") holds back repeats only until a window opens.
--
-- AFTER A FIX has run, its check is marked due, so the next cycle shows the result instead of
-- repeating the old finding until the check's own interval is up (12 hours for C1 and H1).
--
-- Approval requests nobody answered in time are closed first (adba.usp_approval_expire);
-- otherwise an old one would stop the same change from ever being asked for again.
--
-- SECURITY (ADR-010): the context is built from read-only DMV/catalog queries; all values
-- flow as JSON DATA into the dispatcher and onward as bound sp_executesql params. Nothing is
-- concatenated into executable SQL. No secrets.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_process_remediations]
    @debug    BIT           = 0,
    @at_local DATETIME2 (0) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @at_local IS NULL SET @at_local = CONVERT(DATETIME2(0), SYSDATETIME());

    DECLARE @sql_instance VARCHAR (32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    -- How far back a SAFE_AUTO dispatch counts as "still open" for idempotency (minutes).
    -- Keeps a sustained breach from re-firing every tick. Operator-tunable via adba.config.
    DECLARE @reopen_after_min INT =
        TRY_CONVERT(INT, (SELECT config_value FROM adba.config WHERE config_key = N'remediation_reopen_after_minutes'));
    SET @reopen_after_min = ISNULL(@reopen_after_min, 60);
    -- How long a change that a person denied or cancelled is not proposed again.
    DECLARE @refused_pause_days INT = ISNULL(TRY_CONVERT(INT,
        (SELECT config_value FROM adba.config WHERE config_key = N'refused_change_pause_days')), 7);

    IF @debug = 0
    BEGIN
        EXEC adba.usp_approval_expire;

        EXEC adba.usp_recheck_fixed;
    END;

    -- Is a server-wide maintenance window open, and how long until the next one opens?
    DECLARE @utc_to_local_min INT = DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME());
    DECLARE @window_open BIT, @next_window_h DECIMAL (28, 5);
    SELECT @window_open   = w.is_open,
           @next_window_h = DATEDIFF(MINUTE, @at_local, DATEADD(MINUTE, @utc_to_local_min, w.next_open_utc)) / 60.0
    FROM adba.ufn_window_resolve(@at_local, NULL, N'instance') w;
    SET @next_window_h = ISNULL(@next_window_h, 100000);   -- no later window is planned
    -- A fix put off before someone changed the windows is looked at afresh: the new hours may allow it.
    DECLARE @windows_changed_utc DATETIME2 (3) = ISNULL((SELECT MAX(modified_utc) FROM adba.maintenance_window), '1900-01-01');

    -- The breached, action-linked checks to consider this tick. We read the engine's
    -- per-check latest result (dbo.sqlwatch_meta_check) joined to the aDBA sidecar.
    -- base_object_name carries the DATABASE name for an expanded per-DB check (NULL for a
    -- direct instance-scoped check); it threads into the trigger_ref + action context below.
    DECLARE @run_ahead BIT;
    DECLARE @breaches TABLE
    (
        check_id         BIGINT        NOT NULL,
        canon_ref        VARCHAR (8)   NOT NULL,
        action_code      NVARCHAR (64) NOT NULL,
        status           VARCHAR (50)  NOT NULL,
        check_value      REAL          NULL,
        base_object_name NVARCHAR (128) NULL
    );

    -- Resolve canon semantics the SAME way adba.usp_process_alerts does, so the two procs
    -- agree on fan-out: a DIRECT check_id match (instance-scoped negative-id checks) OR, for an
    -- expanded positive-id per-DB check, via the bridged canon row whose check_template_id
    -- matches dbo.sqlwatch_config_check.check_template_id (the only table that carries it;
    -- dbo.sqlwatch_meta_check does NOT). CROSS APPLY TOP(1) preserves the original INNER-JOIN
    -- drop-if-unresolved semantics; the ORDER BY prefers the direct match when both could
    -- resolve. mc.base_object_name (the database name) is carried through for the per-DB context.
    INSERT INTO @breaches (check_id, canon_ref, action_code, status, check_value, base_object_name)
    SELECT mc.check_id, m.canon_ref, m.action_code, mc.last_check_status, mc.last_check_value,
           mc.base_object_name
    FROM dbo.sqlwatch_meta_check mc
    LEFT JOIN dbo.sqlwatch_config_check cfg
        ON cfg.check_id = mc.check_id
    CROSS APPLY (
        SELECT TOP (1) m.canon_ref, m.action_code
        FROM adba.check_meta m
        WHERE m.enabled = 1
          AND ( m.check_id = mc.check_id
                OR ( cfg.check_template_id IS NOT NULL
                     AND m.check_template_id = cfg.check_template_id ) )
        ORDER BY CASE WHEN m.check_id = mc.check_id THEN 0 ELSE 1 END
    ) AS m
    JOIN adba.action_catalog a
        ON a.action_code = m.action_code
       AND a.enabled = 1
    WHERE mc.sql_instance = @sql_instance
      AND m.action_code IS NOT NULL
      AND mc.last_check_status IN ('WARNING', 'CRITICAL')
      AND ISNULL(cfg.check_enabled, 1) = 1   -- a check switched off keeps its last result
      -- After a failover this server may hold a read-only copy of a database it reported on.
      AND NOT EXISTS (SELECT 1 FROM adba.vw_user_database u
                      WHERE u.name = mc.base_object_name AND u.is_secondary = 1)
      -- Someone accepted this risk for now, so do not propose to fix it.
      AND NOT EXISTS (SELECT 1 FROM adba.vw_accepted_risk ar WHERE ar.check_id = mc.check_id);

    -- For the check in hand, what a person said no to lately and what is already open: the next worst
    -- target is taken instead, so that one of them never holds up the other databases or tables.
    -- The key is adba.change_request.target_ref. Filled again for each check.
    CREATE TABLE #taken (target_ref NVARCHAR (512) COLLATE Latin1_General_BIN2 NOT NULL);

    -- Healthy B1 and C1 checks are looked at too while a window is open (run ahead, see above).
    IF @window_open = 1
        INSERT INTO @breaches (check_id, canon_ref, action_code, status, check_value, base_object_name)
        SELECT mc.check_id, m.canon_ref, m.action_code, mc.last_check_status, mc.last_check_value, NULL
        FROM dbo.sqlwatch_meta_check mc
        JOIN dbo.sqlwatch_config_check cfg ON cfg.check_id = mc.check_id AND cfg.check_enabled = 1
        JOIN adba.check_meta m ON m.check_id = mc.check_id AND m.enabled = 1
        JOIN adba.action_catalog a ON a.action_code = m.action_code AND a.enabled = 1 AND a.requires_window = 1
                                    AND a.tier = N'SAFE_AUTO'
        WHERE mc.sql_instance = @sql_instance
          AND mc.last_check_status = 'OK'
          AND ( (m.canon_ref = 'B1' AND m.action_code = N'run_backup')
             OR (m.canon_ref = 'C1' AND m.action_code = N'run_checkdb') )
          AND NOT EXISTS (SELECT 1 FROM adba.vw_accepted_risk ar WHERE ar.check_id = mc.check_id);

    DECLARE @check_id BIGINT, @canon_ref VARCHAR (8), @action_code NVARCHAR (64),
            @status VARCHAR (50), @check_value REAL, @base_object_name NVARCHAR (128);

    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT check_id, canon_ref, action_code, status, check_value, base_object_name FROM @breaches;
    OPEN c;
    FETCH NEXT FROM c INTO @check_id, @canon_ref, @action_code, @status, @check_value, @base_object_name;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        DECLARE @context NVARCHAR (MAX) = NULL;
        TRUNCATE TABLE #taken;
        INSERT INTO #taken (target_ref)
        SELECT DISTINCT cr.target_ref
        FROM adba.change_request cr
        WHERE cr.sql_instance = @sql_instance AND cr.action_code = @action_code AND cr.target_ref IS NOT NULL
          AND cr.trigger_ref LIKE N'chk:' + @canon_ref + N':%'
          AND (cr.closed_utc IS NULL
               OR (cr.closed_outcome IN (N'rejected', N'cancelled') AND cr.closed_by <> N'system'
                   AND cr.closed_utc > DATEADD(DAY, -@refused_pause_days, SYSUTCDATETIME())));
        SELECT @run_ahead = CASE WHEN tier = N'SAFE_AUTO' THEN 1 ELSE 0 END FROM adba.action_catalog WHERE action_code = @action_code;
        -- An expanded per-DB check carries its database name in base_object_name; its dedup
        -- granularity is the DATABASE, so the trigger_ref is 'chk:<canon>:<db>' (e.g.
        -- 'chk:J1:aDBA_demo'). adba.usp_process_alerts matches remediation rows via
        -- 'chk:<canon>:%', so this per-DB ref correctly modulates the per-DB alert. A direct
        -- (non-expanded) check keeps the plain 'chk:<canon>' base and may add a per-OBJECT suffix
        -- below (two stale tables under one instance-scoped J1 dispatch independently).
        DECLARE @is_expanded BIT = CASE WHEN @base_object_name IS NOT NULL THEN 1 ELSE 0 END;
        DECLARE @trigger_ref NVARCHAR (256) =
            CASE WHEN @is_expanded = 1
                 THEN CONCAT(N'chk:', @canon_ref, N':', @base_object_name)
                 ELSE CONCAT(N'chk:', @canon_ref) END;
        DECLARE @skip BIT = 0;

        BEGIN TRY
            -- =================================================================
            -- Build the per-action context from the live finding (canon §2).
            -- Each branch is read-only. A branch that cannot resolve a target leaves
            -- @context NULL and is skipped (nothing to act on -> no dispatch).
            -- =================================================================

            -- ---- F1: lead blocker -> kill_blocker -----------------------------
            IF @action_code = N'kill_blocker'
            BEGIN
                -- The longest-waiting blocked task and its blocker session, plus the guard facts.
                SELECT TOP (1)
                       @context =
                       (
                           SELECT blocker_spid     = bs.session_id,
                                  blocker_login_time = CONVERT(VARCHAR(30), bs.login_time, 126),
                                  blocker_app      = bs.program_name,
                                  blocker_login    = bs.login_name,
                                  blocker_is_system= CASE WHEN bs.is_user_process = 1 THEN N'false' ELSE N'true' END,
                                  block_seconds    = CONVERT(INT, wt.wait_duration_ms / 1000),
                                  victim_count     = vc.victims,
                                  -- open-tran log footprint for the small_rollback guard (bytes).
                                  log_bytes        = ISNULL(lu.log_bytes, 0),
                                  -- For the person who decides when a guard says no.
                                  blocker_host     = bs.host_name,
                                  blocker_database = DB_NAME(bs.database_id),
                                  blocker_status   = bs.status,
                                  open_transactions = bs.open_transaction_count,
                                  last_request     = CONVERT(VARCHAR(19), bs.last_request_start_time, 120),
                                  last_query       = LEFT(sq.text, 1000),
                                  blocked          = JSON_QUERY((
                                      SELECT TOP (5) session_id = vs.session_id, login = vs.login_name, host = vs.host_name,
                                             program = vs.program_name, seconds = CONVERT(INT, vw.wait_duration_ms / 1000)
                                      FROM sys.dm_os_waiting_tasks vw
                                      JOIN sys.dm_exec_sessions vs ON vs.session_id = vw.session_id
                                      WHERE vw.blocking_session_id = wt.blocking_session_id
                                      ORDER BY vw.wait_duration_ms DESC
                                      FOR JSON PATH))
                           FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                       )
                FROM sys.dm_os_waiting_tasks wt
                JOIN sys.dm_exec_sessions bs
                    ON bs.session_id = wt.blocking_session_id
                CROSS APPLY
                (
                    SELECT victims = COUNT(*)
                    FROM sys.dm_os_waiting_tasks w2
                    WHERE w2.blocking_session_id = wt.blocking_session_id
                ) vc
                OUTER APPLY
                (
                    SELECT log_bytes = SUM(dt.database_transaction_log_bytes_used)
                    FROM sys.dm_tran_session_transactions st
                    JOIN sys.dm_tran_database_transactions dt
                        ON dt.transaction_id = st.transaction_id
                    WHERE st.session_id = wt.blocking_session_id
                ) lu
                OUTER APPLY
                (
                    SELECT TOP (1) t.text
                    FROM sys.dm_exec_connections cn
                    CROSS APPLY sys.dm_exec_sql_text(cn.most_recent_sql_handle) t
                    WHERE cn.session_id = wt.blocking_session_id
                ) sq
                WHERE wt.blocking_session_id IS NOT NULL
                  AND wt.blocking_session_id <> 0
                ORDER BY wt.wait_duration_ms DESC, wt.blocking_session_id ASC;

                -- Everyone held up, also behind other waiting sessions. For the person who decides:
                -- the victim_count guard goes on counting only those directly behind the blocker.
                IF @context IS NOT NULL
                BEGIN
                    DECLARE @waits TABLE (session_id INT NOT NULL, blocker INT NOT NULL);
                    DECLARE @held TABLE (session_id INT NOT NULL PRIMARY KEY);
                    DECLARE @head INT = CONVERT(INT, JSON_VALUE(@context, N'$.blocker_spid')), @held_up INT;
                    DELETE FROM @waits;
                    DELETE FROM @held;
                    INSERT INTO @waits (session_id, blocker)
                    SELECT DISTINCT session_id, blocking_session_id FROM sys.dm_os_waiting_tasks
                    WHERE session_id IS NOT NULL AND blocking_session_id <> 0 AND blocking_session_id <> session_id;
                    INSERT INTO @held (session_id) SELECT DISTINCT session_id FROM @waits WHERE blocker = @head;
                    WHILE @@ROWCOUNT > 0
                        INSERT INTO @held (session_id)
                        SELECT DISTINCT w.session_id FROM @waits w JOIN @held h ON h.session_id = w.blocker
                        WHERE w.session_id <> @head AND NOT EXISTS (SELECT 1 FROM @held x WHERE x.session_id = w.session_id);
                    SET @held_up = (SELECT COUNT(*) FROM @held);
                    IF @held_up > 0 SET @context = JSON_MODIFY(@context, N'$.sessions_held_up', @held_up);
                END;
            END

            -- ---- E2: worst cached plan -> clear_single_plan -------------------
            ELSE IF @action_code = N'clear_single_plan'
            BEGIN
                SELECT TOP (1)
                       @context =
                       (
                           SELECT plan_handle = CONVERT(NVARCHAR(130), qs.plan_handle, 1)
                           FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                       )
                FROM sys.dm_exec_query_stats qs
                WHERE qs.execution_count > 0
                ORDER BY (qs.total_elapsed_time / qs.execution_count) DESC, qs.plan_handle ASC;
            END

            -- ---- J1: worst stale-stats object -> update_statistics -----------
            ELSE IF @action_code = N'update_statistics'
            BEGIN
                IF @is_expanded = 1
                BEGIN
                    -- Per-DB J1: target DB is base_object_name. Resolve the worst-stale user
                    -- table INSIDE that DB via a DB-qualified dynamic batch (identifiers are
                    -- QUOTENAME'd into the 3-part prefix so an odd DB name is injection-safe).
                    -- We ALWAYS anchor database_name on the target DB so the DB-context threads
                    -- to the worker even if the target carries no resolvable object this tick
                    -- (the worker fail-safes on a missing object — never mis-targets).
                    DECLARE @j1_schema SYSNAME = NULL, @j1_object SYSNAME = NULL;
                    DECLARE @j1_db SYSNAME = @base_object_name;
                    -- Only probe the target DB's catalog if it currently EXISTS and is ONLINE.
                    -- A DB dropped/offline between expansion and this tick must NOT raise (with
                    -- XACT_ABORT ON a 3-part reference to a missing DB would doom the sweep's
                    -- transaction) — we fall back to a DB-only context and let the worker fail-safe.
                    IF DB_ID(@j1_db) IS NOT NULL
                       AND DATABASEPROPERTYEX(@j1_db, 'Status') = 'ONLINE'
                    BEGIN
                        DECLARE @j1_sql NVARCHAR (MAX) =
                            N'SELECT TOP (1) @sch = OBJECT_SCHEMA_NAME(s.object_id, DB_ID(@db)),
                                              @obj = OBJECT_NAME(s.object_id, DB_ID(@db))
                              FROM ' + QUOTENAME(@j1_db) + N'.sys.stats s
                              JOIN ' + QUOTENAME(@j1_db) + N'.sys.objects o
                                ON o.object_id = s.object_id AND o.type = ''U'' AND o.is_ms_shipped = 0
                              CROSS APPLY ' + QUOTENAME(@j1_db) + N'.sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
                              WHERE NOT EXISTS (SELECT 1 FROM #taken r WHERE r.target_ref = CONCAT(@db, N''.'',
                                  OBJECT_SCHEMA_NAME(s.object_id, DB_ID(@db)), N''.'', o.name) COLLATE Latin1_General_BIN2)
                              ORDER BY sp.modification_counter DESC, s.object_id ASC, s.stats_id ASC;';
                        EXEC sys.sp_executesql @j1_sql,
                            N'@db sysname, @sch sysname OUTPUT, @obj sysname OUTPUT',
                            @db = @j1_db, @sch = @j1_schema OUTPUT, @obj = @j1_object OUTPUT;
                    END;

                    SELECT @context =
                       (
                           SELECT database_name = @j1_db,
                                  schema_name   = @j1_schema,
                                  object_name   = @j1_object
                           FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                       );
                END
                ELSE
                BEGIN
                    SELECT TOP (1)
                           @context =
                           (
                               SELECT database_name = DB_NAME(),
                                      schema_name   = OBJECT_SCHEMA_NAME(s.object_id),
                                      object_name   = OBJECT_NAME(s.object_id)
                               FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                           )
                    FROM sys.stats s
                    CROSS APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
                    WHERE OBJECTPROPERTY(s.object_id, 'IsUserTable') = 1
                    ORDER BY sp.modification_counter DESC, s.object_id ASC, s.stats_id ASC;
                END;
            END

            -- ---- J2: worst-fragmented index -> index_rebuild -----------------
            ELSE IF @action_code = N'index_rebuild'
            BEGIN
                IF @is_expanded = 1
                BEGIN
                    -- Per-DB J2: target DB is base_object_name. dm_db_index_physical_stats takes
                    -- a database_id, so scope it via DB_ID(@db); resolve schema/object/index names
                    -- in that DB's catalog. Anchor database_name on the target DB regardless.
                    DECLARE @j2_schema SYSNAME = NULL, @j2_object SYSNAME = NULL, @j2_index SYSNAME = NULL;
                    DECLARE @j2_db SYSNAME = @base_object_name;
                    -- Only probe if the target DB currently EXISTS and is ONLINE (see J1 note —
                    -- a missing-DB 3-part reference under XACT_ABORT ON would doom the sweep).
                    IF DB_ID(@j2_db) IS NOT NULL
                       AND DATABASEPROPERTYEX(@j2_db, 'Status') = 'ONLINE'
                    BEGIN
                        DECLARE @j2_sql NVARCHAR (MAX) =
                            N'SELECT TOP (1) @sch = OBJECT_SCHEMA_NAME(ps.object_id, DB_ID(@db)),
                                              @obj = OBJECT_NAME(ps.object_id, DB_ID(@db)),
                                              @idx = i.name
                              FROM sys.dm_db_index_physical_stats(DB_ID(@db), NULL, NULL, NULL, ''LIMITED'') ps
                              JOIN ' + QUOTENAME(@j2_db) + N'.sys.indexes i
                                ON i.object_id = ps.object_id AND i.index_id = ps.index_id
                              WHERE ps.page_count > 1000 AND ps.index_id > 0 AND i.name IS NOT NULL
                                AND NOT EXISTS (SELECT 1 FROM #taken r WHERE r.target_ref = CONCAT(@db, N''.'',
                                    OBJECT_SCHEMA_NAME(ps.object_id, DB_ID(@db)), N''.'', OBJECT_NAME(ps.object_id, DB_ID(@db)), N''.'', i.name) COLLATE Latin1_General_BIN2)
                              ORDER BY ps.avg_fragmentation_in_percent DESC, ps.object_id ASC, ps.index_id ASC;';
                        EXEC sys.sp_executesql @j2_sql,
                            N'@db sysname, @sch sysname OUTPUT, @obj sysname OUTPUT, @idx sysname OUTPUT',
                            @db = @j2_db, @sch = @j2_schema OUTPUT, @obj = @j2_object OUTPUT, @idx = @j2_index OUTPUT;
                    END;

                    SELECT @context =
                       (
                           SELECT database_name = @j2_db,
                                  schema_name   = @j2_schema,
                                  object_name   = @j2_object,
                                  index_name    = @j2_index
                           FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                       );
                END
                ELSE
                BEGIN
                    SELECT TOP (1)
                           @context =
                           (
                               SELECT database_name = DB_NAME(),
                                      schema_name   = OBJECT_SCHEMA_NAME(ps.object_id),
                                      object_name   = OBJECT_NAME(ps.object_id),
                                      index_name    = i.name
                               FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                           )
                    FROM sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, 'LIMITED') ps
                    JOIN sys.indexes i
                        ON i.object_id = ps.object_id AND i.index_id = ps.index_id
                    WHERE ps.page_count > 1000 AND ps.index_id > 0 AND i.name IS NOT NULL
                    ORDER BY ps.avg_fragmentation_in_percent DESC, ps.object_id ASC, ps.index_id ASC;
                END;
            END

            -- ---- B1/B2: most-overdue DB -> run_backup (FULL for B1, LOG for B2) --
            -- The database must itself be past the check's warning age. The check status only
            -- refreshes every 30-60 min, so without that test each tick after a good backup
            -- would move on to the next database and back it up needlessly. Databases already
            -- dispatched inside the look-back are passed over, so one that keeps failing
            -- does not hold up the others.
            ELSE IF @action_code = N'run_backup'
            BEGIN
                DECLARE @backup_type NVARCHAR (4) = CASE WHEN @canon_ref = 'B2' THEN N'LOG' ELSE N'FULL' END;
                DECLARE @max_age_h DECIMAL (28, 5) = NULL;
                SELECT @max_age_h = dbo.ufn_sqlwatch_get_threshold_value(check_threshold_warning)
                FROM dbo.sqlwatch_config_check WHERE check_id = @check_id;
                SET @max_age_h = ISNULL(@max_age_h, CASE WHEN @backup_type = N'LOG' THEN 2 ELSE 25 END);

                SELECT TOP (1)
                       @context =
                       (
                           SELECT database_name = d.name, backup_type = @backup_type
                           FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                       )
                FROM adba.vw_user_database d
                OUTER APPLY
                (
                    SELECT last_backup = MAX(b.backup_finish_date),
                           last_own    = MAX(CASE WHEN b.name = N'aDBA run_backup' THEN b.backup_finish_date END),
                           last_theirs = MAX(CASE WHEN ISNULL(b.name, N'') <> N'aDBA run_backup' AND b.is_copy_only = 0 THEN b.backup_finish_date END)
                    FROM msdb.dbo.backupset b
                    WHERE b.database_name = d.name
                      AND b.type = CASE WHEN @backup_type = N'LOG' THEN 'L' ELSE 'D' END
                ) bk
                WHERE d.state_desc = N'ONLINE' AND d.takes_backups = 1
                  AND ( bk.last_backup IS NULL
                        OR DATEDIFF(HOUR, bk.last_backup, GETDATE()) > @max_age_h
                        OR ( @backup_type = N'FULL' AND @window_open = 1 AND @run_ahead = 1
                             AND bk.last_own > ISNULL(bk.last_theirs, '1900-01-01')
                             AND ( DATEDIFF(HOUR, bk.last_backup, GETDATE()) * 2 > @max_age_h
                                   OR EXISTS (SELECT 1 FROM adba.ufn_window_resolve(bk.last_backup, NULL, N'instance') w
                                              WHERE w.is_open = 0) )
                             AND DATEDIFF(HOUR, bk.last_backup, GETDATE()) + @next_window_h > @max_age_h ) )
                  AND ( @backup_type = N'FULL'
                        OR ( d.recovery_model_desc = N'FULL'
                             AND CONVERT(INT, SERVERPROPERTY('EngineEdition')) <> 8
                             AND NOT EXISTS (SELECT 1 FROM msdb.dbo.log_shipping_primary_databases ls
                                             WHERE ls.primary_database = d.name) ) )
                  AND NOT EXISTS
                  (
                      SELECT 1 FROM adba.remediation_audit ra
                      WHERE ra.sql_instance = @sql_instance
                        AND ra.action_code = @action_code
                        AND ra.trigger_ref = CONCAT(N'chk:', @canon_ref, N':', d.name)
                        AND ISNULL(ra.completed_utc, ra.started_utc) > DATEADD(MINUTE, -@reopen_after_min, SYSUTCDATETIME())
                        AND ( ra.outcome IN (N'success', N'failed')
                              OR ( ra.outcome = N'deferred' AND ra.started_utc >= @windows_changed_utc
                                   AND ( @window_open = 0
                                         OR EXISTS (SELECT 1 FROM adba.ufn_window_resolve(
                                                        DATEADD(MINUTE, @utc_to_local_min, ra.started_utc), NULL, N'instance') w
                                                    WHERE w.is_open = 1) ) ) )
                  )
                  AND NOT EXISTS (SELECT 1 FROM #taken r WHERE r.target_ref = d.name COLLATE Latin1_General_BIN2)
                ORDER BY ISNULL(bk.last_backup, '1900-01-01') ASC, d.database_id ASC;
            END

            -- ---- C1: most-overdue CHECKDB DB -> run_checkdb ------------------
            ELSE IF @action_code = N'run_checkdb'
            BEGIN
                -- The check only refreshes every 12 hours, so its status alone would repeat a
                -- finished CHECKDB all night. The database must itself still be due.
                DECLARE @max_age_d DECIMAL (28, 5) = NULL;
                SELECT @max_age_d = dbo.ufn_sqlwatch_get_threshold_value(check_threshold_warning)
                FROM dbo.sqlwatch_config_check WHERE check_id = @check_id;
                SET @max_age_d = ISNULL(@max_age_d, 7);

                SELECT TOP (1)
                       @context =
                       (
                           SELECT database_name = d.name
                           FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                       )
                FROM adba.vw_user_database d
                -- aDBA's own last good run counts too: SQL Server records none for a read-only database.
                OUTER APPLY (SELECT own = DATEADD(MINUTE, @utc_to_local_min, MAX(ra.completed_utc))
                             FROM adba.remediation_audit ra
                             WHERE ra.sql_instance = @sql_instance AND ra.action_code = @action_code
                               AND ra.trigger_ref = CONCAT(N'chk:', @canon_ref, N':', d.name)
                               AND ra.outcome = N'success' AND ra.completed_utc IS NOT NULL) o
                CROSS APPLY (SELECT recorded = NULLIF(CONVERT(DATETIME, DATABASEPROPERTYEX(d.name, 'LastGoodCheckDbTime')), '19000101')) p
                CROSS APPLY (SELECT last_good = CASE WHEN p.recorded IS NULL OR o.own > p.recorded THEN o.own ELSE p.recorded END) g
                CROSS APPLY (SELECT age_h = DATEDIFF(HOUR, g.last_good, GETDATE())) a
                WHERE d.state_desc = N'ONLINE' AND d.is_secondary = 0
                  AND ( g.last_good IS NULL
                        OR DATEDIFF(DAY, g.last_good, GETDATE()) > @max_age_d
                        OR ( @window_open = 1 AND @run_ahead = 1
                             -- aDBA did the last one: SQL Server records its start, the audit its end
                             AND (p.recorded IS NULL OR p.recorded <= o.own)
                             AND ( a.age_h * 2 > @max_age_d * 24
                                   OR EXISTS (SELECT 1 FROM adba.ufn_window_resolve(g.last_good, NULL, N'instance') w
                                              WHERE w.is_open = 0) )
                             AND a.age_h + @next_window_h > @max_age_d * 24 ) )
                  AND NOT EXISTS
                  (
                      SELECT 1 FROM adba.remediation_audit ra
                      WHERE ra.sql_instance = @sql_instance
                        AND ra.action_code = @action_code
                        AND ra.trigger_ref = CONCAT(N'chk:', @canon_ref, N':', d.name)
                        AND ( ra.outcome = N'failed' AND ISNULL(ra.completed_utc, ra.started_utc) > DATEADD(HOUR, -20, SYSUTCDATETIME())
                              OR ISNULL(ra.completed_utc, ra.started_utc) > DATEADD(MINUTE, -@reopen_after_min, SYSUTCDATETIME())
                                 AND ( ra.outcome = N'success'
                                       OR ra.outcome = N'deferred' AND ra.started_utc >= @windows_changed_utc
                                          AND ( @window_open = 0
                                                OR EXISTS (SELECT 1 FROM adba.ufn_window_resolve(
                                                               DATEADD(MINUTE, @utc_to_local_min, ra.started_utc), NULL, N'instance') w
                                                           WHERE w.is_open = 1) ) ) )
                  )
                  AND NOT EXISTS (SELECT 1 FROM #taken r WHERE r.target_ref = d.name COLLATE Latin1_General_BIN2)
                ORDER BY g.last_good ASC, d.database_id ASC;
            END

            -- ---- D1: file nearest full -> grow_file (grow by ~25%) ----------
            ELSE IF @action_code = N'grow_file'
            BEGIN
                IF @is_expanded = 1
                BEGIN
                    -- Per-DB D1: target DB is base_object_name. sys.database_files / FILEPROPERTY
                    -- are CURRENT-DB only and FILEPROPERTY CANNOT be database-qualified, so a 3-part
                    -- reference evaluated in the product DB returns NULL (wrong database). Execute
                    -- the lookup IN the target DB via that DB's OWN sp_executesql (QUOTENAME'd ->
                    -- injection-safe) so FILEPROPERTY / sys.database_files resolve against @d1_db.
                    -- Anchor database_name on the target DB regardless; file/new_size stay NULL if
                    -- the DB is unreachable -> DB-only context, worker fail-safes.
                    DECLARE @d1_file SYSNAME = NULL, @d1_new_mb INT = NULL,
                            @d1_cur_mb INT = NULL, @d1_used_mb INT = NULL, @d1_free_mb BIGINT = NULL;
                    DECLARE @d1_db SYSNAME = @base_object_name;
                    -- Only probe if the target DB currently EXISTS and is ONLINE (see J1 note) — a
                    -- db-qualified sp_executesql against a missing/offline DB would raise.
                    IF DB_ID(@d1_db) IS NOT NULL
                       AND DATABASEPROPERTYEX(@d1_db, 'Status') = 'ONLINE'
                    BEGIN
                        DECLARE @d1_sql NVARCHAR (MAX) =
                            N'SELECT TOP (1) @fn = df.name,
                                              @mb = CONVERT(INT, CEILING((df.size / 128.0) * 1.25)),
                                              @cur = CONVERT(INT, df.size / 128),
                                              @used = CONVERT(INT, FILEPROPERTY(df.name, ''SpaceUsed'') / 128),
                                              @free = CONVERT(BIGINT, vs.available_bytes / 1048576)
                              FROM sys.database_files df
                              OUTER APPLY sys.dm_os_volume_stats(DB_ID(), df.file_id) vs
                              WHERE df.type IN (0, 1)
                                AND NOT EXISTS (SELECT 1 FROM #taken r WHERE r.target_ref = CONCAT(DB_NAME(), N''.'', df.name) COLLATE Latin1_General_BIN2)
                              ORDER BY (CONVERT(FLOAT, FILEPROPERTY(df.name, ''SpaceUsed''))
                                        / NULLIF(df.size, 0)) DESC, df.file_id ASC;';
                        DECLARE @d1_exec NVARCHAR (300) = QUOTENAME(@d1_db) + N'.sys.sp_executesql';
                        EXEC @d1_exec @d1_sql,
                            N'@fn sysname OUTPUT, @mb int OUTPUT, @cur int OUTPUT, @used int OUTPUT, @free bigint OUTPUT',
                            @fn = @d1_file OUTPUT, @mb = @d1_new_mb OUTPUT, @cur = @d1_cur_mb OUTPUT,
                            @used = @d1_used_mb OUTPUT, @free = @d1_free_mb OUTPUT;
                    END;

                    SELECT @context =
                       (
                           SELECT database_name = @d1_db,
                                  file_name     = @d1_file,
                                  new_size_mb   = @d1_new_mb,
                                  current_size_mb = @d1_cur_mb,
                                  used_mb       = @d1_used_mb,
                                  disk_free_mb  = @d1_free_mb
                           FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                       );
                END
                ELSE
                BEGIN
                    SELECT TOP (1)
                           @context =
                           (
                               SELECT database_name = DB_NAME(),
                                      file_name     = df.name,
                                      -- grow by 25% (rounded up to whole MB), grow-only.
                                      new_size_mb   = CONVERT(INT, CEILING((df.size / 128.0) * 1.25)),
                                      current_size_mb = CONVERT(INT, df.size / 128),
                                      used_mb       = CONVERT(INT, FILEPROPERTY(df.name, 'SpaceUsed') / 128),
                                      disk_free_mb  = CONVERT(BIGINT, vs.available_bytes / 1048576)
                               FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                           )
                    FROM sys.database_files df
                    OUTER APPLY sys.dm_os_volume_stats(DB_ID(), df.file_id) vs
                    WHERE df.type IN (0, 1)   -- ROWS / LOG
                    ORDER BY (CONVERT(FLOAT, FILEPROPERTY(df.name, 'SpaceUsed'))
                              / NULLIF(df.size, 0)) DESC, df.file_id ASC;
                END;
            END

            -- ---- G1: failed job that is safe to repeat -> retry_job ----------
            ELSE IF @action_code = N'retry_job'
            BEGIN
                SELECT TOP (1)
                       @context =
                       (
                           SELECT job_name = j.name
                           FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                       )
                FROM msdb.dbo.sysjobs j
                CROSS APPLY (SELECT TOP (1) lr.run_status, lr.run_date, lr.run_time
                             FROM msdb.dbo.sysjobhistory lr
                             WHERE lr.job_id = j.job_id AND lr.step_id = 0
                             ORDER BY lr.instance_id DESC) h
                WHERE j.enabled = 1 AND h.run_status = 0
                  AND msdb.dbo.agent_datetime(h.run_date, h.run_time) > DATEADD(HOUR, -24, GETDATE())
                  AND ( EXISTS (SELECT 1 FROM adba.config p
                                WHERE p.config_key = N'maintenance_job_prefix' AND LEN(p.config_value) > 0
                                  AND LEFT(j.name, LEN(p.config_value + N'|') - 1) = p.config_value)
                        OR EXISTS (SELECT 1 FROM adba.config n CROSS APPLY STRING_SPLIT(n.config_value, N';') s
                                   WHERE n.config_key = N'retry_job_names' AND LTRIM(RTRIM(s.value)) = j.name) )
                  AND NOT EXISTS (SELECT 1 FROM adba.remediation_audit ra
                                  WHERE ra.sql_instance = @sql_instance
                                    AND ra.action_code = @action_code
                                    AND ra.trigger_ref = CONCAT(N'chk:', @canon_ref, N':', j.name)
                                    AND ra.started_utc > DATEADD(HOUR, -24, SYSUTCDATETIME()))
                ORDER BY msdb.dbo.agent_datetime(h.run_date, h.run_time) DESC, j.name ASC;
            END

            -- ---- H1 / D4: ask only when there is something to do -------------
            -- Without this, a finding that cannot be fixed would ask for approval again and again.
            ELSE IF @action_code = N'fix_config_drift'
            BEGIN
                DECLARE @plan NVARCHAR (MAX) = NULL;
                EXEC adba.usp_fix_config_drift @plan_only = 1, @settings = @plan OUTPUT;
                -- Shown to the person who decides, and the limit of what an approval may change.
                IF @plan IS NOT NULL SET @context = (SELECT settings = JSON_QUERY(@plan) FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
            END
            ELSE IF @action_code = N'remove_crash_dumps'
            BEGIN
                DECLARE @removable DECIMAL (28, 5) = NULL;
                EXEC adba.usp_crash_dumps @removable_gb = @removable OUTPUT;
                IF @removable > 0 SET @context = N'{}';
            END

            -- Any other linked action: dispatch with an empty context (the action's
            -- template either needs no params or will THROW on a required-NULL, which
            -- the dispatcher audits — fail safe, never silently mis-target).
            ELSE
            BEGIN
                SET @context = N'{}';
            END;

            -- Every table, index or file here was refused: there is nothing left to propose.
            IF @is_expanded = 1 AND EXISTS (SELECT 1 FROM #taken)
               AND @action_code IN (N'update_statistics', N'index_rebuild', N'grow_file')
               AND COALESCE(JSON_VALUE(@context, N'$.object_name'), JSON_VALUE(@context, N'$.file_name')) IS NULL
                SET @context = NULL;

            -- Refine the trigger_ref so idempotency is per-OBJECT, not just per-check:
            -- two different stale tables (J1) get distinct trigger_refs and dispatch
            -- independently, while the SAME table breaching every tick collapses to one.
            -- An EXPANDED per-DB check already carries its DB granularity in the base ref
            -- ('chk:<canon>:<db>') and is NOT suffixed further — the database IS the object,
            -- and 'chk:J1:<db>' is exactly the ref adba.usp_process_alerts matches per-DB.
            IF @context IS NOT NULL AND @is_expanded = 0
            BEGIN
                DECLARE @obj_key NVARCHAR (200) =
                    CONCAT_WS(N'.',
                        JSON_VALUE(@context, N'$.database_name'),
                        JSON_VALUE(@context, N'$.schema_name'),
                        JSON_VALUE(@context, N'$.object_name'),
                        JSON_VALUE(@context, N'$.index_name'),
                        JSON_VALUE(@context, N'$.file_name'),
                        JSON_VALUE(@context, N'$.job_name'));
                IF NULLIF(@obj_key, N'') IS NOT NULL
                    SET @trigger_ref = CONCAT(@trigger_ref, N':', @obj_key);
            END;

            -- =================================================================
            -- Idempotency gate: skip if this action already has an OPEN attempt
            -- for this exact trigger_ref.
            -- =================================================================
            IF @context IS NULL
                SET @skip = 1;   -- nothing live to act on
            ELSE IF EXISTS
            (
                -- a SAFE_AUTO item still queued / in flight for this object
                SELECT 1
                FROM dbo.sqlwatch_meta_action_queue q
                WHERE q.sql_instance = @sql_instance
                  AND q.action_exec_type = N'ADBA_REMEDIATE'
                  AND (q.exec_status IS NULL OR q.exec_status = 'PROCESSING' OR q.exec_status = 'RETRYING')
                  AND JSON_VALUE(q.action_exec, N'$.action_code') = @action_code
                  AND JSON_VALUE(q.action_exec, N'$.trigger_ref') = @trigger_ref
            )
                SET @skip = 1;
            ELSE IF EXISTS
            (
                -- a recent dispatch (success/deferred) for this object inside the look-back
                SELECT 1
                FROM adba.remediation_audit ra
                WHERE ra.sql_instance = @sql_instance
                  AND ra.action_code = @action_code
                  AND ra.trigger_ref = @trigger_ref
                  AND ISNULL(ra.completed_utc, ra.started_utc) > DATEADD(MINUTE, -@reopen_after_min, SYSUTCDATETIME())
                  -- a deferral made while no window was open stops counting once one opens
                  AND ( ra.outcome = N'success'
                        OR ( ra.outcome = N'deferred' AND ra.started_utc >= @windows_changed_utc
                             AND ( @window_open = 0
                                   OR EXISTS (SELECT 1 FROM adba.ufn_window_resolve(
                                                  DATEADD(MINUTE, @utc_to_local_min, ra.started_utc), NULL, N'instance') w
                                              WHERE w.is_open = 1) ) ) )
            )
                SET @skip = 1;
            ELSE IF EXISTS
            (
                -- an already-open APPROVAL incident for this action on this instance
                SELECT 1
                FROM adba.remediation_audit ra
                JOIN adba.incident inc
                    ON inc.incident_id =
                       (SELECT incident_id FROM adba.approval ap WHERE ap.approval_id = ra.approval_id)
                WHERE ra.sql_instance = @sql_instance
                  AND ra.action_code = @action_code
                  AND ra.trigger_ref = @trigger_ref
                  AND ra.approval_id IS NOT NULL
                  AND inc.status = N'open'
            )
                SET @skip = 1;
            ELSE IF EXISTS
            (
                -- a person said no to this change; asking again every few minutes helps nobody.
                -- The same change means the same target: another blocking session is a new question.
                SELECT 1
                FROM adba.change_request cr
                WHERE cr.sql_instance = @sql_instance
                  AND cr.action_code = @action_code
                  AND cr.trigger_ref = @trigger_ref
                  AND cr.closed_outcome IN (N'rejected', N'cancelled')
                  AND cr.closed_by <> N'system'
                  AND cr.closed_utc > DATEADD(DAY, -@refused_pause_days, SYSUTCDATETIME())
                  AND NOT EXISTS (SELECT k.name, JSON_VALUE(cr.params, k.name)
                                  FROM (VALUES (N'$.schema_name'), (N'$.object_name'), (N'$.index_name'), (N'$.file_name'), (N'$.job_name'),
                                               (N'$.plan_handle'), (N'$.blocker_spid'), (N'$.blocker_login_time')) k (name)
                                  EXCEPT
                                  SELECT k.name, JSON_VALUE(@context, k.name)
                                  FROM (VALUES (N'$.schema_name'), (N'$.object_name'), (N'$.index_name'), (N'$.file_name'), (N'$.job_name'),
                                               (N'$.plan_handle'), (N'$.blocker_spid'), (N'$.blocker_login_time')) k (name))
            )
                SET @skip = 1;

            IF @skip = 1
            BEGIN
                IF @debug = 1
                    PRINT CONCAT(N'[process_remediations] SKIP ', @action_code, N' ref=', @trigger_ref,
                                 N' (already open / nothing live)');
            END
            ELSE IF @debug = 1
            BEGIN
                PRINT CONCAT(N'[process_remediations] DISPATCH ', @action_code, N' ref=', @trigger_ref,
                             N' context=', @context);
            END
            ELSE
            BEGIN
                DECLARE @outcome NVARCHAR (16), @audit_id BIGINT, @approval_id BIGINT;
                EXEC adba.usp_remediation_dispatch
                    @action_code = @action_code,
                    @sql_instance = @sql_instance,
                    @trigger_ref  = @trigger_ref,
                    @context      = @context,
                    @at_local     = @at_local,
                    @outcome      = @outcome OUTPUT,
                    @audit_id     = @audit_id OUTPUT,
                    @approval_id  = @approval_id OUTPUT;
            END;
        END TRY
        BEGIN CATCH
            -- One check's context-build / dispatch failure must not abort the sweep.
            -- Log to the vendored app log and continue with the next breach.
            DECLARE @err NVARCHAR (MAX) =
                CONCAT(N'process_remediations failed for ', @action_code, N' (', @trigger_ref, N'): ',
                       ERROR_MESSAGE());
            BEGIN TRY
                EXEC dbo.usp_sqlwatch_internal_log
                    @proc_id = @@PROCID,
                    @process_stage = 'ADBA-PROCESS-REMEDIATIONS',
                    @process_message = @err,
                    @process_message_type = 'ERROR';
            END TRY
            BEGIN CATCH
                -- logging is best-effort; never let it abort the sweep.
            END CATCH;
        END CATCH;

        FETCH NEXT FROM c INTO @check_id, @canon_ref, @action_code, @status, @check_value, @base_object_name;
    END;

    CLOSE c;
    DEALLOCATE c;
END;
GO
