/*
  Seed.CheckCatalog.sql — idempotent seed of the v1 health-check catalog (domains A–J,
  docs/OPERATIONAL_CANON_v1.md §1) plus the 2026-07 catalog extension (docs/check-catalog-impl.md): domain K security defaults, domain L modern-features
  posture (version-gated ver17+), domain M CU currency, domain N Arc/Fabric change-feed
  mirroring health; and domain I (restarts, failover clusters, availability groups) with
  B4 (test restores). Included by Script.PostDeployment.sql via :r.

  This is aDBA's DETECTION BRAIN. It reuses the vendored SQLWATCH check engine rather than
  reinventing it: each check is one row in dbo.sqlwatch_config_check (the engine
  dbo.usp_sqlwatch_internal_process_checks already evaluates) plus one row in
  adba.check_meta carrying aDBA's product semantics (canon ref/domain, severity, escalation
  tier, adaptive flag + metric, linked remediation action).

  RESERVED NEGATIVE check_id RANGE: shipped aDBA checks use NEGATIVE check_ids (-101..-137)
  so a future SQLWATCH re-vendor — or an operator authoring positive-id checks — never
  collides. dbo.sqlwatch_config_check.check_id is an IDENTITY whose after-insert trigger
  trg_sqlwatch_config_check_negative_id BLOCKS manual negative inserts (it is a guard against
  operators stamping on the shipped range). Shipped-check seeding is the sanctioned exception:
  we DISABLE that one guard trigger for the duration of the seed and SET IDENTITY_INSERT ON to
  write the reserved ids, then restore both. The meta-maintenance trigger
  (trg_sqlwatch_config_check_meta_IU) stays ENABLED so dbo.sqlwatch_meta_check — which the
  engine INNER JOINs — is populated for every seeded check.

  IDEMPOTENT: a MERGE on check_id inserts missing checks and refreshes the shipped definition,
  but NEVER overwrites a row an operator has edited (user_modified=1 on the vendored side,
  user_modified=1 on adba.check_meta). Safe to run on every publish.

  DETECTION QUERIES: each check_query assigns a single scalar to @output (the engine runs it
  via sp_executesql with @output decimal(28,5) OUTPUT). Queries read live DMVs / msdb so the
  measured value is real-time and correct on Box / EC2 / Azure SQL MI; the canon signal source
  is named in adba.check_meta.signal_source. Adaptive (✅) checks read their warn/crit from the
  per-instance dynamic threshold (adba.ufn_metric_limits, ADR-012) inside the query and
  return a normalized breach score (>=1 => crit, >=warn-ratio => warn) so the vendored
  comparator (critical '>=1', warning '>=<warn>') stays simple; static (⛳) checks carry the
  canon static guard-rails directly in check_threshold_warning/critical.

  SECURITY (ADR-010): NO secrets, NO instance-specific environment values. Read-only detection
  only — no check query mutates state or touches a live user database destructively.
*/

SET NOCOUNT ON;
GO

-------------------------------------------------------------------------------
-- 0. Register THIS server so the meta FK chain holds before seeding any check.
--    The sqlwatch_config_check meta-maintenance trigger MERGEs into
--    dbo.sqlwatch_meta_check (FK -> sqlwatch_meta_server.servername), and
--    sqlwatch_meta_server has FK -> sqlwatch_config_sql_instance.sql_instance.
--    At runtime the vendored loggers register the server first; at publish time we
--    must seed the chain root->leaf or the trigger's MERGE fails the FK on a fresh
--    install. All columns default except repo_collector_is_active: the CHECK
--    chk_sqlwatch_config_sql_instance_is_active requires the LOCAL instance row to
--    have repo_collector_is_active = 0, so set it explicitly. No secrets / no env data.
-------------------------------------------------------------------------------
IF NOT EXISTS (SELECT 1 FROM [dbo].[sqlwatch_config_sql_instance] WHERE [sql_instance] = @@SERVERNAME)
    INSERT INTO [dbo].[sqlwatch_config_sql_instance] ([sql_instance], [repo_collector_is_active])
    VALUES (@@SERVERNAME, 0);
GO
IF NOT EXISTS (SELECT 1 FROM [dbo].[sqlwatch_meta_server] WHERE [servername] = @@SERVERNAME)
    INSERT INTO [dbo].[sqlwatch_meta_server] ([servername]) VALUES (@@SERVERNAME);
GO

-------------------------------------------------------------------------------
-- 1. Seed the vendored engine rows (dbo.sqlwatch_config_check) in the reserved
--    NEGATIVE id range. Disable only the negative-id GUARD trigger; keep the meta
--    trigger so dbo.sqlwatch_meta_check is maintained.
-------------------------------------------------------------------------------
DISABLE TRIGGER [dbo].[trg_sqlwatch_config_check_negative_id] ON [dbo].[sqlwatch_config_check];
GO
SET IDENTITY_INSERT [dbo].[sqlwatch_config_check] ON;
GO

;WITH catalog AS (
    SELECT * FROM (VALUES
    -- check_id, check_name, freq_min, warn, crit, check_query (assigns @output), description
    -- =========================== DOMAIN A: availability ===========================
    (-101, N'aDBA A1 Instance up / responsive', 2, NULL, N'>=1',
        N'SELECT @output = CASE WHEN (SELECT ms_ticks FROM sys.dm_os_sys_info) IS NULL THEN 1 ELSE 0 END;',
        N'A1: instance up / responsive (heartbeat). 1 = unreachable/unresponsive.'),
    (-102, N'aDBA A2 Database state', 5, NULL, N'>=1',
        N'SELECT @output = COUNT(*) FROM adba.vw_user_database WHERE state_desc <> N''ONLINE'';',
        N'A2: count of user DBs not ONLINE (suspect/recovery_pending/offline). Any => critical.'),
    -- =========================== DOMAIN B: backups ================================
    -- B1/B2/C1: 'never' scores 9999 PER DATABASE. MAX() ignores NULLs, so scoring it only on
    -- the outer total hid a never-protected database whenever another one had history. An
    -- instance with nothing in scope scores 0.
    (-103, N'aDBA B1 Full backup age (hours)', 60, N'>25', N'>49',
        N'SELECT @output = ISNULL(MAX(age_h), 0) FROM (
            SELECT age_h = ISNULL(DATEDIFF(HOUR, MAX(b.backup_finish_date), GETDATE()), 9999)
            FROM adba.vw_user_database d
            LEFT JOIN msdb.dbo.backupset b ON b.database_name = d.name AND b.type = ''D''
            WHERE d.state_desc = N''ONLINE'' AND d.takes_backups = 1
            GROUP BY d.name) x;',
        N'B1: worst full-backup age across user DBs (hours). msdb..backupset type=D.'),
    (-104, N'aDBA B2 Log backup age (hours, FULL recovery)', 30, N'>2', N'>4',
        N'SELECT @output = ISNULL(MAX(age_h), 0) FROM (
            SELECT age_h = ISNULL(DATEDIFF(HOUR, MAX(b.backup_finish_date), GETDATE()), 9999)
            FROM adba.vw_user_database d
            LEFT JOIN msdb.dbo.backupset b ON b.database_name = d.name AND b.type = ''L''
            WHERE d.state_desc = N''ONLINE'' AND d.recovery_model_desc = N''FULL'' AND d.takes_backups = 1
            GROUP BY d.name) x;',
        N'B2: worst log-backup age across FULL-recovery DBs (hours). msdb..backupset type=L.'),
    (-105, N'aDBA B3 Backup verifiable (failures)', 360, NULL, N'>=1',
        N'SELECT @output = COUNT(*) FROM msdb.dbo.backupset
          WHERE is_damaged = 1 AND backup_finish_date > DATEADD(DAY, -7, GETDATE());',
        N'B3: backups flagged damaged/unverifiable in last 7d. Any fail => critical.'),
    -- =========================== DOMAIN C: integrity =============================
    (-106, N'aDBA C1 CHECKDB age (days)', 720, N'>7', N'>14',
        N'SELECT @output = ISNULL(MAX(age_d), 0) FROM (
            SELECT age_d = ISNULL(DATEDIFF(DAY, MAX(NULLIF(CONVERT(datetime, DATABASEPROPERTYEX(d.name, ''LastGoodCheckDbTime'')), ''19000101'')), GETDATE()), 9999)
            FROM adba.vw_user_database d WHERE d.state_desc = N''ONLINE'' AND d.is_secondary = 0
            GROUP BY d.name) x;',
        N'C1: worst last-known-good DBCC CHECKDB age (days). DATABASEPROPERTYEX LastGoodCheckDbTime.'),
    (-107, N'aDBA C2 Corruption detected', 5, NULL, N'>=1',
        N'SELECT @output = (SELECT COUNT(*) FROM msdb.dbo.suspect_pages WHERE event_type IN (1,2,3));',
        N'C2: suspect_pages rows (823/824/825 errors). Any => EMERGENCY. Never auto-repair.'),
    -- =========================== DOMAIN D: space (ADAPTIVE) ======================
    -- Adaptive: adba.usp_metric_check measures the metric, compares it with this instance's
    -- thresholds (adba.ufn_metric_limits) and returns a breach score (1 => beyond crit).
    -- D1 (-108) is now a per-DB FAN-OUT template (Section 1b) — it is no longer a single
    -- negative-id row here; the expand engine materialises one positive-id check per user DB.
    (-109, N'aDBA D2 Disk/volume free', 15, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''volume_free_space_pct'', @lookback_minutes = 0, @output = @output OUTPUT;',
        N'D2: min OS-volume free %% (LOW bad); pinned at 15/7 by default. dm_os_volume_stats.'),
    (-110, N'aDBA D3 tempdb pressure', 5, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''tempdb_used_bytes'', @lookback_minutes = 0, @output = @output OUTPUT;',
        N'D3: tempdb reserved bytes vs its baseline (HIGH bad). dm_db_file_space_usage.'),
    -- =========================== DOMAIN E: perf/waits (ADAPTIVE) =================
    (-111, N'aDBA E1 Wait-stat regression', 5, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''wait_rate_pagelatch_ms'', @lookback_minutes = 10, @output = @output OUTPUT;',
        N'E1: PAGELATCH wait ms per minute vs its baseline (HIGH bad). dm_os_wait_stats, change between samples.'),
    (-112, N'aDBA E2 Plan regression / bad plans', 10, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''proc_avg_duration_us'', @lookback_minutes = 15, @output = @output OUTPUT;',
        N'E2: worst avg elapsed time of recently run queries vs its baseline (HIGH bad). dm_exec_query_stats.'),
    (-113, N'aDBA E3 PLE / memory pressure', 5, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''ple_seconds'', @lookback_minutes = 0, @output = @output OUTPUT;',
        N'E3: Page Life Expectancy vs its baseline (LOW bad); 300 s until the baseline is mature. perf counters.'),
    -- =========================== DOMAIN F: blocking (ADAPTIVE) ===================
    (-114, N'aDBA F1 Blocking chains (lead-blocker ms)', 2, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''lead_blocker_seconds'', @lookback_minutes = 0, @output = @output OUTPUT;',
        N'F1: longest blocked-task wait (ms) vs its baseline, never below 30000 warn / 120000 crit. dm_os_waiting_tasks.'),
    (-115, N'aDBA F2 Deadlocks', 15, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''deadlock_rate'', @lookback_minutes = 20, @output = @output OUTPUT;',
        N'F2: deadlocks between two samples vs its baseline (HIGH bad). perf counter Number of Deadlocks/sec.'),
    -- =========================== DOMAIN G: agent jobs ===========================
    (-116, N'aDBA G1 Agent job failures', 10, NULL, N'>=1',
        N'SELECT @output = COUNT(*) FROM msdb.dbo.sysjobhistory h
          WHERE h.step_id = 0 AND h.run_status = 0
            AND NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobhistory later
                            WHERE later.job_id = h.job_id AND later.step_id = 0 AND later.instance_id > h.instance_id)
            AND msdb.dbo.agent_datetime(h.run_date, h.run_time) > DATEADD(HOUR, -24, GETDATE());',
        N'G1: jobs whose last run failed, in the last 24h. msdb job history. Clears when the job next succeeds.'),
    (-117, N'aDBA G2 Long-running / hung jobs', 5, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''job_run_duration_s'', @lookback_minutes = 0, @output = @output OUTPUT;',
        N'G2: longest currently-running job (s) vs its baseline (HIGH bad). sysjobactivity.'),
    -- =========================== DOMAIN H: config drift =========================
    (-118, N'aDBA H1 Config drift (best-practice)', 720, N'>=1', N'>=3',
        N'SELECT @output =
            (CASE WHEN (SELECT value_in_use FROM sys.configurations WHERE name = ''max degree of parallelism'') = 0 THEN 1 ELSE 0 END)
          + (CASE WHEN (SELECT value_in_use FROM sys.configurations WHERE name = ''cost threshold for parallelism'') = 5 THEN 1 ELSE 0 END)
          + (SELECT COUNT(CASE WHEN d.is_auto_shrink_on = 1 OR d.is_auto_close_on = 1 THEN 1 END)
                  + COUNT(CASE WHEN d.page_verify_option_desc <> N''CHECKSUM'' THEN 1 END)
             FROM sys.databases d JOIN adba.vw_user_database u ON u.database_id = d.database_id
             WHERE d.state_desc = N''ONLINE'' AND d.is_read_only = 0 AND u.is_secondary = 0);',
        N'H1: count of best-practice deviations (MAXDOP=0, cost-threshold=5, auto-shrink/close, non-CHECKSUM page verify).'),
    -- =========================== DOMAIN J: stats/index (ADAPTIVE) ===============
    -- J1 (-119) and J2 (-120) are now per-DB FAN-OUT templates (Section 1b) — they are no
    -- longer single negative-id rows here; the expand engine materialises one positive-id
    -- check per is_current=1 user DB, scoped to that database.
    (-121, N'aDBA J3 Missing / unused indexes', 1440, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''missing_index_impact'', @lookback_minutes = 0, @output = @output OUTPUT;',
        N'J3: top missing-index avg_user_impact vs its baseline (advisory). missing-index DMVs.'),
    -- ============ DOMAIN K: security defaults (2026-07 catalog extension) =========
    -- All static ⛳, detection-only. K2/K3 read the DMV-exposed instance registry
    -- (sys.dm_server_registry — official network-config surface) and are gated to
    -- box/EC2 editions: on PaaS (MI, EngineEdition 8) encryption is platform-enforced,
    -- so they return OK/not-applicable instead of erroring on a missing DMV.
    (-122, N'aDBA K1 Certificate expiry (server/endpoint)', 1440, N'>=0.5', N'>=1',
        N'SET @output = 0;
          BEGIN TRY
            DECLARE @score decimal(9,5);
            SELECT @score = MAX(s.score)
              FROM master.sys.certificates c
              CROSS APPLY adba.ufn_cert_expiry_score(DATEDIFF(DAY, GETDATE(), c.expiry_date)) s
              WHERE c.expiry_date IS NOT NULL
                AND (c.name NOT LIKE N''##%''
                     OR c.certificate_id IN (SELECT e.certificate_id FROM master.sys.database_mirroring_endpoints e WHERE e.certificate_id <> 0
                                             UNION ALL
                                             SELECT sb.certificate_id FROM master.sys.service_broker_endpoints sb WHERE sb.certificate_id <> 0));
            SET @output = ISNULL(@score, 0);
          END TRY
          BEGIN CATCH
            SET @output = 0; -- fail-quiet: an unreadable/odd certificate catalog must never breach.
          END CATCH;',
        N'K1: nearest server/endpoint certificate expiry in master (## system certs only when endpoint-bound). 1 = expired/<=30d, 0.5 = <=90d.'),
    (-123, N'aDBA K2 Forced encryption off (TDS posture)', 1440, NULL, N'>=1',
        N'SET @output = 0;
          BEGIN TRY
            IF CONVERT(int, SERVERPROPERTY(''EngineEdition'')) IN (1,2,3,4)
            BEGIN
              DECLARE @force bit;
              EXEC adba.usp_network_encryption @force_encryption = @force OUTPUT;
              SET @output = CASE WHEN @force = 0 THEN 1 ELSE 0 END;
            END;
          END TRY
          BEGIN CATCH
            SET @output = 0; -- fail-quiet: e.g. no VIEW SERVER STATE, or the settings cannot be read on this host.
          END CATCH;',
        N'K2: Force Encryption not enabled (adba.usp_network_encryption: registry on Windows, mssql.conf on Linux). PaaS/MI returns OK (platform-enforced TLS).'),
    (-124, N'aDBA K3 Self-signed TLS certificate in use', 1440, NULL, N'>=1',
        N'SET @output = 0;
          BEGIN TRY
            IF CONVERT(int, SERVERPROPERTY(''EngineEdition'')) IN (1,2,3,4)
            BEGIN
              DECLARE @cert bit;
              EXEC adba.usp_network_encryption @has_certificate = @cert OUTPUT;
              SET @output = CASE WHEN @cert = 0 THEN 1 ELSE 0 END;
            END;
          END TRY
          BEGIN CATCH
            SET @output = 0; -- fail-quiet: e.g. no VIEW SERVER STATE, or the settings cannot be read on this host.
          END CATCH;',
        N'K3: no CA-issued certificate configured for TDS (adba.usp_network_encryption: registry on Windows, mssql.conf on Linux) -> auto-generated self-signed cert in use.'),
    (-125, N'aDBA K4 Weak authentication mode', 1440, N'>=1', N'>=2',
        N'SET @output = 0;
          BEGIN TRY
            -- SQL Server on Linux always runs in mixed mode; there is no setting to turn it off.
            DECLARE @mixed bit = CASE WHEN CONVERT(int, SERVERPROPERTY(''IsIntegratedSecurityOnly'')) = 0
                                       AND NOT EXISTS (SELECT 1 FROM sys.dm_os_host_info WHERE host_platform = N''Linux'')
                                      THEN 1 ELSE 0 END;
            DECLARE @sa bit = ISNULL((SELECT CASE WHEN is_disabled = 0 THEN 1 ELSE 0 END
                                      FROM master.sys.sql_logins WHERE principal_id = 1), 0);
            SELECT @output = s.score FROM adba.ufn_auth_mode_score(@mixed, @sa) s;
          END TRY
          BEGIN CATCH
            SET @output = 0; -- fail-quiet: never breach on an unreadable login catalog.
          END CATCH;',
        N'K4: weak-auth posture score: +1 mixed-mode authentication (Windows only; Linux has no other mode), +1 built-in sa principal enabled. SERVERPROPERTY + sys.sql_logins.'),
    -- ========= DOMAIN L: modern-features posture (version-gated, ver17+) ==========
    -- ver17-only surfaces live INSIDE nested sp_executesql behind a ProductMajorVersion
    -- gate so the outer batch always compiles: older instances return OK/not-applicable,
    -- never a check error.
    (-126, N'aDBA L1 Optimized locking not enabled (ver17)', 1440, N'>=0.5', N'>=1',
        N'SET @output = 0;
          BEGIN TRY
            DECLARE @major int = TRY_CONVERT(int, CONVERT(nvarchar(8), SERVERPROPERTY(''ProductMajorVersion'')));
            IF @major >= 17
            BEGIN
              DECLARE @off int;
              EXEC sys.sp_executesql
                N''SELECT @n = COUNT(*) FROM sys.databases
                   WHERE database_id > 4 AND state_desc = N''''ONLINE'''' AND is_optimized_locking_on = 0'',
                N''@n int OUTPUT'', @n = @off OUTPUT;
              SET @output = CASE WHEN ISNULL(@off, 0) > 0 THEN 0.5 ELSE 0 END;
            END;
          END TRY
          BEGIN CATCH
            SET @output = 0; -- fail-quiet: never breach on an unreadable sys.databases read.
          END CATCH;',
        N'L1: SQL 2025+ advisory: user DBs not yet on optimized locking (prereq: ADR). Older versions return OK (not applicable).'),
    (-127, N'aDBA L2 tempdb RG space governance (ver17)', 60, N'>=0.5', N'>=1',
        N'SET @output = 0;
          BEGIN TRY
            DECLARE @major int = TRY_CONVERT(int, CONVERT(nvarchar(8), SERVERPROPERTY(''ProductMajorVersion'')));
            IF @major >= 17
            BEGIN
              DECLARE @viol bigint, @limits int, @rg int;
              EXEC sys.sp_executesql
                N''SELECT @v = SUM(ISNULL(total_tempdb_data_limit_violation_count, 0)) FROM sys.dm_resource_governor_workload_groups;
                   SELECT @l = COUNT(*) FROM sys.resource_governor_workload_groups
                     WHERE group_max_tempdb_data_mb IS NOT NULL OR group_max_tempdb_data_percent IS NOT NULL;
                   SELECT @e = CONVERT(int, is_enabled) FROM sys.resource_governor_configuration;'',
                N''@v bigint OUTPUT, @l int OUTPUT, @e int OUTPUT'', @v = @viol OUTPUT, @l = @limits OUTPUT, @e = @rg OUTPUT;
              SET @output = CASE WHEN ISNULL(@viol, 0) > 0 THEN 1.0
                               WHEN ISNULL(@limits, 0) = 0 OR ISNULL(@rg, 0) = 0 THEN 0.5
                               ELSE 0 END;
            END;
          END TRY
          BEGIN CATCH
            SET @output = 0; -- fail-quiet: never breach on an unreadable Resource Governor read.
          END CATCH;',
        N'L2: SQL 2025+ tempdb RG space limits: 1 = limit violations (error 1138) since restart/stats-reset, 0.5 = no limits configured (off-by-default advisory).'),
    -- ROOT CAUSE (found by CI bisection across 6 throwaway draft PRs, live on a real SQL Server
    -- 2022 container -- see docs/check-catalog-impl.md domain L for the full writeup): an earlier
    -- L3 draft read sys.database_scoped_configurations PER-DATABASE via a cross-database
    -- QUOTENAME(@db)+'.sys.sp_executesql' EXEC (the exact pattern D1/J1/J2/N1 use successfully).
    -- For L3 specifically that EXEC form triggers a severity-16+ error which, under XACT_ABORT ON
    -- (tSQLt''s per-test transaction wrapper), DOOMS the whole transaction even though L3''s own
    -- TRY/CATCH caught it -- confirmed by bisecting the cursor away, the target catalog view away,
    -- and finally the whole EXEC mechanism away (a trivial body passes cleanly). Rather than keep
    -- guessing at the exact trigger with no local SQL Server available (source-only constraint),
    -- L3 is SCOPED DOWN to the CURRENT (connection) database only -- a plain, non-dynamic,
    -- same-database read with no cross-DB EXEC at all. This is an honest, deliberate cut (L3 was
    -- never part of the D1/J1/J2 per-DB fan-out system to begin with): it still answers the canon
    -- question ("is a preview feature on anywhere it could bite you") for the database aDBA is
    -- installed into, and avoids a proven-unsafe cross-DB mechanism entirely.
    -- TRUE ROOT CAUSE (found by a further bisection round after the current-DB scope-down still
    -- failed identically): sys.database_scoped_configurations.value is sql_variant -- it mixes
    -- ints (MAXDOP), bits (PARAMETER_SNIFFING, IDENTITY_CACHE, ...) and other types across rows.
    -- CONVERT(int, value) evaluated in a WHERE clause is NOT guaranteed to short-circuit AFTER the
    -- name=''PREVIEW_FEATURES'' predicate (the optimizer may apply it to every row), so it can hit
    -- a non-numeric value on an unrelated row and throw -- exactly the severity-16+, XACT_ABORT-
    -- doomed error the earlier drafts hit, regardless of the cross-DB/cursor mechanics that had
    -- been (wrongly) blamed first. Fixed with TRY_CONVERT (never throws, yields NULL instead) and
    -- an outer scalar-subquery pattern that resolves PREVIEW_FEATURES''s value only, so no row''s
    -- conversion failure is even attempted for any other config key.
    (-128, N'aDBA L3 Preview features enabled in production', 1440, NULL, N'>=1',
        N'SET @output = 0;
          BEGIN TRY
            DECLARE @pf_value sql_variant = (SELECT value FROM sys.database_scoped_configurations WHERE name = N''PREVIEW_FEATURES'');
            SET @output = CASE WHEN TRY_CONVERT(int, @pf_value) = 1 THEN 1 ELSE 0 END;
          END TRY
          BEGIN CATCH
            SET @output = 0; -- fail-quiet: never breach on an unreadable database-scoped config read.
          END CATCH;',
        N'L3: PREVIEW_FEATURES scoped config ON in the CURRENT (aDBA connection) database (gates vector/DiskANN, AI functions, CES; MS: not for production). Pre-2025 versions carry no such row -> OK. Scoped to the current DB only (sys.database_scoped_configurations is current-database-only; see docs/check-catalog-impl.md).'),
    -- =========================== DOMAIN M: CU currency ============================
    (-129, N'aDBA M1 Cumulative Update currency', 1440, N'>=1', N'>=4',
        N'SET @output = 0;
          BEGIN TRY
            DECLARE @major int = TRY_CONVERT(int, CONVERT(nvarchar(8), SERVERPROPERTY(''ProductMajorVersion'')));
            DECLARE @lvl nvarchar(128) = CONVERT(nvarchar(128), SERVERPROPERTY(''ProductUpdateLevel''));
            SELECT @output = l.cus_behind FROM adba.ufn_cu_lag(@major, @lvl) l;
          END TRY
          BEGIN CATCH
            SET @output = 0; -- fail-quiet: never breach on an unreadable version/reference read.
          END CATCH;',
        N'M1: CUs behind the latest known for this major version (adba.cu_reference static seed, refreshed per aDBA release, no call-home). Unknown/uncatalogued version -> 0 (no claim).'),
    -- ====== DOMAIN N: Arc / Fabric-mirroring change-feed health (ver17+) ==========
    -- Verified surface (docs/check-catalog-impl.md domain N): sys.databases.is_data_lake_replication_enabled
    -- (Fabric mirroring flag) is a SQL Server 2025 (ver17)+ / Azure SQL column -- confirmed live by
    -- CI on a SQL Server 2022 (major 16) container: "Invalid column name" even though the read was
    -- inside an IF @major>=... runtime branch, because a DIRECT (non-dynamic) reference to a real
    -- catalog view binds its column list at PARSE time, before the branch is ever evaluated (unlike
    -- an unresolvable object name). L1/L2 avoid this by nesting their ver17+ reads inside a STRING
    -- LITERAL passed to sp_executesql (deferred parsing) -- N1 now does the same: the enablement
    -- scan AND the per-DB change-feed read both run through sp_executesql so nothing outside the
    -- @major>=17 gate is parsed against a column/DMV that may not exist on this engine. There is no
    -- "is_change_feed_enabled" catalog column -- only is_data_lake_replication_enabled is a real,
    -- documented signal, so that is the only enablement flag this check trusts. sys.dm_change_feed_errors
    -- is a DATABASE-scoped DMV, so it is read INSIDE each mirrored database''s own context (the
    -- D1/J1/J2 cross-DB lesson: a bare 3-part/unqualified read from the product DB does not
    -- resolve), fail-quiet per DB via TRY/CATCH.
    (-130, N'aDBA N1 Change feed / Fabric mirroring errors', 15, N'>=0.5', N'>=1',
        N'SET @output = 0;
          BEGIN TRY
            DECLARE @major int = TRY_CONVERT(int, CONVERT(nvarchar(8), SERVERPROPERTY(''ProductMajorVersion'')));
            IF @major >= 17
            BEGIN
              DECLARE @errs int = 0, @db sysname, @cnt int, @cmd nvarchar(300);
              DECLARE @mirrored TABLE (name sysname);
              INSERT INTO @mirrored (name)
              EXEC sys.sp_executesql
                N''SELECT name FROM sys.databases
                   WHERE database_id > 4 AND state_desc = N''''ONLINE'''' AND is_data_lake_replication_enabled = 1;'';
              DECLARE dbs CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM @mirrored;
              OPEN dbs;
              FETCH NEXT FROM dbs INTO @db;
              WHILE @@FETCH_STATUS = 0
              BEGIN
                -- Re-check existence/ONLINE immediately before the 3-part EXEC (not just at the
                -- enablement scan): a 3-part reference to a DB dropped/offline since would DOOM
                -- the whole batch under XACT_ABORT ON even inside TRY/CATCH (same hazard
                -- usp_process_remediations documents for J1/J2, and L3 above).
                IF DB_ID(@db) IS NOT NULL AND DATABASEPROPERTYEX(@db, ''Status'') = ''ONLINE''
                BEGIN
                  SET @cmd = QUOTENAME(@db) + N''.sys.sp_executesql'';
                  BEGIN TRY
                    EXEC @cmd N''SELECT @c = COUNT(*) FROM sys.dm_change_feed_errors;'',
                      N''@c int OUTPUT'', @c = @cnt OUTPUT;
                    SET @errs = @errs + ISNULL(@cnt, 0);
                  END TRY
                  BEGIN CATCH
                    SET @cnt = 0; -- unreadable/mid-drop DB: fail-quiet, no false breach
                  END CATCH;
                END;
                FETCH NEXT FROM dbs INTO @db;
              END;
              CLOSE dbs; DEALLOCATE dbs;
              SET @output = CASE WHEN @errs > 0 THEN 1.0 ELSE 0 END;
            END;
          END TRY
          BEGIN CATCH
            IF CURSOR_STATUS(''local'',''dbs'') >= -1
            BEGIN
              IF CURSOR_STATUS(''local'',''dbs'') > -1 CLOSE dbs;
              DEALLOCATE dbs;
            END;
            SET @output = 0; -- fail-quiet: never breach on an unexpected per-instance failure.
          END CATCH;',
        N'N1: for DBs with Fabric mirroring enabled (sys.databases.is_data_lake_replication_enabled, SQL Server 2025+), recent change-feed errors read per-DB (sys.dm_change_feed_errors is database-scoped). No mirrored DB / pre-2025 -> OK (not applicable).'),
    -- =========================== B4 + DOMAIN I: test restores, failover ===========
    (-131, N'aDBA B4 Test restore (days)', 60, NULL, N'>60',
        N'SELECT @output = ISNULL(MAX(CASE WHEN last_outcome = N''failed'' THEN 9999 ELSE days_since_pass END), 0)
          FROM adba.vw_restore_test_status WHERE in_scope = 1;',
        N'B4: days since a backup of each database was last restored and checked; 9999 = the last test failed. 0 while test restores are switched off.'),
    (-132, N'aDBA I1 Restart or failover', 5, N'>=1', N'>=2',
        N'SELECT @output = ISNULL(MAX(CASE event_type WHEN N''failover'' THEN 2 WHEN N''restart'' THEN 1 END), 0)
          FROM adba.availability_event
          WHERE sql_instance = CONVERT(VARCHAR (32), SERVERPROPERTY(''ServerName''))
            AND event_type IN (N''failover'', N''restart'') AND recorded_utc > DATEADD(MINUTE, -60, SYSUTCDATETIME());',
        N'I1: 1 = SQL Server restarted, 2 = it failed over to another server, noticed in the last hour. adba.availability_event.'),
    (-133, N'aDBA I2 Cluster member down', 5, NULL, N'>=1',
        N'SELECT @output = COUNT(*) FROM adba.vw_cluster_member WHERE is_up = 0;',
        N'I2: cluster servers and witnesses that are down or paused. Failover may not work. 0 on a stand-alone server.'),
    (-134, N'aDBA I3 Availability group health', 5, N'>=1', N'>=2',
        N'SELECT @output = ISNULL(MAX(CASE WHEN is_connected = 0 OR is_suspended = 1 OR health = 0 THEN 2
                                           WHEN health = 1 THEN 1 ELSE 0 END), 0) FROM adba.vw_replica_database;',
        N'I3: 2 = a replica is disconnected, suspended or not healthy; 1 = partly healthy. 0 without availability groups.'),
    (-135, N'aDBA I4 Availability group lag (seconds)', 5, N'>300', N'>900',
        N'SELECT @output = ISNULL(MAX(lag_seconds), 0) FROM adba.vw_replica_database;',
        N'I4: how far the slowest secondary copy is behind the primary, in seconds. 0 without availability groups.'),
    -- =========================== crash dumps ======================================
    (-136, N'aDBA A3 SQL Server crash dumps written', 60, N'>=1', N'>=3',
        N'DECLARE @n int; EXEC adba.usp_crash_dumps @recent_count = @n OUTPUT; SET @output = @n;',
        N'A3: crash dumps SQL Server wrote in the last 7 days. Each one is a crash or a serious internal error.'),
    (-137, N'aDBA D4 Space used by crash dumps (GB)', 720, N'>5', N'>20',
        N'EXEC adba.usp_crash_dumps @removable_gb = @output OUTPUT;',
        N'D4: space used by SQL Server crash dumps, in GB. SQL Server never removes them.')
    ) AS c(check_id, check_name, freq, warn, crit, query, descr)
)
MERGE [dbo].[sqlwatch_config_check] AS tgt
USING catalog AS src
    ON tgt.check_id = src.check_id
WHEN NOT MATCHED BY TARGET THEN
    INSERT (check_id, check_name, check_description, check_query, check_frequency_minutes,
            check_threshold_warning, check_threshold_critical, check_enabled, use_baseline)
    VALUES (src.check_id, src.check_name, src.descr, src.query, src.freq,
            src.warn, src.crit, 1, 0)
-- refresh the SHIPPED definition unless an operator has edited this row.
WHEN MATCHED AND ISNULL(tgt.user_modified, 0) = 0 THEN
    UPDATE SET tgt.check_name = src.check_name,
               tgt.check_description = src.descr,
               tgt.check_query = src.query,
               tgt.check_frequency_minutes = src.freq,
               tgt.check_threshold_warning = src.warn,
               tgt.check_threshold_critical = src.crit;
GO

SET IDENTITY_INSERT [dbo].[sqlwatch_config_check] OFF;
GO
ENABLE TRIGGER [dbo].[trg_sqlwatch_config_check_negative_id] ON [dbo].[sqlwatch_config_check];
GO

-------------------------------------------------------------------------------
-- 1b. Seed the per-DB FAN-OUT TEMPLATES (expand_by='Database') for D1/J1/J2.
--     The vendored dbo.usp_sqlwatch_internal_expand_checks (run as SQLWATCH-INTERNAL-CONFIG
--     job step 8) materialises ONE positive-id dbo.sqlwatch_config_check per is_current=1
--     user DB on the LOCAL instance (config 19 'Expand Checks by SQL Instance' defaults 0),
--     substituting {DATABASE} in check_name/check_description/check_query and stamping
--     base_object_type='Database', base_object_name=<db>, check_template_id=<this template>.
--     adba.check_meta (Section 2 below) bridges those positive ids back to canon semantics via
--     check_template_id, and adba.usp_process_alerts resolves meta through that bridge.
--
--     The {DATABASE} token is replaced with the BARE database name (the expand proc does no
--     quoting), so every interpolated identifier is QUOTENAME'd here at the point of use to
--     stay injection-safe and tolerate odd DB names. Each query assigns a single scalar to
--     @output (the engine runs it via sp_executesql with @output decimal(28,5) OUTPUT) and is
--     strictly READ-ONLY — DMVs / catalog views only. NO secrets, NO env values.
--
--     Idempotent: MERGE on check_name (the template PK). The shipped definition is refreshed
--     unless an operator has set user_modified=1. This block runs AFTER Section 1's
--     IDENTITY_INSERT-OFF (a different table) and BEFORE Section 2 so the template ids exist
--     for the meta bridge OUTER APPLY.
-------------------------------------------------------------------------------
;WITH tmpl AS (
    SELECT * FROM (VALUES
    -- check_name (with {DATABASE} token), freq_min, warn, crit, check_query, description
    (N'aDBA D1 Data/log free space {DATABASE}', 15, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''db_free_space_pct'', @database_name = N''{DATABASE}'', @lookback_minutes = 0, @output = @output OUTPUT;',
        N'D1: least room left in any {DATABASE} file, counting space it can grow into (LOW bad); pinned at 20/10 by default.'),
    (N'aDBA J1 Stats staleness {DATABASE}', 60, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''stats_mod_ratio'', @database_name = N''{DATABASE}'', @lookback_minutes = 0, @output = @output OUTPUT;',
        N'J1: worst stats modification_counter in {DATABASE} vs its baseline (HIGH bad). dm_db_stats_properties.'),
    (N'aDBA J2 Index fragmentation / health {DATABASE}', 1440, N'>=0.5', N'>=1',
        N'EXEC adba.usp_metric_check @metric_key = N''index_frag_pct'', @database_name = N''{DATABASE}'', @lookback_minutes = 2880, @output = @output OUTPUT;',
        N'J2: worst index avg fragmentation %% in {DATABASE} (page_count>1000) vs its baseline, from the daily sample.')
    ) AS t(check_name, freq, warn, crit, query, descr)
)
MERGE [dbo].[sqlwatch_config_check_template] AS tgt
USING tmpl AS src
    ON tgt.check_name = src.check_name
WHEN NOT MATCHED BY TARGET THEN
    INSERT (check_name, check_description, check_query, check_frequency_minutes,
            check_threshold_warning, check_threshold_critical, check_enabled, ignore_flapping,
            expand_by, user_modified, template_enabled, use_baseline)
    VALUES (src.check_name, src.descr, src.query, src.freq, src.warn, src.crit, 1, 0,
            N'Database', 0, 1, 0)
WHEN MATCHED AND ISNULL(tgt.user_modified, 0) = 0 THEN
    UPDATE SET tgt.check_description = src.descr,
               tgt.check_query = src.query,
               tgt.check_frequency_minutes = src.freq,
               tgt.check_threshold_warning = src.warn,
               tgt.check_threshold_critical = src.crit,
               tgt.check_enabled = 1,
               tgt.ignore_flapping = 0,
               tgt.expand_by = N'Database',
               tgt.template_enabled = 1,
               tgt.use_baseline = 0;
GO

-------------------------------------------------------------------------------
-- 2. Seed adba.check_meta — aDBA semantics per check. escalation_tier is taken
--    from the canon §3 mapping (adba.ufn_severity_to_tier) so tier == severity's
--    canonical tier on every shipped row. NEVER overwrite an operator-edited row.
-------------------------------------------------------------------------------
;WITH meta AS (
    SELECT m.*, t.escalation_tier, tpl.check_template_id
    FROM (VALUES
    -- check_id, canon_ref, domain, severity, is_adaptive, adaptive_metric_key, action_code, detects, signal_source
    (-101, 'A1', 'A', N'Emergency', 0, NULL,                       NULL,
        N'Service down, login storms', N'heartbeat, sys.dm_os_sys_info'),
    (-102, 'A2', 'A', N'Critical',  0, NULL,                       NULL,
        N'DB not ONLINE / suspect / unexpected read-only', N'sys.databases.state_desc'),
    (-103, 'B1', 'B', N'Critical',  0, NULL,                       N'run_backup',
        N'Recoverability gap (full backup overdue)', N'msdb..backupset'),
    (-104, 'B2', 'B', N'Critical',  0, NULL,                       N'run_backup',
        N'Log chain / log growth risk (log backup overdue)', N'msdb..backupset'),
    (-105, 'B3', 'B', N'Critical',  0, NULL,                       NULL,
        N'Untested / failed (damaged) backups', N'msdb..backupset is_damaged / Ola log'),
    (-106, 'C1', 'C', N'Warning',   0, NULL,                       N'run_checkdb',
        N'Undetected corruption (CHECKDB overdue)', N'DATABASEPROPERTYEX LastGoodCheckDbTime'),
    (-107, 'C2', 'C', N'Emergency', 0, NULL,                       N'repair_corruption',
        N'Page / consistency errors', N'suspect_pages, errorlog 823/824/825'),
    (-108, 'D1', 'D', N'Critical',  1, N'db_free_space_pct',       N'grow_file',
        N'Out-of-space outage (data/log file)', N'dm_db_file_space_usage / file size'),
    (-109, 'D2', 'D', N'Critical',  1, N'volume_free_space_pct',   NULL,
        N'Volume full', N'sys.dm_os_volume_stats / Azure Monitor on MI'),
    (-110, 'D3', 'D', N'Warning',   1, N'tempdb_used_bytes',       NULL,
        N'tempdb contention / runaway', N'tempdb usage, waits'),
    (-111, 'E1', 'E', N'Warning',   1, N'wait_rate_pagelatch_ms',  NULL,
        N'Emerging perf problem (wait-stat regression)', N'dm_os_wait_stats vs baseline'),
    (-112, 'E2', 'E', N'Warning',   1, N'proc_avg_duration_us',    N'clear_single_plan',
        N'Query slowdowns (plan regression)', N'query/procedure stats'),
    (-113, 'E3', 'E', N'Warning',   1, N'ple_seconds',             NULL,
        N'Memory starvation', N'perf counters (PLE)'),
    (-114, 'F1', 'F', N'Warning',   1, N'lead_blocker_seconds',    N'kill_blocker',
        N'Lead-blocker stalls', N'XE blockers / dm_os_waiting_tasks'),
    (-115, 'F2', 'F', N'Warning',   1, N'deadlock_rate',           NULL,
        N'Aborted transactions (deadlocks)', N'XE deadlock graph'),
    (-116, 'G1', 'G', N'Warning',   0, NULL,                       N'retry_job',
        N'Maintenance / ETL not running (job failures)', N'msdb job history'),
    (-117, 'G2', 'G', N'Warning',   1, N'job_run_duration_s',      NULL,
        N'Stuck maintenance (long-running / hung jobs)', N'msdb sysjobactivity'),
    (-118, 'H1', 'H', N'Warning',   0, NULL,                       N'fix_config_drift',
        N'Config drift (MAXDOP, cost threshold, auto-shrink/close, page verify)', N'sys.configurations, DB options'),
    (-119, 'J1', 'J', N'Warning',   1, N'stats_mod_ratio',         N'update_statistics',
        N'Bad cardinality -> slow plans (stale stats)', N'sys.dm_db_stats_properties'),
    (-120, 'J2', 'J', N'Warning',   1, N'index_frag_pct',          N'index_rebuild',
        N'Scans / bloat (fragmentation)', N'index physical stats'),
    (-121, 'J3', 'J', N'Info',      1, N'missing_index_impact',    NULL,
        N'Tuning opportunities (missing / unused indexes)', N'missing-index + usage DMVs'),
    -- ---- 2026-07 catalog extension: domains K (security defaults), L (modern-features
    -- posture, ver17+ version-gated), M (CU currency), N (Arc/Fabric-mirroring health).
    -- All static (is_adaptive=0), detection-only (action_code NULL).
    (-122, 'K1', 'K', N'Warning',   0, NULL,                       NULL,
        N'Certificate expiry (server / endpoint-bound)', N'master.sys.certificates'),
    (-123, 'K2', 'K', N'Warning',   0, NULL,                       NULL,
        N'Force Encryption not enabled (TDS posture)', N'sys.dm_server_registry; mssql.conf on Linux'),
    (-124, 'K3', 'K', N'Warning',   0, NULL,                       NULL,
        N'Self-signed (non-CA) TLS certificate in use', N'sys.dm_server_registry; mssql.conf on Linux'),
    (-125, 'K4', 'K', N'Warning',   0, NULL,                       NULL,
        N'Weak authentication mode (mixed-mode / sa enabled)', N'SERVERPROPERTY, sys.sql_logins'),
    (-126, 'L1', 'L', N'Info',      0, NULL,                       NULL,
        N'Optimized locking not enabled (ver17+ advisory)', N'sys.databases.is_optimized_locking_on'),
    (-127, 'L2', 'L', N'Warning',   0, NULL,                       NULL,
        N'tempdb Resource Governor space limits absent or violated (ver17+)', N'sys.dm_resource_governor_workload_groups'),
    (-128, 'L3', 'L', N'Warning',   0, NULL,                       NULL,
        N'Preview features (PREVIEW_FEATURES) enabled in a production database', N'sys.database_scoped_configurations'),
    (-129, 'M1', 'M', N'Warning',   0, NULL,                       NULL,
        N'Instance is behind the latest known Cumulative Update', N'SERVERPROPERTY + adba.cu_reference'),
    (-130, 'N1', 'N', N'Warning',   0, NULL,                       NULL,
        N'Fabric-mirroring / change-feed replication errors', N'sys.databases.is_data_lake_replication_enabled + sys.dm_change_feed_errors'),
    -- ---- B4 test restores and domain I (failover clusters, availability groups).
    (-131, 'B4', 'B', N'Critical',  0, NULL,                       NULL,
        N'A backup could not be restored, or has not been tested', N'adba.restore_test'),
    (-132, 'I1', 'I', N'Warning',   0, NULL,                       NULL,
        N'SQL Server restarted or failed over', N'adba.availability_event'),
    (-133, 'I2', 'I', N'Critical',  0, NULL,                       NULL,
        N'A cluster server or witness is down', N'dm_os_cluster_nodes, dm_hadr_cluster_members'),
    (-134, 'I3', 'I', N'Critical',  0, NULL,                       NULL,
        N'An availability group copy is not protected', N'dm_hadr_*_replica_states'),
    (-135, 'I4', 'I', N'Warning',   0, NULL,                       NULL,
        N'An availability group copy is falling behind', N'dm_hadr_database_replica_states'),
    -- ---- crash dumps.
    (-136, 'A3', 'A', N'Critical',  0, NULL,                       NULL,
        N'SQL Server is crashing or hitting serious internal errors', N'crash dumps in the error log folder'),
    (-137, 'D4', 'D', N'Warning',   0, NULL,                       N'remove_crash_dumps',
        N'Old crash dumps are filling the disk', N'crash dumps in the error log folder')
    ) AS m(check_id, canon_ref, domain, severity, is_adaptive, adaptive_metric_key, action_code, detects, signal_source)
    CROSS APPLY adba.ufn_severity_to_tier(m.severity) AS t
    -- Bridge the three fanned-out canon rows (D1/J1/J2) to their expand_by='Database' template
    -- (Section 1b) by name. For every non-fanned-out canon row this resolves NULL (correct):
    -- those keep a direct 1:1 negative-id sqlwatch_config_check row and check_template_id IS NULL.
    OUTER APPLY (
        SELECT ct.check_template_id
        FROM dbo.sqlwatch_config_check_template ct
        WHERE ct.expand_by = N'Database'
          AND ct.check_name = CASE m.canon_ref
                WHEN 'D1' THEN N'aDBA D1 Data/log free space {DATABASE}'
                WHEN 'J1' THEN N'aDBA J1 Stats staleness {DATABASE}'
                WHEN 'J2' THEN N'aDBA J2 Index fragmentation / health {DATABASE}'
                ELSE NULL END
    ) AS tpl
)
MERGE [adba].[check_meta] AS tgt
USING meta AS src
    ON tgt.check_id = src.check_id
WHEN NOT MATCHED BY TARGET THEN
    INSERT (check_id, canon_ref, domain, severity, escalation_tier, is_adaptive,
            adaptive_metric_key, action_code, detects, signal_source, check_template_id)
    VALUES (src.check_id, src.canon_ref, src.domain, src.severity, src.escalation_tier, src.is_adaptive,
            src.adaptive_metric_key, src.action_code, src.detects, src.signal_source, src.check_template_id)
WHEN MATCHED AND ISNULL(tgt.user_modified, 0) = 0 THEN
    UPDATE SET tgt.canon_ref = src.canon_ref,
               tgt.domain = src.domain,
               tgt.severity = src.severity,
               tgt.escalation_tier = src.escalation_tier,
               tgt.is_adaptive = src.is_adaptive,
               tgt.adaptive_metric_key = src.adaptive_metric_key,
               tgt.action_code = src.action_code,
               tgt.detects = src.detects,
               tgt.signal_source = src.signal_source,
               tgt.check_template_id = src.check_template_id;
GO

-------------------------------------------------------------------------------
-- 3. Wire check -> action links per canon §2 into the vendored check/action map
--    (dbo.sqlwatch_config_check_action) where an action exists, so the engine's
--    action dispatch fires for the linked checks. Idempotent.
--    NB: only links checks whose action_code resolves to a seeded vendored action_id;
--    aDBA-native remediation (adba.action_catalog) is reached via adba.check_meta.action_code.
-------------------------------------------------------------------------------
-- (No vendored sqlwatch_config_action rows are shipped here; the aDBA remediation path
--  is the adba.action_catalog/dispatch engine referenced by adba.check_meta.action_code.
--  This section is intentionally a no-op placeholder so the wiring contract is documented
--  in one place and a later version can add vendored action rows if a check needs the
--  in-engine notification path instead of the aDBA dispatcher.)
GO
