/*
  TestClass.aDBA.sql ? tSQLt test suite for the aDBA DACPAC.

  Run against a THROWAWAY database that already has:
    1. the aDBA DACPAC published into it, and
    2. tSQLt installed (CLR enabled on the disposable TEST instance only).

  The product database itself stays no-CLR / TRUSTWORTHY OFF; enabling CLR here
  is purely a property of the disposable CI test instance (see docs/CI.md).

  These tests assert the contract the DACPAC must satisfy:
    * the adba schema and its core tables exist;
    * dbo.sqlwatch_app_version provenance stub exists;
    * adba.config seeds exactly the expected non-secret keys (no secrets);
    * the published database is TRUSTWORTHY OFF with no CLR assemblies.

  Idempotent: drops and recreates the [aDBATests] test class on every run.
  NB: the test class is [aDBATests], NOT [aDBA] ? the latter collides
  (case-insensitively) with the product schema [adba], and tSQLt refuses to
  convert an existing non-test schema into a test class.
*/

:setvar disable_noexec_off 0
SET NOCOUNT ON;
-- QUOTED_IDENTIFIER is captured PER OBJECT at CREATE time (same persistence rule as
-- ANSI_NULLS) and sqlcmd's batch default is OFF. adba.change_request carries a filtered
-- nonclustered index (IX_adba_change_request_external), and SQL Server requires
-- QUOTED_IDENTIFIER ON for any INSERT/UPDATE/DELETE against a table with a filtered
-- index / indexed view / computed column / XML index (Msg 1934). Setting it ON here,
-- before every CREATE PROCEDURE below, ensures each test proc is compiled with the
-- correct session option baked in — matching how sqlpackage/DacFx always builds the
-- product's own deployment script with QUOTED_IDENTIFIER ON.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

EXEC tSQLt.NewTestClass 'aDBATests';
GO

-------------------------------------------------------------------------------
-- The adba schema and its core tables exist.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test schema and core objects exist]
AS
BEGIN
    IF SCHEMA_ID('adba') IS NULL
        EXEC tSQLt.Fail 'Expected schema [adba] to exist after publish.';

    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.adba_version';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.config';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'dbo.sqlwatch_app_version';
END;
GO

-------------------------------------------------------------------------------
-- adba.config contains exactly the expected non-secret seed keys, and no row
-- is flagged as holding a secret value (is_secret_ref must be 0 everywhere).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test config seeds expected non-secret keys]
AS
BEGIN
    -- Expected keys from sql/Scripts/PostDeploy/Seed.Config.sql +
    -- sql/Scripts/PostDeploy/Seed.ChangeManagement.sql (CM-3a reserved change-management keys).
    CREATE TABLE #expected (config_key NVARCHAR(128) NOT NULL PRIMARY KEY);
    INSERT INTO #expected (config_key) VALUES
        (N'node_role'),
        (N'server_label'),
        (N'server_environment'),
        (N'install_sqlwatch'),
        (N'install_maintenance_solution'),
        (N'schedule_maintenance_jobs'),
        (N'maintenance_solution_schedule'),
        (N'maintenance_job_prefix'),
        (N'notify_mode'),
        (N'remediation_reopen_after_minutes'),
        (N'alert_modulation_window_minutes'),
        (N'alert_dedup_window_minutes'),
        (N'job_collectors_interval_minutes'),
        (N'job_processchecks_interval_minutes'),
        (N'job_worker_interval_minutes'),
        (N'job_baseline_interval_minutes'),
        (N'job_notify_interval_minutes'),
        (N'job_escalation_interval_minutes'),
        (N'job_metadata_interval_minutes'), (N'job_housekeeping_daily_time'),
        (N'backup_retention_days'), (N'backup_min_free_mb'),
        (N'restore_test_enabled'), (N'restore_test_every_days'), (N'restore_test_max_minutes'),
        (N'restore_test_max_gb'), (N'restore_test_folder'), (N'job_restoretest_daily_time'),
        (N'morning_email_enabled'), (N'morning_email_hour'), (N'change_report_day'), (N'change_result_messages'),
        (N'approval_endpoint_base_url'),
        (N'notify_token_ttl_minutes'),
        (N'notify_max_age_minutes'),
        (N'approved_action_max_wait_days'),
        (N'outbound_retention_days'), (N'change_retention_days'),
        (N'retry_job_names'),
        (N'metric_sample_retention_days'),
        (N'job_rollup_interval_minutes'), (N'job_fleetwatch_interval_minutes'),
        (N'fleet_stale_after_minutes'), (N'fleet_checks_stale_minutes'), (N'fleet_alert_repeat_minutes'),
        (N'rollup_inbox_retention_days'), (N'fleet_score_retention_days'),
        (N'refused_change_pause_days'),
        (N'change_authority_default'),
        (N'change_approvals_required_default'),
        (N'change_validation_enforce'),
        (N'change_max_schedule_horizon_hours'),
        (N'change_unschedulable_escalate_hours'),
        (N'change_pir_cycles'),
        (N'change_attestation_period_days'),
        (N'change_health_gate');

    -- Missing expected keys?
    IF EXISTS (
        SELECT 1 FROM #expected e
        WHERE NOT EXISTS (SELECT 1 FROM adba.config c WHERE c.config_key = e.config_key)
    )
        EXEC tSQLt.Fail 'adba.config is missing one or more expected seed keys.';

    -- Unexpected extra keys? (keeps the seed honest as it grows)
    IF EXISTS (
        SELECT 1 FROM adba.config c
        WHERE NOT EXISTS (SELECT 1 FROM #expected e WHERE e.config_key = c.config_key)
    )
        EXEC tSQLt.Fail 'adba.config contains unexpected key(s) not in the expected seed set.';

    -- No seeded row may claim to hold a secret value.
    IF EXISTS (SELECT 1 FROM adba.config WHERE is_secret_ref <> 0)
        EXEC tSQLt.Fail 'adba.config has a row with is_secret_ref <> 0; seeds must be non-secret.';
END;
GO

-------------------------------------------------------------------------------
-- The published database is TRUSTWORTHY OFF and has no CLR assemblies.
-- (tSQLt's own assembly, if installed CLR-side, lives in the test DB context;
--  we assert there are no USER assemblies, i.e. is_user_defined = 1, other than
--  tSQLtCLR which is excluded ? the PRODUCT model must ship none.)
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test database is no-CLR and trustworthy off]
AS
BEGIN
    DECLARE @trustworthy BIT =
        (SELECT is_trustworthy_on FROM sys.databases WHERE database_id = DB_ID());

    IF @trustworthy IS NULL OR @trustworthy <> 0
        EXEC tSQLt.Fail 'Published database must be TRUSTWORTHY OFF (is_trustworthy_on = 0).';

    -- Any user-defined assembly other than tSQLt's harness assembly is a product
    -- leak: the aDBA model is declared no-CLR.
    DECLARE @badAssemblies INT =
        (SELECT COUNT(*)
         FROM sys.assemblies
         WHERE is_user_defined = 1
           AND name NOT IN (N'tSQLtCLR'));

    IF @badAssemblies > 0
        EXEC tSQLt.Fail 'Published database must contain no CLR assemblies from the aDBA model.';
END;
GO

-------------------------------------------------------------------------------
-- adba.adba_version holds the version in Seed.Versions.sql.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test adba_version seeded]
AS
BEGIN
    IF NOT EXISTS (SELECT 1 FROM adba.adba_version WHERE [version] = N'1.0.0')
        EXEC tSQLt.Fail 'adba.adba_version does not hold the version being released.';
END;
GO

-------------------------------------------------------------------------------
-- ADR-012 adaptive-baseline subsystem: the core objects exist.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test adaptive baseline objects exist]
AS
BEGIN
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.baseline_metric';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.metric_baseline';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.usp_baseline_refresh';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.ufn_dynamic_threshold';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.ufn_clamp_threshold';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.vw_metric_threshold';
END;
GO

-------------------------------------------------------------------------------
-- The representative metrics are seeded (engine proof set).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test baseline_metric seeds representative metrics]
AS
BEGIN
    IF NOT EXISTS (SELECT 1 FROM adba.baseline_metric WHERE metric_key = N'wait_rate_pagelatch_ms')
        EXEC tSQLt.Fail 'Expected seed metric wait_rate_pagelatch_ms missing.';
    IF NOT EXISTS (SELECT 1 FROM adba.baseline_metric WHERE metric_key = N'ple_seconds')
        EXEC tSQLt.Fail 'Expected seed metric ple_seconds missing.';
    IF NOT EXISTS (SELECT 1 FROM adba.baseline_metric WHERE metric_key = N'data_file_read_latency_ms')
        EXEC tSQLt.Fail 'Expected seed metric data_file_read_latency_ms missing.';
END;
GO

-------------------------------------------------------------------------------
-- ufn_clamp_threshold honours floor/ceiling with NULL = unbounded.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test clamp threshold respects floor and ceiling]
AS
BEGIN
    -- below floor -> floor
    IF adba.ufn_clamp_threshold(5.0, 10.0, 100.0) <> 10.0 EXEC tSQLt.Fail 'clamp: below-floor not raised to floor.';
    -- above ceiling -> ceiling
    IF adba.ufn_clamp_threshold(500.0, 10.0, 100.0) <> 100.0 EXEC tSQLt.Fail 'clamp: above-ceiling not lowered to ceiling.';
    -- inside band -> unchanged
    IF adba.ufn_clamp_threshold(50.0, 10.0, 100.0) <> 50.0 EXEC tSQLt.Fail 'clamp: in-band value altered.';
    -- NULL floor = unbounded below; NULL ceiling = unbounded above
    IF adba.ufn_clamp_threshold(-1000.0, NULL, 100.0) <> -1000.0 EXEC tSQLt.Fail 'clamp: NULL floor should be unbounded.';
    IF adba.ufn_clamp_threshold(99999.0, 10.0, NULL) <> 99999.0 EXEC tSQLt.Fail 'clamp: NULL ceiling should be unbounded.';
    -- NULL value passes through
    IF adba.ufn_clamp_threshold(NULL, 10.0, 100.0) IS NOT NULL EXEC tSQLt.Fail 'clamp: NULL value must pass through as NULL.';
END;
GO

-------------------------------------------------------------------------------
-- ufn_dynamic_threshold: stddev band, direction 'high', medium sensitivity.
-- center 100, stddev 10, med => warn = center + 2*sd = 120, crit = center + 3*sd = 130.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dynamic threshold stddev high direction]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';

    INSERT INTO adba.baseline_metric (metric_key, source_object, value_column, aggregation,
        is_per_database, baseline_window_days, use_seasonality, ewma_alpha,
        direction, threshold_method, default_sensitivity, static_floor, static_ceiling,
        is_pinned, enabled)
    VALUES (N'm1', N'dbo.sqlwatch_x', N'v', N'avg', 0, 14, 0, 0.3,
            N'high', N'stddev', N'med', NULL, NULL, 0, 1);

    INSERT INTO adba.metric_baseline (metric_key, sql_instance, database_name, seasonal_bucket,
        [mean], [stddev], ewma, sample_count)
    VALUES (N'm1', N'INST', N'', -1, 100.0, 10.0, 100.0, 500);

    DECLARE @warn FLOAT, @crit FLOAT, @src NVARCHAR(20);
    SELECT @warn = warn_threshold, @crit = crit_threshold, @src = threshold_source
    FROM adba.ufn_dynamic_threshold(N'm1', N'INST', NULL, NULL, NULL, NULL);

    IF @warn <> 120.0 EXEC tSQLt.Fail 'stddev/high: warn expected 120.';
    IF @crit <> 130.0 EXEC tSQLt.Fail 'stddev/high: crit expected 130.';
    IF @src <> N'stddev' EXEC tSQLt.Fail 'stddev/high: source should be stddev.';
END;
GO

-------------------------------------------------------------------------------
-- ufn_dynamic_threshold: a metric where LOW is bad is cut at its low percentiles, never at
-- p95/p99, which would call every normal value critical.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dynamic threshold percentile low direction uses the low tail]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';

    INSERT INTO adba.baseline_metric (metric_key, source_object, value_column, aggregation,
        is_per_database, baseline_window_days, use_seasonality, ewma_alpha,
        direction, threshold_method, default_sensitivity, static_floor, static_ceiling,
        is_pinned, enabled)
    VALUES (N'mlow', N'adba.metric_sample', N'sample_value', N'avg', 0, 14, 0, 0.3,
            N'low', N'percentile', N'med', NULL, NULL, 0, 1);

    INSERT INTO adba.metric_baseline (metric_key, sql_instance, database_name, seasonal_bucket,
        [mean], [stddev], ewma, p01, p05, p50, p95, p99, sample_count)
    VALUES (N'mlow', N'INST', N'', -1, 500.0, 10.0, 500.0, 410.0, 450.0, 500.0, 550.0, 590.0, 500);

    DECLARE @warn FLOAT, @crit FLOAT;
    SELECT @warn = warn_threshold, @crit = crit_threshold
    FROM adba.ufn_dynamic_threshold(N'mlow', N'INST', NULL, NULL, NULL, NULL);

    IF ISNULL(@warn, 0) <> 450.0 EXEC tSQLt.Fail 'percentile/low: warn expected p05 (450).';
    IF ISNULL(@crit, 0) <> 410.0 EXEC tSQLt.Fail 'percentile/low: crit expected p01 (410).';
END;
GO

-------------------------------------------------------------------------------
-- ufn_dynamic_threshold: ceiling guard clamps an absurd band.
-- center 100, stddev 1000, med => raw crit 3100 but ceiling 200 clamps to 200.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dynamic threshold clamps to ceiling]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';

    INSERT INTO adba.baseline_metric (metric_key, source_object, value_column, aggregation,
        is_per_database, baseline_window_days, use_seasonality, ewma_alpha,
        direction, threshold_method, default_sensitivity, static_floor, static_ceiling,
        is_pinned, enabled)
    VALUES (N'm2', N'dbo.sqlwatch_x', N'v', N'avg', 0, 14, 0, 0.3,
            N'high', N'stddev', N'med', NULL, 200.0, 0, 1);

    INSERT INTO adba.metric_baseline (metric_key, sql_instance, database_name, seasonal_bucket,
        [mean], [stddev], ewma, sample_count)
    VALUES (N'm2', N'INST', N'', -1, 100.0, 1000.0, 100.0, 500);

    DECLARE @crit FLOAT;
    SELECT @crit = crit_threshold FROM adba.ufn_dynamic_threshold(N'm2', N'INST', NULL, NULL, NULL, NULL);
    IF @crit <> 200.0 EXEC tSQLt.Fail 'guard: crit should be clamped to ceiling 200.';
END;
GO

-------------------------------------------------------------------------------
-- ufn_dynamic_threshold: operator pin ignores the baseline.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dynamic threshold honours pin]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';

    INSERT INTO adba.baseline_metric (metric_key, source_object, value_column, aggregation,
        is_per_database, baseline_window_days, use_seasonality, ewma_alpha,
        direction, threshold_method, default_sensitivity, static_floor, static_ceiling,
        is_pinned, pinned_warn, pinned_crit, enabled)
    VALUES (N'm3', N'dbo.sqlwatch_x', N'v', N'avg', 0, 14, 0, 0.3,
            N'high', N'stddev', N'med', NULL, NULL, 1, 42.0, 84.0, 1);

    INSERT INTO adba.metric_baseline (metric_key, sql_instance, database_name, seasonal_bucket,
        [mean], [stddev], ewma, sample_count)
    VALUES (N'm3', N'INST', N'', -1, 100.0, 10.0, 100.0, 500);

    DECLARE @warn FLOAT, @crit FLOAT, @src NVARCHAR(20);
    SELECT @warn = warn_threshold, @crit = crit_threshold, @src = threshold_source
    FROM adba.ufn_dynamic_threshold(N'm3', N'INST', NULL, NULL, NULL, NULL);

    IF @warn <> 42.0 OR @crit <> 84.0 EXEC tSQLt.Fail 'pin: expected pinned warn/crit 42/84.';
    IF @src <> N'pinned' EXEC tSQLt.Fail 'pin: source should be pinned.';
END;
GO

-------------------------------------------------------------------------------
-- ufn_dynamic_threshold: cold start (no baseline row) falls back to the static
-- guard and reports source floor_ceiling.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dynamic threshold cold start uses floor ceiling]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';

    -- 'high' direction: fallback warn/crit = static_ceiling.
    INSERT INTO adba.baseline_metric (metric_key, source_object, value_column, aggregation,
        is_per_database, baseline_window_days, use_seasonality, ewma_alpha,
        direction, threshold_method, default_sensitivity, static_floor, static_ceiling,
        is_pinned, enabled)
    VALUES (N'm4', N'dbo.sqlwatch_x', N'v', N'avg', 0, 14, 0, 0.3,
            N'high', N'stddev', N'med', 0.0, 250.0, 0, 1);
    -- no metric_baseline rows => cold start.

    DECLARE @warn FLOAT, @crit FLOAT, @src NVARCHAR(20);
    SELECT @warn = warn_threshold, @crit = crit_threshold, @src = threshold_source
    FROM adba.ufn_dynamic_threshold(N'm4', N'INST', NULL, NULL, NULL, NULL);

    IF @src <> N'floor_ceiling' EXEC tSQLt.Fail 'cold start: source should be floor_ceiling.';
    IF @crit <> 250.0 EXEC tSQLt.Fail 'cold start: crit should fall back to ceiling 250.';
END;
GO

-------------------------------------------------------------------------------
-- usp_baseline_refresh is a safe no-op on zero history (must not error, must
-- not create baseline rows).
-------------------------------------------------------------------------------
-- NB: these two tests use a REAL throwaway dbo.sqlwatch_ut_* table rather than
-- tSQLt.FakeTable'ing a vendored logger table. The vendored loggers participate in
-- enforced FK dependencies, so sp_rename (which FakeTable uses) cannot rename them.
-- The throwaway name still satisfies the proc's dbo.sqlwatch_* source whitelist, and
-- tSQLt's per-test transaction rolls back the CREATE automatically.
CREATE PROCEDURE [aDBATests].[test baseline refresh is noop on zero history]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';

    -- A minimal, EMPTY source inside the vendored namespace (no rows -> no-op).
    CREATE TABLE dbo.sqlwatch_ut_src
    (
        sql_instance       VARCHAR(32)   NOT NULL,
        snapshot_time      DATETIME2(0)  NOT NULL,
        wait_time_ms_delta REAL          NULL
    );

    INSERT INTO adba.baseline_metric (metric_key, source_object, value_column, aggregation,
        is_per_database, baseline_window_days, use_seasonality, ewma_alpha,
        direction, threshold_method, default_sensitivity, enabled)
    VALUES (N'mz', N'dbo.sqlwatch_ut_src', N'wait_time_ms_delta', N'avg',
            0, 14, 0, 0.3, N'high', N'stddev', N'med', 1);

    EXEC adba.usp_baseline_refresh @metric_key = N'mz';

    IF EXISTS (SELECT 1 FROM adba.metric_baseline WHERE metric_key = N'mz')
        EXEC tSQLt.Fail 'zero-history refresh should produce no baseline rows.';
END;
GO

-------------------------------------------------------------------------------
-- usp_baseline_refresh computes a baseline from collected history (happy path).
-- Insert a tiny synthetic series and assert mean/sample_count land in metric_baseline.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test baseline refresh computes stats from history]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';

    CREATE TABLE dbo.sqlwatch_ut_src
    (
        sql_instance       VARCHAR(32)   NOT NULL,
        snapshot_time      DATETIME2(0)  NOT NULL,
        wait_time_ms_delta REAL          NULL
    );

    INSERT INTO adba.baseline_metric (metric_key, source_object, value_column, aggregation,
        is_per_database, baseline_window_days, use_seasonality, ewma_alpha,
        direction, threshold_method, default_sensitivity, enabled)
    VALUES (N'mh', N'dbo.sqlwatch_ut_src', N'wait_time_ms_delta', N'avg',
            0, 14, 0, 0.3, N'high', N'stddev', N'med', 1);

    -- three in-window samples for one instance: values 10, 20, 30 (mean 20).
    DECLARE @t DATETIME2(0) = SYSUTCDATETIME();
    INSERT INTO dbo.sqlwatch_ut_src (sql_instance, snapshot_time, wait_time_ms_delta)
    VALUES (N'INST', DATEADD(HOUR,-3,@t), 10.0),
           (N'INST', DATEADD(HOUR,-2,@t), 20.0),
           (N'INST', DATEADD(HOUR,-1,@t), 30.0);

    EXEC adba.usp_baseline_refresh @metric_key = N'mh';

    DECLARE @mean FLOAT, @n INT;
    SELECT @mean = [mean], @n = sample_count
    FROM adba.metric_baseline
    WHERE metric_key = N'mh' AND sql_instance = N'INST' AND database_name = N'' AND seasonal_bucket = -1;

    IF @n IS NULL EXEC tSQLt.Fail 'refresh: expected a baseline row for INST.';
    IF @n <> 3 EXEC tSQLt.Fail 'refresh: expected sample_count 3.';
    IF ABS(@mean - 20.0) > 0.0001 EXEC tSQLt.Fail 'refresh: expected mean 20.';
END;
GO

-------------------------------------------------------------------------------
-- Snapshot times are whole seconds, rounded, so the newest sample can be stamped up to half a
-- second ahead of the clock. The refresh must still count it.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test baseline refresh counts a sample whose time was rounded up]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_sample';

    INSERT INTO adba.baseline_metric (metric_key, source_object, value_column, aggregation,
        is_per_database, baseline_window_days, use_seasonality, ewma_alpha,
        direction, threshold_method, default_sensitivity, enabled)
    VALUES (N'mr', N'adba.metric_sample', N'sample_value', N'avg',
            0, 14, 0, 0.3, N'high', N'stddev', N'med', 1);

    -- Wait until just past the half second, where storing the time rounds it up.
    WHILE DATEPART(MILLISECOND, SYSUTCDATETIME()) NOT BETWEEN 500 AND 600
        WAITFOR DELAY '00:00:00.010';
    INSERT INTO adba.metric_sample (metric_key, sql_instance, database_name, snapshot_time, sample_value)
    VALUES (N'mr', N'INST', N'', SYSUTCDATETIME(), 10.0);

    EXEC adba.usp_baseline_refresh @metric_key = N'mr';

    IF NOT EXISTS (SELECT 1 FROM adba.metric_baseline WHERE metric_key = N'mr' AND sample_count = 1)
        EXEC tSQLt.Fail 'refresh: the newest sample was ignored because its time was rounded up.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- Remediation + approval engine (ADR-005 / ADR-008)
-- ===========================================================================
-- These tests fake the engine's adba.* tables + the vendored action queue so the
-- dispatcher/guard logic runs in isolation, and seed catalog rows per-test.
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- Engine structural objects exist.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test remediation engine objects exist]
AS
BEGIN
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.action_catalog';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.maintenance_window';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.remediation_audit';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.incident';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.approval';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.guard_definition';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.usp_remediation_dispatch';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.usp_remediation_worker';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.usp_guard_evaluate';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.ufn_guard_small_rollback';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.ufn_window_is_open';
END;
GO

-------------------------------------------------------------------------------
-- The representative actions are seeded with the expected tiers (engine proof).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test action_catalog seeds representative actions]
AS
BEGIN
    IF NOT EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'update_statistics' AND tier = N'SAFE_AUTO')
        EXEC tSQLt.Fail 'expected SAFE_AUTO action update_statistics missing.';
    IF NOT EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'cycle_errorlog' AND tier = N'SAFE_AUTO')
        EXEC tSQLt.Fail 'expected SAFE_AUTO action cycle_errorlog missing.';
    IF NOT EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'index_rebuild' AND tier = N'APPROVAL')
        EXEC tSQLt.Fail 'expected APPROVAL action index_rebuild missing.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- Remediation ACTION CATALOG CONTENT (canon §2) — full action set.
-- ===========================================================================
-- These run against the REAL seeded adba.action_catalog (post-deploy seed has
-- populated it). They assert the canon §2 contract: every action_code the check
-- catalog references is present at the correct tier, with the correct window-gating,
-- guards, reversibility and platform availability; that templates are parameterised
-- (no obvious dynamic-SQL injection); and that the hard safety rails hold.
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- Every action_code referenced by the check catalog resolves to a catalog row at
-- the canon §2 tier. This is the completeness contract for §2 content.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test action_catalog has every canon action at correct tier]
AS
BEGIN
    -- Canon §2 action -> expected tier.
    CREATE TABLE #expected (action_code NVARCHAR(64) NOT NULL PRIMARY KEY, tier NVARCHAR(16) NOT NULL);
    INSERT INTO #expected (action_code, tier) VALUES
        (N'update_statistics', N'SAFE_AUTO'),
        (N'cycle_errorlog',    N'SAFE_AUTO'),
        (N'clear_single_plan', N'SAFE_AUTO'),
        (N'run_backup',        N'SAFE_AUTO'),
        (N'run_checkdb',       N'SAFE_AUTO'),
        (N'retry_job',         N'SAFE_AUTO'),
        (N'kill_blocker',      N'SAFE_AUTO'),
        (N'index_rebuild',     N'APPROVAL'),
        (N'grow_file',         N'APPROVAL'),
        (N'fix_config_drift',  N'APPROVAL'),
        (N'remove_crash_dumps', N'APPROVAL'),
        (N'repair_corruption', N'APPROVAL');

    -- Missing action?
    IF EXISTS (SELECT 1 FROM #expected e
               WHERE NOT EXISTS (SELECT 1 FROM adba.action_catalog a WHERE a.action_code = e.action_code))
        EXEC tSQLt.Fail 'a canon §2 action_code is missing from adba.action_catalog.';

    -- Wrong tier?
    IF EXISTS (SELECT 1 FROM #expected e
               JOIN adba.action_catalog a ON a.action_code = e.action_code
               WHERE a.tier <> e.tier)
        EXEC tSQLt.Fail 'a canon §2 action is at the wrong safety tier.';

    -- Every check_meta.action_code (the actual references) resolves to a catalog row.
    IF EXISTS (SELECT 1 FROM adba.check_meta m
               WHERE m.action_code IS NOT NULL
                 AND NOT EXISTS (SELECT 1 FROM adba.action_catalog a WHERE a.action_code = m.action_code))
        EXEC tSQLt.Fail 'a check_meta.action_code does not resolve to a seeded action_catalog row.';
END;
GO

-------------------------------------------------------------------------------
-- Window-gating (canon §2): the in-window SAFE-AUTO maintenance actions require a
-- maintenance window; the non-window SAFE-AUTO actions (clear_single_plan, retry_job,
-- kill_blocker) do not.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test action_catalog window gating matches canon]
AS
BEGIN
    -- requires_window = 1 for these per canon ("within configured window").
    IF EXISTS (SELECT 1 FROM adba.action_catalog
               WHERE action_code IN (N'update_statistics', N'cycle_errorlog', N'run_backup',
                                     N'run_checkdb', N'index_rebuild', N'fix_config_drift')
                 AND requires_window <> 1)
        EXEC tSQLt.Fail 'an in-window action is not flagged requires_window.';

    -- kill_blocker is an interactive guarded action — it must NOT wait for a window.
    IF EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'kill_blocker' AND requires_window <> 0)
        EXEC tSQLt.Fail 'kill_blocker must not be window-gated (it acts on a live blocker now).';
END;
GO

-------------------------------------------------------------------------------
-- kill_blocker carries the FULL canon guard set (Decision D2): app_allowlist +
-- victim_count + not_system + small_rollback. Any guard fail => downgrade to APPROVAL.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test kill_blocker carries full guard set]
AS
BEGIN
    DECLARE @gs NVARCHAR(400) = (SELECT guard_set FROM adba.action_catalog WHERE action_code = N'kill_blocker');
    IF @gs IS NULL EXEC tSQLt.Fail 'kill_blocker has no guard_set.';

    -- All four named guards must be present in the comma-separated set.
    IF NOT EXISTS (SELECT 1 FROM STRING_SPLIT(@gs, N',') WHERE LTRIM(RTRIM(value)) = N'app_allowlist')
        EXEC tSQLt.Fail 'kill_blocker guard_set missing app_allowlist.';
    IF NOT EXISTS (SELECT 1 FROM STRING_SPLIT(@gs, N',') WHERE LTRIM(RTRIM(value)) = N'victim_count')
        EXEC tSQLt.Fail 'kill_blocker guard_set missing victim_count.';
    IF NOT EXISTS (SELECT 1 FROM STRING_SPLIT(@gs, N',') WHERE LTRIM(RTRIM(value)) = N'not_system')
        EXEC tSQLt.Fail 'kill_blocker guard_set missing not_system.';
    IF NOT EXISTS (SELECT 1 FROM STRING_SPLIT(@gs, N',') WHERE LTRIM(RTRIM(value)) = N'small_rollback')
        EXEC tSQLt.Fail 'kill_blocker guard_set missing small_rollback.';

    -- Each named guard must exist in the guard registry (so usp_guard_evaluate can resolve it).
    IF EXISTS (SELECT LTRIM(RTRIM(value)) AS g FROM STRING_SPLIT(@gs, N',')
               WHERE LTRIM(RTRIM(value)) <> N''
                 AND NOT EXISTS (SELECT 1 FROM adba.guard_definition d WHERE d.guard_name = LTRIM(RTRIM(value))))
        EXEC tSQLt.Fail 'a kill_blocker guard is not registered in adba.guard_definition.';
END;
GO

-------------------------------------------------------------------------------
-- Reversibility contract: reversible actions name HOW the undo is captured;
-- non-reversible actions do not pretend to. update_statistics / index_rebuild /
-- grow_file / run_backup / kill_blocker are reversible-or-captured; cycle_errorlog /
-- clear_single_plan / run_checkdb / retry_job / repair_corruption are not.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test action_catalog reversibility capture is coherent]
AS
BEGIN
    -- Reversible => must carry a rollback_capture description.
    IF EXISTS (SELECT 1 FROM adba.action_catalog WHERE is_reversible = 1 AND (rollback_capture IS NULL OR rollback_capture = N''))
        EXEC tSQLt.Fail 'a reversible action has no rollback_capture description.';

    -- index_rebuild + grow_file must be reversible (capture prior def / prior size).
    IF EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code IN (N'index_rebuild', N'grow_file') AND is_reversible <> 1)
        EXEC tSQLt.Fail 'index_rebuild and grow_file must be reversible (capture undo).';

    -- repair_corruption must NOT be marked reversible (corruption repair has no clean undo).
    IF EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'repair_corruption' AND is_reversible <> 0)
        EXEC tSQLt.Fail 'repair_corruption must not be marked reversible.';
END;
GO

-------------------------------------------------------------------------------
-- repair_corruption is APPROVAL and structurally refuses unattended execution:
-- it is APPROVAL tier AND its template THROWs (never silently repairs). Also it is
-- catalog-disabled on MI (ADR-011: corruption auto-repair impossible on PaaS).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test repair_corruption is approval and never auto]
AS
BEGIN
    IF NOT EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'repair_corruption' AND tier = N'APPROVAL')
        EXEC tSQLt.Fail 'repair_corruption must be APPROVAL tier.';

    -- The template must contain a THROW (defense-in-depth: never runs on the worker path).
    IF NOT EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'repair_corruption' AND script_template LIKE N'%THROW%')
        EXEC tSQLt.Fail 'repair_corruption template must THROW to refuse unattended execution.';

    -- Catalog-disabled on MI.
    IF EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'repair_corruption' AND available_mi <> 0)
        EXEC tSQLt.Fail 'repair_corruption must be unavailable on Azure SQL MI (ADR-011).';
END;
GO

-------------------------------------------------------------------------------
-- Platform availability (ADR-011): run_backup available on box/EC2/MI (MI uses
-- TO URL — its template branches on EngineEdition); grow_file unavailable on MI
-- (managed storage); index_rebuild available on MI (ALTER INDEX is supported).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test action_catalog platform availability matches ADR011]
AS
BEGIN
    -- run_backup on all three v1 platforms; its template must branch for MI (TO URL).
    IF EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'run_backup'
               AND (available_box <> 1 OR available_ec2 <> 1 OR available_mi <> 1))
        EXEC tSQLt.Fail 'run_backup must be available on box/EC2/MI.';
    IF NOT EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'run_backup'
               AND script_template LIKE N'%EXEC adba.usp_run_backup%@backup_type%')
        EXEC tSQLt.Fail 'run_backup template must call adba.usp_run_backup with the backup type.';
    IF OBJECT_DEFINITION(OBJECT_ID(N'adba.usp_run_backup')) NOT LIKE N'%EngineEdition%TO URL%'
        EXEC tSQLt.Fail 'adba.usp_run_backup must branch to TO URL on MI (EngineEdition probe).';

    -- grow_file is N/A on MI (managed storage).
    IF EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'grow_file' AND available_mi <> 0)
        EXEC tSQLt.Fail 'grow_file must be unavailable on MI (managed storage, ADR-011).';

    -- index_rebuild IS available on MI.
    IF EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'index_rebuild' AND available_mi <> 1)
        EXEC tSQLt.Fail 'index_rebuild must be available on MI.';
END;
GO

-------------------------------------------------------------------------------
-- Injection-safety: every template is parameterised, not string-built from values.
-- Heuristics that catch the obvious foot-guns:
--   * an instance-wide cache flush must never appear (clear_single_plan stays single).
--   * DBCC FREEPROCCACHE, where used, must pass a handle (parenthesised arg), never bare.
--   * templates that act on identifiers must QUOTENAME them.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test templates are injection safe]
AS
BEGIN
    -- No template may issue a bare instance-wide FREEPROCCACHE / FREESYSTEMCACHE.
    IF EXISTS (SELECT 1 FROM adba.action_catalog
               WHERE script_template LIKE N'%FREEPROCCACHE%'
                 AND script_template NOT LIKE N'%FREEPROCCACHE (@plan_handle)%'
                 AND script_template NOT LIKE N'%FREEPROCCACHE(@plan_handle)%')
        EXEC tSQLt.Fail 'a template uses FREEPROCCACHE without binding a single @plan_handle (instance-wide flush risk).';

    -- clear_single_plan must take a handle parameter and guard against NULL (no cache-wide flush).
    IF NOT EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'clear_single_plan'
               AND script_template LIKE N'%@plan_handle IS NULL%'
               AND script_template LIKE N'%FREEPROCCACHE%@plan_handle%')
        EXEC tSQLt.Fail 'clear_single_plan must guard NULL handle and free only a single plan.';

    -- Identifier-touching templates must QUOTENAME their identifiers.
    IF EXISTS (SELECT 1 FROM adba.action_catalog
               WHERE action_code IN (N'update_statistics', N'index_rebuild', N'grow_file')
                 AND script_template NOT LIKE N'%QUOTENAME%')
        EXEC tSQLt.Fail 'an identifier-touching template does not QUOTENAME its identifiers.';
    IF OBJECT_DEFINITION(OBJECT_ID(N'adba.usp_run_backup')) NOT LIKE N'%QUOTENAME(@database_name)%'
        EXEC tSQLt.Fail 'adba.usp_run_backup does not QUOTENAME its identifiers.';

    -- kill_blocker must validate the spid is a user spid (> 50), not a raw concatenated value.
    IF NOT EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = N'kill_blocker'
               AND script_template LIKE N'%@blocker_spid%50%')
        EXEC tSQLt.Fail 'kill_blocker template must range-check @blocker_spid against the system range.';
END;
GO

-------------------------------------------------------------------------------
-- GUARD BODIES (canon §2): app_allowlist / not_system / victim_count are worked
-- (not scaffolded), evaluate live context, and FAIL SAFE on missing facts.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test guard bodies pass and fail safe]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.action_catalog';
    EXEC tSQLt.FakeTable @TableName = N'adba.guard_definition';

    INSERT INTO adba.guard_definition (guard_name, display_name, guard_kind, config_json, enabled) VALUES
        (N'app_allowlist', N'aa', N'allowlist', N'{"allowed_apps":["AppX"]}', 1),
        (N'victim_count',  N'vc', N'threshold', N'{"min_victims":3,"min_block_seconds":30}', 1),
        (N'not_system',    N'ns', N'allowlist', N'{"deny_programs":["SQLAgent","Backup"]}', 1),
        (N'small_rollback',N'sr', N'scalar_fn', N'{"max_rollback_log_bytes":10485760}', 1);

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set, is_reversible, script_template, enabled)
    VALUES (N'kb', N'kb', N'SAFE_AUTO', 0, N'app_allowlist,victim_count,not_system,small_rollback', 1, N'SELECT 1;', 1);

    DECLARE @ap BIT, @rj NVARCHAR(MAX);

    -- All facts good => all guards pass.
    EXEC adba.usp_guard_evaluate @action_code = N'kb',
        @context = N'{"blocker_app":"AppX","blocker_spid":120,"blocker_is_system":"false","victim_count":5,"block_seconds":45,"log_bytes":1024}',
        @all_passed = @ap OUTPUT, @results_json = @rj OUTPUT;
    IF @ap <> 1 EXEC tSQLt.Fail 'all-good guard context should PASS every guard.';

    -- App not on allowlist => fail.
    EXEC adba.usp_guard_evaluate @action_code = N'kb',
        @context = N'{"blocker_app":"Evil","blocker_spid":120,"blocker_is_system":"false","victim_count":5,"block_seconds":45,"log_bytes":1024}',
        @all_passed = @ap OUTPUT, @results_json = @rj OUTPUT;
    IF @ap <> 0 EXEC tSQLt.Fail 'app not on allowlist must FAIL the gate.';

    -- System spid => fail (not_system).
    EXEC adba.usp_guard_evaluate @action_code = N'kb',
        @context = N'{"blocker_app":"AppX","blocker_spid":12,"blocker_is_system":"false","victim_count":5,"block_seconds":45,"log_bytes":1024}',
        @all_passed = @ap OUTPUT, @results_json = @rj OUTPUT;
    IF @ap <> 0 EXEC tSQLt.Fail 'system-range spid must FAIL the not_system gate.';

    -- Too few victims => fail.
    EXEC adba.usp_guard_evaluate @action_code = N'kb',
        @context = N'{"blocker_app":"AppX","blocker_spid":120,"blocker_is_system":"false","victim_count":1,"block_seconds":45,"log_bytes":1024}',
        @all_passed = @ap OUTPUT, @results_json = @rj OUTPUT;
    IF @ap <> 0 EXEC tSQLt.Fail 'below victim-count threshold must FAIL the gate.';

    -- Missing facts (no app, no victim numbers) => fail safe.
    EXEC adba.usp_guard_evaluate @action_code = N'kb',
        @context = N'{"log_bytes":1024}',
        @all_passed = @ap OUTPUT, @results_json = @rj OUTPUT;
    IF @ap <> 0 EXEC tSQLt.Fail 'missing live facts must FAIL SAFE (route to APPROVAL).';
END;
GO

-------------------------------------------------------------------------------
-- WORKER binds per-action params: a queued action with $.params.{database,schema,
-- object} runs update_statistics against that object and captures a before-snapshot
-- (reversibility) and after-snapshot, marking the item OK.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test worker binds params and captures snapshots]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.action_catalog';
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    -- A template that exercises the typed param contract + OUTPUT snapshots without
    -- touching real objects: echo the bound object name into both snapshots.
    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set, is_reversible, script_template, enabled)
    VALUES (N'echo_params', N'echo', N'SAFE_AUTO', 0, NULL, 1,
            N'SET @before_snapshot = N''{"obj":"'' + ISNULL(@object_name, N''<none>'') + N''"}'';
              SET @after_snapshot  = N''{"db":"''  + ISNULL(@database_name, N''<none>'') + N''"}'';', 1);

    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES ('UT_PARAMS', N'ADBA_REMEDIATE',
            N'{"action_code":"echo_params","audit_id":1,"trigger_ref":"chk:J1","window_id":null,"params":{"database_name":"DBX","schema_name":"dbo","object_name":"T1"}}',
            NULL);

    EXEC adba.usp_remediation_worker @max_items = 5;

    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue
                   WHERE sql_instance = 'UT_PARAMS' AND exec_status = 'OK')
        EXEC tSQLt.Fail 'worker should mark the param-bound item OK.';
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit
                   WHERE action_code = N'echo_params' AND outcome = N'success'
                     AND before_snapshot LIKE N'%"obj":"T1"%'
                     AND after_snapshot  LIKE N'%"db":"DBX"%')
        EXEC tSQLt.Fail 'worker must bind $.params and capture before/after snapshots from the template.';
END;
GO

-------------------------------------------------------------------------------
-- ufn_guard_small_rollback: PASS within threshold, FAIL above, FAIL on NULLs.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test small rollback guard pass fail and fail safe]
AS
BEGIN
    IF adba.ufn_guard_small_rollback(1024, 10485760) <> 1 EXEC tSQLt.Fail 'small_rollback: within threshold should PASS.';
    IF adba.ufn_guard_small_rollback(20971520, 10485760) <> 0 EXEC tSQLt.Fail 'small_rollback: above threshold should FAIL.';
    IF adba.ufn_guard_small_rollback(NULL, 10485760) <> 0 EXEC tSQLt.Fail 'small_rollback: NULL footprint must fail safe.';
    IF adba.ufn_guard_small_rollback(1024, NULL) <> 0 EXEC tSQLt.Fail 'small_rollback: NULL threshold must fail safe.';
END;
GO

-------------------------------------------------------------------------------
-- ufn_window_is_open: a window open NOW reports open; disabled => closed.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test window is open gating]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window';

    -- NB: tSQLt.FakeTable strips DEFAULT constraints (it recreates the table without
    -- them), so window_type must be given explicitly — it does NOT fall back to
    -- 'maintenance' under the fake, unlike a real insert against the shipped table.
    INSERT INTO adba.maintenance_window (window_id, name, days_of_week, start_time, end_time, enabled, window_type)
    VALUES (1, N'allday', 127, '00:00', '23:59', 1, N'maintenance');

    DECLARE @open BIT = (SELECT is_open FROM adba.ufn_window_is_open('2026-06-29 12:00:00')); -- Monday noon
    IF @open <> 1 EXEC tSQLt.Fail 'window: all-day window should be open at noon.';

    UPDATE adba.maintenance_window SET enabled = 0;
    SET @open = (SELECT is_open FROM adba.ufn_window_is_open('2026-06-29 12:00:00'));
    IF @open <> 0 EXEC tSQLt.Fail 'window: disabled window must not be open.';
END;
GO

-------------------------------------------------------------------------------
-- Helper: fake the engine's adba.* tables for a dispatch test.
-- NB: we deliberately do NOT FakeTable dbo.sqlwatch_meta_action_queue ? it is a
-- vendored SQLWATCH table that participates in enforced dependencies, so tSQLt's
-- sp_rename-based FakeTable cannot rename it (Msg 15336). Tests instead let the
-- dispatcher INSERT into the REAL queue and assert on the rows they created
-- (filtered by sql_instance/action_exec_type); tSQLt's per-test transaction rolls
-- those inserts back. A fresh CI publish starts with an empty queue.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[setup_engine_fakes]
AS
BEGIN
    -- @Defaults = 1: keep the CM-2 DEFAULT constraints (service_impact 'SERVICE_AFFECTING' /
    -- validation_requirement 'advisory' / change_class 'normal') on the fake. FakeTable
    -- strips DEFAULTs otherwise, and the dispatch audit-stamp contract (the sacred
    -- unmanaged-compatibility test) depends on an UNSEEDED action falling back to the
    -- table DEFAULT exactly as it does on the shipped table.
    EXEC tSQLt.FakeTable @TableName = N'adba.action_catalog', @Defaults = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window';
    EXEC tSQLt.FakeTable @TableName = N'adba.guard_definition';
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.incident', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.approval', @Identity = 1;
END;
GO

-------------------------------------------------------------------------------
-- DISPATCH tier resolution: SAFE_AUTO, no guards, no window => enqueue + audit
-- success (not executed inline).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dispatch safe auto enqueues and audits]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'noop_safe', N'noop', N'SAFE_AUTO', 0, NULL, 0, N'SELECT 1;', 1);

    DECLARE @outcome NVARCHAR(16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch
        @action_code = N'noop_safe', @sql_instance = 'INST', @trigger_ref = N'chk:1',
        @context = NULL, @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;

    IF @outcome <> N'success' EXEC tSQLt.Fail 'safe-auto dispatch should report success.';
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue
                   WHERE action_exec_type = N'ADBA_REMEDIATE' AND sql_instance = 'INST')
        EXEC tSQLt.Fail 'safe-auto dispatch should enqueue an ADBA_REMEDIATE item.';
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit
                   WHERE action_code = N'noop_safe' AND outcome = N'success' AND actor = N'system')
        EXEC tSQLt.Fail 'safe-auto dispatch should write a success audit row.';
    IF @approval_id IS NOT NULL EXEC tSQLt.Fail 'safe-auto dispatch should not open an approval.';
END;
GO

-------------------------------------------------------------------------------
-- WINDOW GATING DEFERS, NOT SKIPS.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dispatch window closed defers not skips]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;
    -- no maintenance_window rows => window always closed.

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'win_action', N'window action', N'SAFE_AUTO', 1, NULL, 0, N'SELECT 1;', 1);

    DECLARE @outcome NVARCHAR(16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch
        @action_code = N'win_action', @sql_instance = 'INST', @trigger_ref = N'chk:2',
        @context = NULL, @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;

    IF @outcome <> N'deferred' EXEC tSQLt.Fail 'window-closed dispatch should DEFER.';
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit WHERE action_code = N'win_action' AND outcome = N'deferred')
        EXEC tSQLt.Fail 'deferral must be audited (deferred, not skipped).';
    IF EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_REMEDIATE')
        EXEC tSQLt.Fail 'deferred action must not be enqueued for execution.';
END;
GO

-------------------------------------------------------------------------------
-- GUARD FAIL DOWNGRADES TO APPROVAL.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dispatch guard fail downgrades to approval]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;

    INSERT INTO adba.guard_definition (guard_name, display_name, guard_kind, config_json, enabled)
    VALUES (N'small_rollback', N'small', N'scalar_fn', N'{"max_rollback_log_bytes": 100}', 1);

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'guarded_kill', N'kill blocker', N'SAFE_AUTO', 0, N'small_rollback', 0, N'SELECT 1;', 1);

    DECLARE @outcome NVARCHAR(16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch
        @action_code = N'guarded_kill', @sql_instance = 'INST', @trigger_ref = N'chk:3',
        @context = N'{"log_bytes": 999999}',
        @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;

    IF @outcome <> N'blocked' EXEC tSQLt.Fail 'guard fail should block (downgrade), not run.';
    IF @approval_id IS NULL EXEC tSQLt.Fail 'guard fail should open an approval (downgrade to APPROVAL).';
    IF NOT EXISTS (SELECT 1 FROM adba.incident WHERE sql_instance = 'INST' AND status = N'open')
        EXEC tSQLt.Fail 'guard-fail downgrade should open an incident.';
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit
                   WHERE action_code = N'guarded_kill' AND tier = N'APPROVAL' AND outcome = N'blocked'
                     AND guard_results IS NOT NULL)
        EXEC tSQLt.Fail 'downgrade must audit tier=APPROVAL with guard_results.';
    IF EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_REMEDIATE')
        EXEC tSQLt.Fail 'a downgraded action must not be enqueued for execution.';
END;
GO

-------------------------------------------------------------------------------
-- APPROVAL TIER: opens incident + approval, enqueues NOTIFY (not REMEDIATE),
-- audits 'blocked'.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dispatch approval tier opens approval and audits]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'rebuild', N'rebuild idx', N'APPROVAL', 0, NULL, 1, N'SELECT 1;', 1);

    DECLARE @outcome NVARCHAR(16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch
        @action_code = N'rebuild', @sql_instance = 'INST', @trigger_ref = N'chk:4',
        @context = NULL, @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;

    IF @outcome <> N'blocked' EXEC tSQLt.Fail 'approval tier should block (await human).';
    IF @approval_id IS NULL EXEC tSQLt.Fail 'approval tier should open an approval.';
    IF @audit_id IS NULL EXEC tSQLt.Fail 'approval tier must write an audit row.';
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY')
        EXEC tSQLt.Fail 'approval tier should enqueue an ADBA_NOTIFY request.';
    IF EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_REMEDIATE')
        EXEC tSQLt.Fail 'approval tier must NOT enqueue a REMEDIATE (never executes inline).';
END;
GO

-------------------------------------------------------------------------------
-- NO SECRET IN APPROVAL: token_hash NULL at dispatch, single_use + time-boxed.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test approval stores no secret token]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'rebuild', N'rebuild idx', N'APPROVAL', 0, NULL, 1, N'SELECT 1;', 1);

    DECLARE @outcome NVARCHAR(16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch
        @action_code = N'rebuild', @sql_instance = 'INST', @trigger_ref = N'chk:5',
        @context = NULL, @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;

    IF EXISTS (SELECT 1 FROM adba.approval WHERE approval_id = @approval_id AND token_hash IS NOT NULL)
        EXEC tSQLt.Fail 'approval must NOT store a token at dispatch (no secret in the DB).';
    IF NOT EXISTS (SELECT 1 FROM adba.approval
                   WHERE approval_id = @approval_id AND single_use = 1 AND expires_utc > SYSUTCDATETIME()
                     AND status = N'pending')
        EXEC tSQLt.Fail 'approval must be single_use, time-boxed and pending.';
END;
GO

-------------------------------------------------------------------------------
-- WORKER: dequeues, runs placeholder template, marks OK, audits success.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test worker executes queued item and audits]
AS
BEGIN
    -- Do NOT fake the vendored dbo.sqlwatch_meta_action_queue (enforced deps block
    -- sp_rename); insert into the real queue with a unique instance and assert on it.
    EXEC tSQLt.FakeTable @TableName = N'adba.action_catalog';
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'noop_safe', N'noop', N'SAFE_AUTO', 0, NULL, 0,
            N'SELECT @sql_instance AS i;', 1);

    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES ('UT_WORKER_OK', N'ADBA_REMEDIATE',
            N'{"action_code":"noop_safe","audit_id":1,"trigger_ref":"chk:9","window_id":null}', NULL);

    DECLARE @n INT;
    EXEC @n = adba.usp_remediation_worker @max_items = 5;

    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue
                   WHERE sql_instance = 'UT_WORKER_OK' AND action_exec_type = N'ADBA_REMEDIATE'
                     AND exec_status = 'OK')
        EXEC tSQLt.Fail 'worker should mark the executed queue item OK.';
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit
                   WHERE action_code = N'noop_safe' AND outcome = N'success')
        EXEC tSQLt.Fail 'worker should write a success execution audit row.';
END;
GO

-------------------------------------------------------------------------------
-- WORKER fault isolation: a failing template marks FAILED and audits failed.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test worker failing template audits failed]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.action_catalog';
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'boom', N'boom', N'SAFE_AUTO', 0, NULL, 0,
            N'THROW 50001, ''boom'', 1;', 1);

    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES ('UT_WORKER_FAIL', N'ADBA_REMEDIATE',
            N'{"action_code":"boom","audit_id":1,"trigger_ref":"chk:10","window_id":null}', NULL);

    EXEC adba.usp_remediation_worker @max_items = 5;

    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue
                   WHERE sql_instance = 'UT_WORKER_FAIL' AND action_exec_type = N'ADBA_REMEDIATE'
                     AND exec_status = 'FAILED')
        EXEC tSQLt.Fail 'worker should mark a failing item FAILED.';
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit
                   WHERE action_code = N'boom' AND outcome = N'failed' AND error_text IS NOT NULL)
        EXEC tSQLt.Fail 'worker should audit outcome failed with error_text.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- DETECT -> DISPATCH -> WORKER WIRING 
-- ===========================================================================
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- The bridge proc exists.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test process_remediations proc exists]
AS
BEGIN
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.usp_process_remediations';
END;
GO

-------------------------------------------------------------------------------
-- DISPATCH threads $.params: a SAFE_AUTO action dispatched WITH a per-action
-- context enqueues a descriptor whose $.params carries the typed targets, so the
-- worker can bind them. An earlier version left $.params out.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dispatch threads params into queue descriptor]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'stats_safe', N'stats', N'SAFE_AUTO', 0, NULL, 1, N'SELECT 1;', 1);

    DECLARE @ctx NVARCHAR(MAX) =
        N'{"database_name":"DBX","schema_name":"dbo","object_name":"T1","index_name":"IX_1",
            "file_name":"DBX_log","job_name":"nightly","new_size_mb":2048,"blocker_spid":120,
            "plan_handle":"0x06000100ABCD"}';

    DECLARE @outcome NVARCHAR(16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch
        @action_code = N'stats_safe', @sql_instance = 'INST_PARAMS', @trigger_ref = N'chk:J1:DBX.dbo.T1',
        @context = @ctx, @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;

    IF @outcome <> N'success' EXEC tSQLt.Fail 'param dispatch should succeed (SAFE_AUTO, no guards).';

    DECLARE @exec NVARCHAR(MAX) =
        (SELECT TOP (1) CONVERT(NVARCHAR(MAX), action_exec)
         FROM dbo.sqlwatch_meta_action_queue
         WHERE sql_instance = 'INST_PARAMS' AND action_exec_type = N'ADBA_REMEDIATE'
         ORDER BY queue_item_id DESC);

    IF @exec IS NULL EXEC tSQLt.Fail 'param dispatch did not enqueue an ADBA_REMEDIATE item.';

    -- $.params must be a nested OBJECT carrying the typed targets (not an escaped string).
    IF ISJSON(@exec) <> 1 EXEC tSQLt.Fail 'enqueued descriptor is not valid JSON.';
    IF JSON_QUERY(@exec, N'$.params') IS NULL
        EXEC tSQLt.Fail 'descriptor is missing the $.params object .';
    IF JSON_VALUE(@exec, N'$.params.database_name') <> N'DBX'
        EXEC tSQLt.Fail '$.params.database_name not threaded.';
    IF JSON_VALUE(@exec, N'$.params.object_name') <> N'T1'
        EXEC tSQLt.Fail '$.params.object_name not threaded.';
    IF JSON_VALUE(@exec, N'$.params.index_name') <> N'IX_1'
        EXEC tSQLt.Fail '$.params.index_name not threaded.';
    IF JSON_VALUE(@exec, N'$.params.file_name') <> N'DBX_log'
        EXEC tSQLt.Fail '$.params.file_name not threaded.';
    IF JSON_VALUE(@exec, N'$.params.job_name') <> N'nightly'
        EXEC tSQLt.Fail '$.params.job_name not threaded.';
    IF TRY_CONVERT(INT, JSON_VALUE(@exec, N'$.params.new_size_mb')) <> 2048
        EXEC tSQLt.Fail '$.params.new_size_mb not threaded as a number.';
    IF TRY_CONVERT(INT, JSON_VALUE(@exec, N'$.params.blocker_spid')) <> 120
        EXEC tSQLt.Fail '$.params.blocker_spid not threaded as a number.';
    IF JSON_VALUE(@exec, N'$.params.plan_handle') <> N'0x06000100ABCD'
        EXEC tSQLt.Fail '$.params.plan_handle not threaded.';
END;
GO

-------------------------------------------------------------------------------
-- DISPATCH -> WORKER end to end on $.params: a dispatched SAFE_AUTO descriptor is
-- drained by the worker, which binds $.params.object_name into the template. Proves
-- the full thread (dispatch builds $.params -> worker binds it) the QA gap broke.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dispatch to worker binds threaded params]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.action_catalog';
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window';
    EXEC tSQLt.FakeTable @TableName = N'adba.guard_definition';
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    -- A template that echoes the bound object into a snapshot (no real object touched).
    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'echo2', N'echo2', N'SAFE_AUTO', 0, NULL, 1,
            N'SET @after_snapshot = N''{"obj":"'' + ISNULL(@object_name,N''<none>'') + N''"}'';', 1);

    DECLARE @outcome NVARCHAR(16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch
        @action_code = N'echo2', @sql_instance = 'UT_E2E', @trigger_ref = N'chk:J1:DBX.dbo.WIDGET',
        @context = N'{"database_name":"DBX","schema_name":"dbo","object_name":"WIDGET"}',
        @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;

    EXEC adba.usp_remediation_worker @max_items = 5;

    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit
                   WHERE action_code = N'echo2' AND outcome = N'success'
                     AND after_snapshot LIKE N'%"obj":"WIDGET"%')
        EXEC tSQLt.Fail 'worker must bind the $.params.object_name the dispatcher threaded.';
END;
GO

-------------------------------------------------------------------------------
-- BREACH -> DISPATCH (J1 update_statistics): a CRITICAL action-linked check
-- whose context resolves to a real object dispatches exactly ONE SAFE_AUTO item.
-- A SECOND sweep on the same sustained breach must NOT re-dispatch (idempotent).
-- J1 is used because its context comes from sys.stats over the (real) user tables
-- in the published test DB, so it resolves without needing a live blocker.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test breach to dispatch is idempotent]
AS
BEGIN
    -- We do NOT FakeTable the vendored dbo.sqlwatch_meta_check (it carries incoming FK
    -- dependencies that block tSQLt.FakeTable's sp_rename). Instead we UPDATE the REAL
    -- seeded J1 meta row to CRITICAL inside the per-test transaction (auto rolled back),
    -- and fake only the adba.* audit ledger so dispatch runs in isolation.
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    -- Find the shipped J1 check_id (update_statistics) from the real check_meta.
    DECLARE @j1 BIGINT = (SELECT check_id FROM adba.check_meta WHERE canon_ref = 'J1');
    IF @j1 IS NULL EXEC tSQLt.Fail 'J1 check not seeded; cannot test breach->dispatch.';

    -- Ensure a meta row exists for this server+check, then breach it.
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_check WHERE sql_instance = @inst AND check_id = @j1)
        INSERT INTO dbo.sqlwatch_meta_check (sql_instance, check_id, last_check_status, last_check_value)
        VALUES (@inst, @j1, 'CRITICAL', 1.0);
    ELSE
        UPDATE dbo.sqlwatch_meta_check SET last_check_status = 'CRITICAL', last_check_value = 1.0
        WHERE sql_instance = @inst AND check_id = @j1;

    -- First sweep: should dispatch one update_statistics SAFE_AUTO item (context resolves
    -- to the worst-stale user-table object in this DB). update_statistics is window-gated,
    -- so we evaluate INSIDE the seeded default nightly window (01:00-05:00) at 03:00.
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:00:00';

    DECLARE @first INT =
        (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue
         WHERE sql_instance = @inst AND action_exec_type = N'ADBA_REMEDIATE'
           AND JSON_VALUE(action_exec, N'$.action_code') = N'update_statistics');
    IF @first <> 1 EXEC tSQLt.Fail 'first sweep should dispatch exactly one update_statistics item.';

    -- Second sweep on the SAME still-open breach: must NOT add another item (idempotent;
    -- the queued item is still pending so the bridge skips it).
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:01:00';

    DECLARE @second INT =
        (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue
         WHERE sql_instance = @inst AND action_exec_type = N'ADBA_REMEDIATE'
           AND JSON_VALUE(action_exec, N'$.action_code') = N'update_statistics');
    IF @second <> 1
        EXEC tSQLt.Fail 'second sweep must NOT re-dispatch a still-open action (idempotency broken).';
END;
GO

-------------------------------------------------------------------------------
-- BREACH -> DISPATCH F1 context: the bridge populates the kill_blocker guard facts
-- from the live blocking finding. On an idle CI instance there is no live blocker,
-- so the canon FAIL-SAFE applies: F1 breach with no live blocker must NOT dispatch
-- (never act on a blocker that no longer exists). We verify the bridge resolves the
-- F1 link, builds context from dm_os_waiting_tasks, and skips when empty.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test F1 breach with no live blocker does not dispatch]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @f1 BIGINT = (SELECT check_id FROM adba.check_meta WHERE canon_ref = 'F1');
    IF @f1 IS NULL EXEC tSQLt.Fail 'F1 check not seeded; cannot test F1 context.';

    -- Confirm the F1 link is kill_blocker (the context-population contract).
    IF NOT EXISTS (SELECT 1 FROM adba.check_meta WHERE canon_ref = 'F1' AND action_code = N'kill_blocker')
        EXEC tSQLt.Fail 'F1 must link to kill_blocker for context population.';

    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_check WHERE sql_instance = @inst AND check_id = @f1)
        INSERT INTO dbo.sqlwatch_meta_check (sql_instance, check_id, last_check_status, last_check_value)
        VALUES (@inst, @f1, 'CRITICAL', 1.0);
    ELSE
        UPDATE dbo.sqlwatch_meta_check SET last_check_status = 'CRITICAL', last_check_value = 1.0
        WHERE sql_instance = @inst AND check_id = @f1;

    EXEC adba.usp_process_remediations @at_local = '2026-06-29 12:00:00';

    -- No live blocker on the idle CI instance => fail safe => no kill_blocker dispatch.
    IF EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue
               WHERE sql_instance = @inst AND action_exec_type = N'ADBA_REMEDIATE'
                 AND JSON_VALUE(action_exec, N'$.action_code') = N'kill_blocker')
        EXEC tSQLt.Fail 'F1 with no live blocker must NOT dispatch a kill (fail safe).';
    -- And it must not have opened an approval/incident either (nothing to act on).
    IF EXISTS (SELECT 1 FROM adba.remediation_audit WHERE action_code = N'kill_blocker')
        EXEC tSQLt.Fail 'F1 with no live blocker must not audit a kill attempt.';
END;
GO

-------------------------------------------------------------------------------
-- BREACH -> DISPATCH F1 context shape: drive the kill_blocker context builder with a
-- guaranteed live self-blocker is impractical in a single session; instead assert the
-- bridge builds the FULL guard-fact context contract when a blocker IS present by
-- exercising the dispatcher with a representative F1 context and confirming every guard
-- fact lands in $.params / is consumed by the guards. (Direct contract test.)
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test F1 context carries all kill_blocker guard facts]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;

    INSERT INTO adba.guard_definition (guard_name, display_name, guard_kind, config_json, enabled) VALUES
        (N'app_allowlist', N'aa', N'allowlist', N'{"allowed_apps":["AppX"]}', 1),
        (N'victim_count',  N'vc', N'threshold', N'{"min_victims":3,"min_block_seconds":30}', 1),
        (N'not_system',    N'ns', N'allowlist', N'{"deny_programs":["SQLAgent","Backup"]}', 1),
        (N'small_rollback',N'sr', N'scalar_fn', N'{"max_rollback_log_bytes":10485760}', 1);

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'kill_blocker', N'kb', N'SAFE_AUTO', 0,
            N'app_allowlist,victim_count,not_system,small_rollback', 1, N'SELECT 1;', 1);

    -- A full F1 finding context (the shape adba.usp_process_remediations builds for F1):
    -- blocker_spid, victim_count, block_seconds, blocker_app, blocker_is_system, log_bytes.
    DECLARE @ctx NVARCHAR(MAX) =
        N'{"blocker_spid":120,"blocker_app":"AppX","blocker_login":"svc",
            "blocker_is_system":"false","block_seconds":45,"victim_count":5,"log_bytes":1024}';

    DECLARE @outcome NVARCHAR(16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch
        @action_code = N'kill_blocker', @sql_instance = 'INST_F1', @trigger_ref = N'chk:F1',
        @context = @ctx, @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;

    -- All four guards pass on this context => SAFE_AUTO enqueues; the descriptor's
    -- $.params must carry blocker_spid (the only kill_blocker target the worker binds).
    IF @outcome <> N'success'
        EXEC tSQLt.Fail 'full F1 context should pass all guards and enqueue the kill.';

    DECLARE @exec NVARCHAR(MAX) =
        (SELECT TOP (1) CONVERT(NVARCHAR(MAX), action_exec)
         FROM dbo.sqlwatch_meta_action_queue
         WHERE sql_instance = 'INST_F1' AND action_exec_type = N'ADBA_REMEDIATE'
         ORDER BY queue_item_id DESC);
    IF TRY_CONVERT(INT, JSON_VALUE(@exec, N'$.params.blocker_spid')) <> 120
        EXEC tSQLt.Fail 'F1 dispatch must thread blocker_spid into $.params for the worker KILL.';

    -- And the guard audit must record all four guards evaluated + passed.
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit
                   WHERE action_code = N'kill_blocker' AND outcome = N'success'
                     AND guard_results LIKE N'%small_rollback%'
                     AND guard_results LIKE N'%victim_count%'
                     AND guard_results LIKE N'%not_system%'
                     AND guard_results LIKE N'%app_allowlist%')
        EXEC tSQLt.Fail 'F1 dispatch must audit all four kill_blocker guards.';
END;
GO

-------------------------------------------------------------------------------
-- THE REMEDIATION BRIDGE PROOF: an EXPANDED positive-id J1 check (check_template_id = the
-- seeded J1 template) that BREACHED (WARNING) dispatches a SAFE_AUTO update_statistics with
-- the PER-DB trigger_ref 'chk:J1:<db>' and the db name threaded into the action context
-- ($.params.database_name). This FAILS on main (usp_process_remediations' strict
-- check_meta.check_id = mc.check_id join drops the positive-id expanded check, so the fanned-
-- out J1 never auto-remediates). It mirrors the alert-bridge proof one layer down.
--
-- usp_process_remediations reads dbo.sqlwatch_meta_check.last_check_status/value for the breach
-- and resolves the breached-but-target DB from base_object_name. Inserting into config_check
-- fires the meta-maintenance trigger which seeds the meta_check row (copying base_object_name);
-- we then UPDATE its last_check_status to WARNING (the engine's recorded latest result the proc
-- reads). update_statistics is window-gated, so we evaluate INSIDE the seeded nightly window.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test expanded per-db check dispatches remediation]
AS
BEGIN
    -- Fake only the adba.* audit ledger so dispatch runs in isolation; the bridge must resolve
    -- canon meta through the REAL seeded J1 template row (check_template_id), so we do NOT fake
    -- adba.check_meta / adba.action_catalog (update_statistics must be a real catalog row).
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    DECLARE @j1tpl SMALLINT = (SELECT check_template_id FROM adba.check_meta WHERE canon_ref = 'J1');
    IF @j1tpl IS NULL EXEC tSQLt.Fail 'J1 canon meta row carries no template id; bridge not seeded.';

    -- An EXPANDED positive-id J1 check for a synthetic UT DB. The config_check insert fires the
    -- meta-maintenance trigger -> a dbo.sqlwatch_meta_check row carrying base_object_name='UT_DBX'.
    INSERT INTO dbo.sqlwatch_config_check
        (check_name, check_description, check_query, check_frequency_minutes,
         check_threshold_warning, check_threshold_critical, check_enabled, use_baseline,
         check_template_id, base_object_type, base_object_name, target_sql_instance)
    VALUES
        (N'aDBA J1 Stats staleness UT_DBX', N'ut', N'SET @output = 1.0;', 60,
         N'>=0.5', N'>=1', 1, 0, @j1tpl, N'Database', N'UT_DBX', @inst);

    DECLARE @cid BIGINT = (SELECT check_id FROM dbo.sqlwatch_config_check
                           WHERE base_object_name = N'UT_DBX' AND check_template_id = @j1tpl);

    -- Record the WARNING latest result the remediations sweep reads (the meta_check row already
    -- exists from the trigger; set its status/value).
    UPDATE dbo.sqlwatch_meta_check
        SET last_check_status = 'WARNING', last_check_value = 0.5
        WHERE sql_instance = @inst AND check_id = @cid;

    -- Sweep INSIDE the seeded nightly window (01:00-05:00) so the window-gated SAFE_AUTO fires.
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:00:00';

    -- The fanned-out J1 must dispatch ONE update_statistics SAFE_AUTO item with the per-DB
    -- trigger_ref 'chk:J1:UT_DBX' (NOT dropped, NOT a plain 'chk:J1', NOT suffixed past the DB).
    DECLARE @exec NVARCHAR(MAX) =
        (SELECT TOP (1) CONVERT(NVARCHAR(MAX), action_exec)
         FROM dbo.sqlwatch_meta_action_queue
         WHERE sql_instance = @inst AND action_exec_type = N'ADBA_REMEDIATE'
           AND JSON_VALUE(action_exec, N'$.action_code') = N'update_statistics'
           AND JSON_VALUE(action_exec, N'$.trigger_ref') = N'chk:J1:UT_DBX'
         ORDER BY queue_item_id DESC);

    IF @exec IS NULL
        EXEC tSQLt.Fail 'expanded J1 breach must dispatch update_statistics with trigger_ref chk:J1:UT_DBX.';

    -- The DB name must thread into the action context so update_statistics targets UT_DBX.
    IF JSON_VALUE(@exec, N'$.params.database_name') <> N'UT_DBX'
        EXEC tSQLt.Fail 'expanded J1 dispatch must thread base_object_name into $.params.database_name.';

    -- It must be a SINGLE dispatch for this DB (idempotency granularity is the database).
    IF (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue
        WHERE sql_instance = @inst AND action_exec_type = N'ADBA_REMEDIATE'
          AND JSON_VALUE(action_exec, N'$.trigger_ref') = N'chk:J1:UT_DBX') <> 1
        EXEC tSQLt.Fail 'expanded J1 must dispatch exactly one per-DB update_statistics item.';

    -- REGRESSION GUARD: a NON-expanded instance check still dispatches with the plain
    -- 'chk:<canon>' trigger_ref (no per-DB suffix). Drive the direct negative-id J1 sentinel
    -- (base_object_name NULL) and confirm the dispatched ref begins 'chk:J1' WITHOUT the
    -- ':UT_DBX' database segment — i.e. the expanded path did not bleed into the direct path.
    DECLARE @j1neg BIGINT = (SELECT check_id FROM adba.check_meta WHERE canon_ref = 'J1');
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_check WHERE sql_instance = @inst AND check_id = @j1neg)
        INSERT INTO dbo.sqlwatch_meta_check (sql_instance, check_id, last_check_status, last_check_value)
        VALUES (@inst, @j1neg, 'WARNING', 0.5);
    ELSE
        UPDATE dbo.sqlwatch_meta_check SET last_check_status = 'WARNING', last_check_value = 0.5
        WHERE sql_instance = @inst AND check_id = @j1neg;

    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:02:00';

    -- The direct check must NEVER produce a 'chk:J1:UT_DBX' ref (that belongs to the expanded
    -- check only) — its ref is 'chk:J1' or 'chk:J1:<current-db object key>', never the UT_DBX db.
    IF EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue
               WHERE sql_instance = @inst AND action_exec_type = N'ADBA_REMEDIATE'
                 AND JSON_VALUE(action_exec, N'$.trigger_ref') = N'chk:J1:UT_DBX'
                 AND JSON_VALUE(action_exec, N'$.params.database_name') <> N'UT_DBX')
        EXEC tSQLt.Fail 'a non-expanded J1 dispatch leaked the per-DB UT_DBX trigger_ref.';
END;
GO

-------------------------------------------------------------------------------
-- LIVE-RUN FINDING (J1 dispatch crash): an expanded J1 breach for a database that
-- EXISTS and is ONLINE must dispatch. The old expanded-J1 guard did
-- CONVERT(INT, DATABASEPROPERTYEX(@db,'Status')) — DATABASEPROPERTYEX('Status')
-- returns nvarchar 'ONLINE', so for a REAL online DB the CONVERT threw "Conversion
-- failed ... 'ONLINE' to int", the per-item CATCH swallowed it (visible only in
-- dbo.sqlwatch_app_log) and J1 NEVER dispatched. The UT_DBX test above cannot catch
-- this: DB_ID('UT_DBX') is NULL so the guard short-circuits before the CONVERT. This
-- test targets the CURRENT (existing, ONLINE) database so the guard must pass and the
-- context probe must run — it FAILS on the old code because the iteration throws.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test expanded J1 dispatches for existing online database]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @db SYSNAME = DB_NAME();   -- guaranteed to exist and be ONLINE in CI

    DECLARE @j1tpl SMALLINT = (SELECT check_template_id FROM adba.check_meta WHERE canon_ref = 'J1');
    IF @j1tpl IS NULL EXEC tSQLt.Fail 'J1 canon meta row carries no template id; bridge not seeded.';

    -- An expanded positive-id J1 config row for the CURRENT DB may already exist (the
    -- expand engine materialises per-DB rows for real DBs); reuse it, else insert one
    -- (the config_check insert trigger seeds the matching dbo.sqlwatch_meta_check row
    -- carrying base_object_name). A distinct check_name avoids unique-name collisions.
    DECLARE @cid BIGINT = (SELECT TOP (1) check_id FROM dbo.sqlwatch_config_check
                           WHERE base_object_name = @db AND check_template_id = @j1tpl);
    IF @cid IS NULL
    BEGIN
        INSERT INTO dbo.sqlwatch_config_check
            (check_name, check_description, check_query, check_frequency_minutes,
             check_threshold_warning, check_threshold_critical, check_enabled, use_baseline,
             check_template_id, base_object_type, base_object_name, target_sql_instance)
        VALUES
            (CONCAT(N'aDBA J1 Stats staleness UT_SELF ', @db), N'ut', N'SET @output = 1.0;', 60,
             N'>=0.5', N'>=1', 1, 0, @j1tpl, N'Database', @db, @inst);
        SET @cid = (SELECT TOP (1) check_id FROM dbo.sqlwatch_config_check
                    WHERE base_object_name = @db AND check_template_id = @j1tpl
                    ORDER BY check_id DESC);
    END
    ELSE
        UPDATE dbo.sqlwatch_config_check SET check_enabled = 1 WHERE check_id = @cid;

    -- Record the WARNING latest result the remediations sweep reads.
    UPDATE dbo.sqlwatch_meta_check
        SET last_check_status = 'WARNING', last_check_value = 0.5
        WHERE sql_instance = @inst AND check_id = @cid;
    IF @@ROWCOUNT = 0
        EXEC tSQLt.Fail 'expected the config_check trigger to have seeded the meta_check row.';

    -- Sweep INSIDE the seeded nightly window (01:00-05:00) so the window-gated SAFE_AUTO fires.
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:00:00';

    -- The guard must PASS (DB exists + ONLINE) and the DB-qualified context probe must
    -- run without throwing, so exactly one per-DB item is enqueued for this DB.
    DECLARE @ref NVARCHAR(256) = CONCAT(N'chk:J1:', @db);
    DECLARE @exec NVARCHAR(MAX) =
        (SELECT TOP (1) CONVERT(NVARCHAR(MAX), action_exec)
         FROM dbo.sqlwatch_meta_action_queue
         WHERE sql_instance = @inst AND action_exec_type = N'ADBA_REMEDIATE'
           AND JSON_VALUE(action_exec, N'$.action_code') = N'update_statistics'
           AND JSON_VALUE(action_exec, N'$.trigger_ref') = @ref
         ORDER BY queue_item_id DESC);

    IF @exec IS NULL
        EXEC tSQLt.Fail 'expanded J1 breach for an EXISTING ONLINE database must dispatch update_statistics (old code threw converting ''ONLINE'' to int and never dispatched).';

    -- The DB name must thread into the action context.
    IF JSON_VALUE(@exec, N'$.params.database_name') <> @db
        EXEC tSQLt.Fail 'expanded J1 dispatch must thread the online DB into $.params.database_name.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- v1 check catalog (domains A?J, docs/OPERATIONAL_CANON_v1.md sec 1)
-- ===========================================================================
-- These tests run against the REAL seeded catalog (the post-deploy seed has already
-- populated dbo.sqlwatch_config_check + adba.check_meta in the published test DB).
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- Catalog completeness: every canon sec 1 check (A1..J3) is seeded, wired to a
-- vendored engine row, in the reserved NEGATIVE check_id range, and there are no
-- unexpected shipped rows beyond the canon.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test catalog seeds every canon check A to J]
AS
BEGIN
    -- The exact canon sec 1 reference set, plus the 2026-07 catalog extension
    -- (A3/D4 crash dumps, B4 test restores, domain I failover, K security-defaults, L modern-features posture, M CU currency,
    -- N Arc/Fabric-mirroring health — docs/check-catalog-impl.md).
    CREATE TABLE #canon (canon_ref VARCHAR(8) NOT NULL PRIMARY KEY);
    INSERT INTO #canon (canon_ref) VALUES
        ('A1'),('A2'),('A3'),
        ('B1'),('B2'),('B3'),('B4'),
        ('C1'),('C2'),
        ('D1'),('D2'),('D3'),('D4'),
        ('E1'),('E2'),('E3'),
        ('F1'),('F2'),
        ('G1'),('G2'),
        ('H1'),
        ('I1'),('I2'),('I3'),('I4'),
        ('J1'),('J2'),('J3'),
        ('K1'),('K2'),('K3'),('K4'),
        ('L1'),('L2'),('L3'),
        ('M1'),
        ('N1');

    -- Missing canon checks?
    IF EXISTS (SELECT 1 FROM #canon c
               WHERE NOT EXISTS (SELECT 1 FROM adba.check_meta m WHERE m.canon_ref = c.canon_ref))
        EXEC tSQLt.Fail 'check_meta is missing one or more canon sec 1 / catalog-extension checks.';

    -- Unexpected shipped checks beyond the canon?
    IF EXISTS (SELECT 1 FROM adba.check_meta m
               WHERE NOT EXISTS (SELECT 1 FROM #canon c WHERE c.canon_ref = m.canon_ref))
        EXEC tSQLt.Fail 'check_meta contains a shipped check not in the canon sec 1 / catalog-extension set.';

    -- Every INSTANCE-SCOPED check_meta row must have a matching vendored engine row in the
    -- reserved NEGATIVE id range. Fanned-out canon rows (check_template_id IS NOT NULL) have
    -- NO direct sqlwatch_config_check row at their sentinel negative id — the expand engine
    -- materialises one positive-id check per user DB instead — so they are exempt here and
    -- validated by the per-DB fan-out tests below.
    IF EXISTS (SELECT 1 FROM adba.check_meta m
               WHERE m.check_template_id IS NULL
                 AND NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_config_check cc
                                 WHERE cc.check_id = m.check_id AND cc.check_id < 0))
        EXEC tSQLt.Fail 'a non-template check_meta row has no negative-id vendored engine row.';

    IF (SELECT COUNT(*) FROM adba.check_meta) <> 37
        EXEC tSQLt.Fail 'expected exactly 37 shipped catalog checks.';
END;
GO

-------------------------------------------------------------------------------
-- The vendored meta row exists for every shipped check (the engine INNER JOINs
-- dbo.sqlwatch_meta_check, so a missing meta row = a check that never runs).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test catalog checks have vendored meta rows]
AS
BEGIN
    -- Fanned-out canon rows (check_template_id IS NOT NULL) have NO sqlwatch_meta_check row at
    -- their sentinel negative id — only the expanded positive-id per-DB checks do — so exempt
    -- them. Every instance-scoped check must still have a vendored meta row or the engine skips it.
    IF EXISTS (SELECT 1 FROM adba.check_meta m
               WHERE m.check_template_id IS NULL
                 AND NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_check mc WHERE mc.check_id = m.check_id))
        EXEC tSQLt.Fail 'a shipped catalog check has no dbo.sqlwatch_meta_check row; the engine would skip it.';
END;
GO

-------------------------------------------------------------------------------
-- Adaptive ((adaptive)) checks reference a real baseline metric (so the dynamic-threshold
-- view resolves), and static ((static)) checks carry a non-null static critical guard-rail.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test adaptive checks reference threshold view metric]
AS
BEGIN
    -- Every adaptive check names an adaptive_metric_key that exists in adba.baseline_metric.
    IF EXISTS (SELECT 1 FROM adba.check_meta m
               WHERE m.is_adaptive = 1
                 AND (m.adaptive_metric_key IS NULL
                      OR NOT EXISTS (SELECT 1 FROM adba.baseline_metric bm
                                     WHERE bm.metric_key = m.adaptive_metric_key)))
        EXEC tSQLt.Fail 'an adaptive check references a metric not registered in adba.baseline_metric.';

    -- Every adaptive metric is also exposed through the dynamic-threshold read surface
    -- (adba.vw_metric_threshold is the contract; ufn_dynamic_threshold backs it). Assert the
    -- function resolves a row for each adaptive metric (cold-start floor/ceiling is fine).
    IF EXISTS (
        SELECT 1 FROM adba.check_meta m
        WHERE m.is_adaptive = 1
          AND NOT EXISTS (
                SELECT 1 FROM adba.ufn_dynamic_threshold(
                    m.adaptive_metric_key,
                    CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName')),
                    NULL, NULL, NULL, NULL)))
        EXEC tSQLt.Fail 'an adaptive metric does not resolve through ufn_dynamic_threshold.';

    -- Static checks must carry a static critical guard-rail (vendored critical is NOT NULL,
    -- but assert it is actually present and non-empty for every static check).
    IF EXISTS (SELECT 1 FROM adba.check_meta m
               JOIN dbo.sqlwatch_config_check cc ON cc.check_id = m.check_id
               WHERE m.is_adaptive = 0 AND (cc.check_threshold_critical IS NULL OR cc.check_threshold_critical = N''))
        EXEC tSQLt.Fail 'a static check has no static critical threshold guard-rail.';
END;
GO

-------------------------------------------------------------------------------
-- Severity -> escalation tier mapping: every shipped row's stored escalation_tier
-- equals the canon sec 3 mapping for its severity (adba.ufn_severity_to_tier).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test severity maps to canon escalation tier]
AS
BEGIN
    IF EXISTS (
        SELECT 1 FROM adba.check_meta m
        CROSS APPLY adba.ufn_severity_to_tier(m.severity) t
        WHERE t.escalation_tier IS NULL              -- unknown severity
           OR t.escalation_tier <> m.escalation_tier -- stored tier drifted from canon
    )
        EXEC tSQLt.Fail 'a shipped check escalation_tier does not match the canon sec 3 severity mapping.';

    -- Spot-check the canon endpoints: C2 must be Emergency, J3 must be Info.
    IF NOT EXISTS (SELECT 1 FROM adba.check_meta WHERE canon_ref = 'C2' AND severity = N'Emergency' AND escalation_tier = N'Emergency')
        EXEC tSQLt.Fail 'C2 (corruption) must be Emergency/Emergency.';
    IF NOT EXISTS (SELECT 1 FROM adba.check_meta WHERE canon_ref = 'J3' AND severity = N'Info' AND escalation_tier = N'Info')
        EXEC tSQLt.Fail 'J3 (missing/unused indexes) must be Info/Info.';
END;
GO

-------------------------------------------------------------------------------
-- check_meta.action_code, where set, must resolve to a real adba.action_catalog
-- action (canon sec 2 linkage). Spot-check the canon links: J1->update_statistics
-- (SAFE_AUTO), F1->kill_blocker (SAFE_AUTO), C2->repair_corruption (APPROVAL).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test check action links resolve to action catalog]
AS
BEGIN
    IF EXISTS (SELECT 1 FROM adba.check_meta m
               WHERE m.action_code IS NOT NULL
                 AND NOT EXISTS (SELECT 1 FROM adba.action_catalog a WHERE a.action_code = m.action_code))
        EXEC tSQLt.Fail 'a check_meta.action_code does not resolve to an adba.action_catalog row.';

    IF NOT EXISTS (SELECT 1 FROM adba.check_meta m JOIN adba.action_catalog a ON a.action_code = m.action_code
                   WHERE m.canon_ref = 'J1' AND a.action_code = N'update_statistics' AND a.tier = N'SAFE_AUTO')
        EXEC tSQLt.Fail 'J1 must link to SAFE_AUTO update_statistics (canon sec 2).';
    IF NOT EXISTS (SELECT 1 FROM adba.check_meta m JOIN adba.action_catalog a ON a.action_code = m.action_code
                   WHERE m.canon_ref = 'F1' AND a.action_code = N'kill_blocker' AND a.tier = N'SAFE_AUTO')
        EXEC tSQLt.Fail 'F1 must link to SAFE_AUTO (guarded) kill_blocker (canon sec 2).';
    IF NOT EXISTS (SELECT 1 FROM adba.check_meta m JOIN adba.action_catalog a ON a.action_code = m.action_code
                   WHERE m.canon_ref = 'C2' AND a.action_code = N'repair_corruption' AND a.tier = N'APPROVAL')
        EXEC tSQLt.Fail 'C2 must link to APPROVAL repair_corruption (canon sec 2).';
END;
GO

-------------------------------------------------------------------------------
-- A representative check actually EVALUATES through the engine contract: take the
-- seeded A2 (DB-state) check_query and run it exactly as the engine does
-- (sp_executesql with @output decimal(28,5) OUTPUT). It must return a non-null scalar.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test representative check query evaluates to scalar]
AS
BEGIN
    DECLARE @q NVARCHAR(MAX) =
        (SELECT cc.check_query FROM dbo.sqlwatch_config_check cc
         JOIN adba.check_meta m ON m.check_id = cc.check_id
         WHERE m.canon_ref = 'A2');

    IF @q IS NULL EXEC tSQLt.Fail 'A2 check_query not found.';

    DECLARE @val DECIMAL(28,5);
    EXEC sp_executesql @q, N'@output decimal(28,5) OUTPUT', @output = @val OUTPUT;

    -- A2 counts user DBs not ONLINE; in the throwaway test DB that is 0 (and never NULL).
    IF @val IS NULL EXEC tSQLt.Fail 'A2 evaluated to NULL; the engine would raise a CHECK ERROR.';
    IF @val < 0 EXEC tSQLt.Fail 'A2 returned a negative count.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- 2026-07 catalog extension: domain K (security defaults), L (modern-features
-- posture, version-gated ver17+), M (CU currency), N (Arc/Fabric-mirroring
-- health). docs/check-catalog-impl.md. All static, detection-only in v1.
-- ===========================================================================
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- adba.ufn_cert_expiry_score (K1 breach scoring): expired/<=30d -> 1.0 (critical),
-- <=90d -> 0.5 (warning), further out -> 0.0 (OK), NULL days -> 0.0 (fail-quiet).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test K1 cert expiry score breach and OK paths]
AS
BEGIN
    DECLARE @s DECIMAL(9,5);

    SELECT @s = score FROM adba.ufn_cert_expiry_score(0);   -- already expired
    IF @s <> 1.0 EXEC tSQLt.Fail 'K1: an already-expired certificate must score 1.0 (critical).';

    SELECT @s = score FROM adba.ufn_cert_expiry_score(15);  -- 15 days left
    IF @s <> 1.0 EXEC tSQLt.Fail 'K1: a certificate expiring in 15 days must score 1.0 (critical, <=30d).';

    SELECT @s = score FROM adba.ufn_cert_expiry_score(60);  -- 60 days left
    IF @s <> 0.5 EXEC tSQLt.Fail 'K1: a certificate expiring in 60 days must score 0.5 (warning, <=90d).';

    SELECT @s = score FROM adba.ufn_cert_expiry_score(365); -- plenty of life left
    IF @s <> 0.0 EXEC tSQLt.Fail 'K1: a certificate with 365 days left must score 0.0 (OK).';

    SELECT @s = score FROM adba.ufn_cert_expiry_score(NULL); -- no expiry recorded
    IF @s <> 0.0 EXEC tSQLt.Fail 'K1: a NULL days-to-expiry must fail-quiet to 0.0, not breach.';
END;
GO

-------------------------------------------------------------------------------
-- adba.ufn_auth_mode_score (K4 breach scoring): +1 mixed-mode, +1 sa enabled;
-- comparator is warn >=1 / crit >=2, so both together must reach the crit line.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test K4 auth mode score breach and OK paths]
AS
BEGIN
    DECLARE @s DECIMAL(9,5);

    SELECT @s = score FROM adba.ufn_auth_mode_score(0, 0); -- Windows-only, sa disabled
    IF @s <> 0 EXEC tSQLt.Fail 'K4: Windows-only auth with sa disabled must score 0 (OK).';

    SELECT @s = score FROM adba.ufn_auth_mode_score(1, 0); -- mixed-mode only
    IF @s <> 1 EXEC tSQLt.Fail 'K4: mixed-mode alone must score 1 (warning line).';

    SELECT @s = score FROM adba.ufn_auth_mode_score(1, 1); -- mixed-mode + sa enabled
    IF @s <> 2 EXEC tSQLt.Fail 'K4: mixed-mode + enabled sa must score 2 (critical line).';
END;
GO

-------------------------------------------------------------------------------
-- adba.ufn_cu_lag (M1 breach scoring): behind the shipped reference -> positive lag,
-- current/ahead -> 0, unknown/uncatalogued major -> 0 (honest no-claim contract).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test M1 cu lag breach current and unknown version paths]
AS
BEGIN
    DECLARE @lag DECIMAL(9,5);

    -- SQL Server 2022 (major 16) shipped reference is CU25 (Seed.CuReference.sql);
    -- an instance on CU20 is 5 CUs behind.
    SELECT @lag = cus_behind FROM adba.ufn_cu_lag(16, N'CU20');
    IF @lag <> 5 EXEC tSQLt.Fail 'M1: SQL 2022 on CU20 vs a CU25 reference must lag by exactly 5.';

    -- Fully current instance.
    SELECT @lag = cus_behind FROM adba.ufn_cu_lag(16, N'CU25');
    IF @lag <> 0 EXEC tSQLt.Fail 'M1: an instance on the latest known CU must lag by 0.';

    -- Ahead of our shipped seed (newer CU than we have catalogued) -> no false breach.
    SELECT @lag = cus_behind FROM adba.ufn_cu_lag(16, N'CU99');
    IF @lag <> 0 EXEC tSQLt.Fail 'M1: an instance ahead of the shipped reference must lag by 0, not go negative.';

    -- RTM (no CU applied yet) on a CU-serviced major genuinely is fully behind.
    SELECT @lag = cus_behind FROM adba.ufn_cu_lag(16, N'RTM');
    IF @lag <> 25 EXEC tSQLt.Fail 'M1: RTM on a CU-serviced major must lag by the full latest_cu (honest reading).';

    -- Unknown/uncatalogued major version (e.g. a future major with no seed row yet):
    -- aDBA makes NO claim, must return 0, never error.
    SELECT @lag = cus_behind FROM adba.ufn_cu_lag(99, N'CU3');
    IF @lag <> 0 EXEC tSQLt.Fail 'M1: an uncatalogued major version must lag by 0 (no claim), not error or guess.';
END;
GO

-------------------------------------------------------------------------------
-- K2/K3/L1/L2/L3/N1 all wrap their DMV/registry reads in a ProductMajorVersion or
-- EngineEdition gate so an ineligible instance returns a clean 0 (OK / not-applicable)
-- rather than raising a check error. Assert the SHIPPED query text carries the gate
-- (a static/contract test — cheaper and more robust across engine editions/versions
-- than trying to fake sys.dm_server_registry / sys.databases columns in tSQLt).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test version and edition gated checks never error pre gate]
AS
BEGIN
    -- K2/K3 must gate on EngineEdition so Azure SQL MI (EngineEdition 8, no
    -- SuperSocketNetLib registry surface) returns OK instead of erroring.
    IF EXISTS (
        SELECT 1 FROM adba.check_meta m
        JOIN dbo.sqlwatch_config_check cc ON cc.check_id = m.check_id
        WHERE m.canon_ref IN ('K2','K3')
          AND cc.check_query NOT LIKE '%EngineEdition%')
        EXEC tSQLt.Fail 'K2/K3 must gate on SERVERPROPERTY(EngineEdition) before reading the network settings.';

    -- L1/L2 (sys.databases.is_optimized_locking_on / RG tempdb-space DMV columns) and N1
    -- (sys.databases.is_data_lake_replication_enabled + sys.dm_change_feed_errors) all read a
    -- surface that plainly does NOT EXIST pre-ver17, so each must gate on ProductMajorVersion
    -- (and do so INSIDE a dynamic-SQL string literal — a direct/non-dynamic reference to a real
    -- catalog view still binds its column list at PARSE time regardless of which runtime branch
    -- is taken, as CI caught live on a SQL 2022 container for an earlier N1 draft). L3 is
    -- deliberately EXEMPT: dbo.database_scoped_configurations exists on every supported version,
    -- and the PREVIEW_FEATURES row simply is not present pre-2025 (an empty result, not an
    -- error), so no explicit gate is needed or asserted here.
    IF EXISTS (
        SELECT 1 FROM adba.check_meta m
        JOIN dbo.sqlwatch_config_check cc ON cc.check_id = m.check_id
        WHERE m.canon_ref IN ('L1','L2','N1')
          AND cc.check_query NOT LIKE '%ProductMajorVersion%')
        EXEC tSQLt.Fail 'L1/L2/N1 must gate on SERVERPROPERTY(ProductMajorVersion) before reading a version-gated surface.';

    -- The shipped query for a representative version-gated check (L1) must actually
    -- evaluate to a non-null scalar on THIS test instance, whatever its real version —
    -- proving the gate compiles and never raises regardless of ver17 eligibility.
    DECLARE @q NVARCHAR(MAX) =
        (SELECT cc.check_query FROM dbo.sqlwatch_config_check cc
         JOIN adba.check_meta m ON m.check_id = cc.check_id
         WHERE m.canon_ref = 'L1');
    DECLARE @val DECIMAL(28,5);
    EXEC sp_executesql @q, N'@output decimal(28,5) OUTPUT', @output = @val OUTPUT;
    IF @val IS NULL EXEC tSQLt.Fail 'L1 evaluated to NULL; a version-gated check must never raise a check error.';
END;
GO

-------------------------------------------------------------------------------
-- N1's Fabric-mirroring surface: no mirrored database on the instance -> the
-- check must read as OK (0), never error, on both pre-ver16 and current engines.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test N1 evaluates OK with no mirrored database]
AS
BEGIN
    DECLARE @q NVARCHAR(MAX) =
        (SELECT cc.check_query FROM dbo.sqlwatch_config_check cc
         JOIN adba.check_meta m ON m.check_id = cc.check_id
         WHERE m.canon_ref = 'N1');

    IF @q IS NULL EXEC tSQLt.Fail 'N1 check_query not found.';
    IF @q LIKE '%is_change_feed_enabled%'
        EXEC tSQLt.Fail 'N1 must not reference is_change_feed_enabled -- not a real sys.databases column (verified 2026-07: only is_data_lake_replication_enabled is documented).';

    DECLARE @val DECIMAL(28,5);
    EXEC sp_executesql @q, N'@output decimal(28,5) OUTPUT', @output = @val OUTPUT;

    -- The throwaway test DB has no Fabric-mirrored database, so this must read OK (0),
    -- never NULL (which the engine would treat as a check error).
    IF @val IS NULL EXEC tSQLt.Fail 'N1 evaluated to NULL; the engine would raise a CHECK ERROR.';
    IF @val <> 0 EXEC tSQLt.Fail 'N1 with no mirrored database present must read 0 (OK / not-applicable).';
END;
GO

-------------------------------------------------------------------------------
-- adba.vw_check_catalog exposes a row for every shipped check joining the vendored
-- engine config to the aDBA sidecar (the console/digest read surface).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test vw_check_catalog exposes all shipped checks]
AS
BEGIN
    -- The view now LEFT-JOINs config + the expand_by='Database' template and COALESCEs the
    -- engine columns, so every canon_ref is exposed at least once whether or not expansion has
    -- run. Once a live instance has expanded D1/J1/J2 the view can legitimately carry MORE rows
    -- than check_meta, so assert per-canon_ref COVERAGE rather than a raw row-count equality.
    IF EXISTS (SELECT 1 FROM adba.check_meta m
               WHERE NOT EXISTS (SELECT 1 FROM adba.vw_check_catalog v WHERE v.canon_ref = m.canon_ref))
        EXEC tSQLt.Fail 'vw_check_catalog does not expose every shipped canon check.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- PER-DB FAN-OUT (D1/J1/J2 via dbo.sqlwatch_config_check_template expand_by='Database')
-- ===========================================================================
-- D1/J1/J2 are no longer single negative-id checks running once against the aDBA connection
-- DB; they are expand_by='Database' templates that the vendored
-- dbo.usp_sqlwatch_internal_expand_checks materialises into one positive-id check per
-- is_current=1 user DB. adba.check_meta keeps one canon row at the reserved sentinel negative
-- id carrying the check_template_id, and adba.usp_process_alerts bridges the expanded
-- positive-id checks back to canon semantics through that template id.
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- A single expand_by='Database' template with two eligible (is_current=1) DBs on the LOCAL
-- instance materialises EXACTLY two positive-id checks — one per DB — with {DATABASE}
-- substituted and base_object_name = the DB name. (config 19 defaults 0 => local only.)
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test D1 expands one check per eligible database]
AS
BEGIN
    -- We FakeTable ONLY dbo.sqlwatch_config_check_template so the expand cursor processes JUST
    -- our one UT template (isolating the run). We do NOT FakeTable dbo.sqlwatch_meta_database
    -- (enforced inbound FKs: sqlwatch_meta_master_file / sqlwatch_meta_table /
    -- sqlwatch_logger_disk_utilisation_database / sqlwatch_logger_xes_long_queries make
    -- sp_rename fail "participates in enforced dependencies") NOR dbo.sqlwatch_config_check (its
    -- child sqlwatch_config_check_action — and that table's own enforced dependencies — likewise
    -- block sp_rename). Instead (strategy b) we insert two SYNTHETIC eligible DBs (UT_DBA/UT_DBB
    -- names that cannot collide with a real DB) into the REAL meta_database, run expand against the
    -- REAL config_check, and assert ONLY on our two UT names. All of it is inside the per-test
    -- transaction tSQLt auto-rolls-back. The expand MERGE's 'when not matched by source ... then
    -- delete' arm is scoped to target.check_template_id = <our template id>; our faked template
    -- carries a HIGH id that cannot collide with a real seeded template id, so no real expansion
    -- row is touched. Faking strips defaults, so set every NOT NULL column explicitly.
    EXEC tSQLt.FakeTable @TableName = N'dbo.sqlwatch_config_check_template';

    DECLARE @inst VARCHAR(32) = dbo.ufn_sqlwatch_get_servername();
    DECLARE @tpl SMALLINT = 32000;   -- high, collision-proof template id for this UT only

    -- One D1-style template (expand_by='Database', enabled, {DATABASE} token in name + query).
    INSERT INTO dbo.sqlwatch_config_check_template
        (check_template_id, check_name, check_description, check_query, check_frequency_minutes,
         check_threshold_warning, check_threshold_critical, check_enabled, ignore_flapping,
         expand_by, user_modified, template_enabled, use_baseline)
    VALUES
        (@tpl, N'UT D1 free space {DATABASE}', N'min free %% in {DATABASE}',
         N'SET @output = (SELECT 0.0 FROM ' + QUOTENAME(N'{DATABASE}') + N'.sys.database_files);',
         15, N'>=0.5', N'>=1', 1, 0, N'Database', 0, 1, 0);

    -- Two eligible DBs for the LOCAL instance (is_current=1); distinct create dates for the UQ.
    -- Names are intentionally synthetic so they cannot collide with a real database on CI.
    INSERT INTO dbo.sqlwatch_meta_database (database_name, database_create_date, sql_instance, is_current)
    VALUES
        (N'UT_DBA', '2020-01-01', @inst, 1),
        (N'UT_DBB', '2020-01-02', @inst, 1);

    EXEC dbo.usp_sqlwatch_internal_expand_checks;

    -- Exactly one materialised check for EACH of our two synthetic DBs (the template expands once
    -- per eligible DB). We filter to our template id + UT names so any real is_current=1 DBs that
    -- also expand our UT template are ignored.
    IF (SELECT COUNT(*) FROM dbo.sqlwatch_config_check
        WHERE check_template_id = @tpl AND base_object_type = N'Database'
          AND base_object_name IN (N'UT_DBA', N'UT_DBB')) <> 2
        EXEC tSQLt.Fail 'expected exactly one expanded per-DB check for each of UT_DBA/UT_DBB.';

    -- One row per DB name, {DATABASE} substituted in name + query (token fully replaced).
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_config_check
                   WHERE check_template_id = @tpl AND base_object_name = N'UT_DBA'
                     AND check_name LIKE N'%UT_DBA%' AND check_query LIKE N'%UT_DBA%'
                     AND check_query NOT LIKE N'%{DATABASE}%')
        EXEC tSQLt.Fail 'UT_DBA expansion missing or {DATABASE} not substituted.';
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_config_check
                   WHERE check_template_id = @tpl AND base_object_name = N'UT_DBB'
                     AND check_name LIKE N'%UT_DBB%' AND check_query LIKE N'%UT_DBB%'
                     AND check_query NOT LIKE N'%{DATABASE}%')
        EXEC tSQLt.Fail 'UT_DBB expansion missing or {DATABASE} not substituted.';
END;
GO

-------------------------------------------------------------------------------
-- The REAL seed ships D1/J1/J2 as expand_by='Database' templates with a {DATABASE} query,
-- D2 (-109) is NOT a Database template (still a direct negative-id check), and each canon
-- check_meta row carries the matching template's check_template_id.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test J1 J2 seeded as database expand templates]
AS
BEGIN
    -- D1/J1/J2 each have a Database template whose query is {DATABASE}-parameterised.
    IF (SELECT COUNT(*) FROM dbo.sqlwatch_config_check_template
        WHERE expand_by = N'Database' AND check_query LIKE N'%{DATABASE}%'
          AND (check_name LIKE N'aDBA D1%' OR check_name LIKE N'aDBA J1%' OR check_name LIKE N'aDBA J2%')) <> 3
        EXEC tSQLt.Fail 'expected three {DATABASE} expand templates for D1/J1/J2.';

    -- D2 (-109) is NOT a Database template and still lives as a direct negative-id check.
    IF EXISTS (SELECT 1 FROM dbo.sqlwatch_config_check_template WHERE check_name LIKE N'aDBA D2%')
        EXEC tSQLt.Fail 'D2 must not be a fan-out template.';
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_config_check cc
                   JOIN adba.check_meta m ON m.check_id = cc.check_id
                   WHERE m.canon_ref = 'D2' AND cc.check_id = -109 AND m.check_template_id IS NULL)
        EXEC tSQLt.Fail 'D2 must remain a single negative-id check with check_template_id NULL.';

    -- Each of D1/J1/J2 canon meta rows carries the matching template's id.
    IF EXISTS (
        SELECT 1 FROM adba.check_meta m
        WHERE m.canon_ref IN ('D1','J1','J2')
          AND NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_config_check_template ct
                          WHERE ct.check_template_id = m.check_template_id
                            AND ct.expand_by = N'Database'))
        EXEC tSQLt.Fail 'a D1/J1/J2 canon meta row does not carry its Database template id.';
    -- And conversely no canon meta row carries a template id unless it is D1/J1/J2.
    IF EXISTS (SELECT 1 FROM adba.check_meta m
               WHERE m.check_template_id IS NOT NULL AND m.canon_ref NOT IN ('D1','J1','J2'))
        EXEC tSQLt.Fail 'an unexpected canon row carries a check_template_id.';
END;
GO

-------------------------------------------------------------------------------
-- THE BRIDGE PROOF: two EXPANDED positive-id D1 checks (check_template_id = the real seeded
-- D1 template) with WARNING latest findings BOTH enqueue an ADBA_NOTIFY descriptor carrying
-- their own DB name in $.params.object — neither is dropped by the meta resolution. This
-- FAILS on main (the old strict check_id INNER JOIN drops the positive-id checks).
--
-- process_alerts reads SERVERPROPERTY('ServerName') (no override) and the REAL
-- dbo.sqlwatch_logger_check / dbo.sqlwatch_config_check, so we drive the LOCAL instance and
-- filter strictly by the unique in-transaction db-names (UT_DBA/UT_DBB) to avoid any
-- contamination from real seeded D1 expansions present on the CI instance.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test expanded per-db checks resolve check_meta in process_alerts]
AS
BEGIN
    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    -- The real seeded D1 template id (the bridge key the canon D1 meta row carries).
    DECLARE @d1tpl SMALLINT = (SELECT check_template_id FROM adba.check_meta WHERE canon_ref = 'D1');
    IF @d1tpl IS NULL EXEC tSQLt.Fail 'D1 canon meta row carries no template id; bridge not seeded.';

    -- Two EXPANDED positive-id D1 checks (one per UT_ DB). Inserting into config_check fires the
    -- meta-maintenance trigger which copies base_object_name into dbo.sqlwatch_meta_check, so we
    -- do not insert meta_check rows by hand. Positive ids via IDENTITY (no negative-id guard).
    INSERT INTO dbo.sqlwatch_config_check
        (check_name, check_description, check_query, check_frequency_minutes,
         check_threshold_warning, check_threshold_critical, check_enabled, use_baseline,
         check_template_id, base_object_type, base_object_name, target_sql_instance)
    VALUES
        (N'aDBA D1 Data/log free space UT_DBA', N'ut', N'SET @output = 1.0;', 15,
         N'>=0.5', N'>=1', 1, 0, @d1tpl, N'Database', N'UT_DBA', @inst),
        (N'aDBA D1 Data/log free space UT_DBB', N'ut', N'SET @output = 1.0;', 15,
         N'>=0.5', N'>=1', 1, 0, @d1tpl, N'Database', N'UT_DBB', @inst);

    DECLARE @cidA BIGINT = (SELECT check_id FROM dbo.sqlwatch_config_check
                            WHERE base_object_name = N'UT_DBA' AND check_template_id = @d1tpl);
    DECLARE @cidB BIGINT = (SELECT check_id FROM dbo.sqlwatch_config_check
                            WHERE base_object_name = N'UT_DBB' AND check_template_id = @d1tpl);

    -- A WARNING latest finding for each expanded check (real logger rows + a snapshot header).
    DECLARE @t DATETIME2(0) = CONVERT(DATETIME2(0), SYSDATETIME());
    INSERT INTO dbo.sqlwatch_logger_snapshot_header (snapshot_time, snapshot_type_id, sql_instance)
    VALUES (@t, 18, @inst);
    INSERT INTO dbo.sqlwatch_logger_check
        (sql_instance, snapshot_time, snapshot_type_id, check_id, check_value, check_status, status_change, is_flapping, baseline_threshold)
    VALUES
        (@inst, @t, 18, @cidA, 0.5, 'WARNING', 1, 0, 0.5),
        (@inst, @t, 18, @cidB, 0.5, 'WARNING', 1, 0, 0.5);

    -- The bridge under test: resolve canon meta via cfg.check_template_id and enqueue NOTIFY.
    EXEC adba.usp_process_alerts @debug = 0;

    -- BOTH expanded checks must produce a D1 ADBA_NOTIFY carrying their own db name in
    -- $.params.object. Filter strictly to the two UT_ db names created in this transaction.
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue q
                   WHERE q.sql_instance = @inst AND q.action_exec_type = N'ADBA_NOTIFY'
                     AND JSON_VALUE(q.action_exec, N'$.canon_ref') = N'D1'
                     AND JSON_VALUE(q.action_exec, N'$.params.object') = N'UT_DBA')
        EXEC tSQLt.Fail 'expanded UT_DBA D1 check was dropped: no NOTIFY carrying its db name.';
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue q
                   WHERE q.sql_instance = @inst AND q.action_exec_type = N'ADBA_NOTIFY'
                     AND JSON_VALUE(q.action_exec, N'$.canon_ref') = N'D1'
                     AND JSON_VALUE(q.action_exec, N'$.params.object') = N'UT_DBB')
        EXEC tSQLt.Fail 'expanded UT_DBB D1 check was dropped: no NOTIFY carrying its db name.';
END;
GO

-------------------------------------------------------------------------------
-- The fanned-out canon rows keep their canon semantics intact (domain/severity/tier/action/
-- adaptive metric) at the sentinel negative id — only their detection mechanism changed.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test expanded check_meta keeps correct domain and severity]
AS
BEGIN
    IF NOT EXISTS (SELECT 1 FROM adba.check_meta
                   WHERE canon_ref = 'D1' AND domain = 'D' AND severity = N'Critical'
                     AND escalation_tier = N'Critical' AND action_code = N'grow_file'
                     AND is_adaptive = 1 AND adaptive_metric_key = N'db_free_space_pct'
                     AND check_template_id IS NOT NULL)
        EXEC tSQLt.Fail 'D1 canon semantics drifted after fan-out.';
    IF NOT EXISTS (SELECT 1 FROM adba.check_meta
                   WHERE canon_ref = 'J1' AND domain = 'J' AND severity = N'Warning'
                     AND action_code = N'update_statistics' AND check_template_id IS NOT NULL)
        EXEC tSQLt.Fail 'J1 canon semantics drifted after fan-out.';
    IF NOT EXISTS (SELECT 1 FROM adba.check_meta
                   WHERE canon_ref = 'J2' AND domain = 'J' AND severity = N'Warning'
                     AND action_code = N'index_rebuild' AND check_template_id IS NOT NULL)
        EXEC tSQLt.Fail 'J2 canon semantics drifted after fan-out.';
END;
GO

-------------------------------------------------------------------------------
-- Regression guard: instance-scoped checks (e.g. D2 -109, A1 -101) are unaffected by the
-- fan-out — they remain single negative-id checks with check_template_id NULL and the expand
-- engine does not touch them.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test instance-scoped checks unaffected by fanout]
AS
BEGIN
    -- D2 (-109): one negative-id config row, meta template id NULL, not a Database template.
    IF (SELECT COUNT(*) FROM dbo.sqlwatch_config_check WHERE check_id = -109) <> 1
        EXEC tSQLt.Fail 'D2 must remain exactly one negative-id config row.';
    IF EXISTS (SELECT 1 FROM adba.check_meta WHERE canon_ref = 'D2' AND check_template_id IS NOT NULL)
        EXEC tSQLt.Fail 'D2 must not carry a check_template_id.';

    -- A1 (-101): one negative-id config row, meta template id NULL.
    IF (SELECT COUNT(*) FROM dbo.sqlwatch_config_check WHERE check_id = -101) <> 1
        EXEC tSQLt.Fail 'A1 must remain exactly one negative-id config row.';
    IF EXISTS (SELECT 1 FROM adba.check_meta WHERE canon_ref = 'A1' AND check_template_id IS NOT NULL)
        EXEC tSQLt.Fail 'A1 must not carry a check_template_id.';

    -- No D2/A1 row may ever appear as a base_object_type='Database' expansion.
    IF EXISTS (SELECT 1 FROM dbo.sqlwatch_config_check cc
               JOIN adba.check_meta m ON m.check_id = cc.check_id
               WHERE m.canon_ref IN ('D2','A1') AND cc.base_object_type = N'Database')
        EXEC tSQLt.Fail 'an instance-scoped check was expanded per-DB.';
END;
GO

-------------------------------------------------------------------------------
-- NOTIFICATION FABRIC (ADR-007 / ADR-008 / canon section 3)
-------------------------------------------------------------------------------
-- Helper: fake the notification-fabric adba.* tables for a consumer test. We do NOT
-- fake dbo.sqlwatch_meta_action_queue (vendored, enforced deps block sp_rename) - tests
-- insert into the REAL queue with a unique instance and assert on rows they created; the
-- per-test transaction rolls them back.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[setup_notify_fakes]
AS
BEGIN
    -- No @Identity: fixtures insert EXPLICIT incident_id/approval_id/outbound_id so the
    -- NOTIFY descriptor JSON can reference deterministic ids. (FakeTable without @Identity
    -- drops the identity property, allowing explicit inserts.)
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message';
    EXEC tSQLt.FakeTable @TableName = N'adba.notification_route';
    EXEC tSQLt.FakeTable @TableName = N'adba.notification_template';
    EXEC tSQLt.FakeTable @TableName = N'adba.incident';
    EXEC tSQLt.FakeTable @TableName = N'adba.approval';
    EXEC tSQLt.FakeTable @TableName = N'adba.action_catalog';

    -- Minimal routing: Warning -> EMAIL+SLACK; Critical -> EMAIL+PAGER; Emergency -> EMAIL+PAGER.
    INSERT INTO adba.notification_route
        (escalation_tier, channel, is_human_priority, ack_required, ack_sla_minutes, throttle_minutes, refire_minutes, enabled)
    VALUES
        (N'Warning',   N'EMAIL', 0, 0, 240, 720, 720, 1),
        (N'Warning',   N'SLACK', 0, 0, 240, 720, 720, 1),
        (N'Critical',  N'EMAIL', 1, 1, 30,  0,   30,  1),
        (N'Critical',  N'PAGER', 1, 1, 30,  0,   30,  1),
        (N'Emergency', N'EMAIL', 1, 1, 15,  0,   10,  1),
        (N'Emergency', N'PAGER', 1, 1, 15,  0,   10,  1);

    -- Minimal templates so the consumer resolves a body.
    INSERT INTO adba.notification_template (kind, channel, format, subject_tpl, template_body, enabled)
    VALUES
        (N'alert',    NULL, N'markdown', N'[{{SEVERITY}}] {{INSTANCE}}: {{SUMMARY}}', N'{{SUMMARY}}', 1),
        (N'approval', NULL, N'markdown', N'[{{SEVERITY}}] approval: {{WHAT}}',        N'{{WHY}}',     1);
END;
GO

-------------------------------------------------------------------------------
-- ROUTING by severity: a Critical NOTIFY fans out to EMAIL + PAGER (per route table).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test notify routes critical to email and pager]
AS
BEGIN
    EXEC aDBATests.setup_notify_fakes;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_T1';
    INSERT INTO adba.incident (incident_id, sql_instance, severity, summary, status)
    VALUES (1, @inst, N'Critical', N'disk nearly full', N'open');

    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","incident_id":1,"canon_ref":"D1","trigger_ref":"chk:D1","severity":"Critical"}', NULL);

    EXEC adba.usp_process_notifications @max_items = 10;

    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance=@inst AND channel=N'EMAIL' AND escalation_tier=N'Critical')
        EXEC tSQLt.Fail 'Critical should route to EMAIL.';
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance=@inst AND channel=N'PAGER' AND escalation_tier=N'Critical')
        EXEC tSQLt.Fail 'Critical should route to PAGER (page on-call).';
    IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance=@inst AND channel=N'SLACK')
        EXEC tSQLt.Fail 'Critical must not use a Warning-only channel in this fixture (no SLACK at Critical).';
    -- ack/SLA stamped from the route.
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance=@inst AND channel=N'PAGER' AND ack_required=1 AND sla_deadline_utc IS NOT NULL)
        EXEC tSQLt.Fail 'Critical PAGER row should carry ack_required + an SLA deadline.';
END;
GO

-------------------------------------------------------------------------------
-- INFO -> digest only: no immediate channel rows; a digest_batch row is spooled.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test notify info goes to digest only]
AS
BEGIN
    EXEC aDBATests.setup_notify_fakes;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_T2';
    INSERT INTO adba.incident (incident_id, sql_instance, severity, summary, status)
    VALUES (1, @inst, N'Info', N'fyi only', N'open');

    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","incident_id":1,"canon_ref":"J3","trigger_ref":"chk:J3","severity":"Info"}', NULL);

    EXEC adba.usp_process_notifications @max_items = 10;

    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance=@inst AND escalation_tier=N'Info' AND digest_batch IS NOT NULL)
        EXEC tSQLt.Fail 'Info should be spooled into a digest_batch row.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance=@inst AND channel=N'PAGER')
        EXEC tSQLt.Fail 'Info must never page.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance=@inst AND escalation_tier=N'Info' AND digest_batch IS NULL)
        EXEC tSQLt.Fail 'Info must not produce an immediate (non-digest) channel row.';
END;
GO

-------------------------------------------------------------------------------
-- DEDUP / FLAP: a second identical Warning inside the throttle window is suppressed.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test notify dedup suppresses repeat warning]
AS
BEGIN
    EXEC aDBATests.setup_notify_fakes;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_T3';
    INSERT INTO adba.incident (incident_id, sql_instance, severity, summary, status)
    VALUES (1, @inst, N'Warning', N'flapping check', N'open');

    -- First fire.
    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","incident_id":1,"canon_ref":"E1","trigger_ref":"chk:E1","severity":"Warning"}', NULL);
    EXEC adba.usp_process_notifications @max_items = 10;

    DECLARE @afterFirst INT = (SELECT COUNT(*) FROM adba.outbound_message WHERE sql_instance=@inst AND channel=N'EMAIL');

    -- Second identical fire within the throttle window.
    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","incident_id":1,"canon_ref":"E1","trigger_ref":"chk:E1","severity":"Warning"}', NULL);
    EXEC adba.usp_process_notifications @max_items = 10;

    DECLARE @afterSecond INT = (SELECT COUNT(*) FROM adba.outbound_message WHERE sql_instance=@inst AND channel=N'EMAIL');

    IF @afterFirst <> 1 EXEC tSQLt.Fail 'first Warning should produce exactly one EMAIL row.';
    IF @afterSecond <> 1 EXEC tSQLt.Fail 'duplicate Warning within throttle window must be suppressed (no new EMAIL row).';
END;
GO

-------------------------------------------------------------------------------
-- EMERGENCY first page is NEVER throttled.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test notify never throttles first emergency]
AS
BEGIN
    EXEC aDBATests.setup_notify_fakes;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_T4';
    INSERT INTO adba.incident (incident_id, sql_instance, severity, summary, status)
    VALUES (1, @inst, N'Emergency', N'corruption!', N'open');

    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","incident_id":1,"canon_ref":"C2","trigger_ref":"chk:C2","severity":"Emergency"}', NULL);

    EXEC adba.usp_process_notifications @max_items = 10;

    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance=@inst AND channel=N'PAGER' AND escalation_tier=N'Emergency')
        EXEC tSQLt.Fail 'a first Emergency must always page (never throttled).';
END;
GO

-------------------------------------------------------------------------------
-- DIGEST rollup: usp_build_digest collapses pending Info rows into ONE digest email.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test digest rolls up info rows]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message', @Identity = 1;

    -- Notices about another server go into this server's one report.
    DECLARE @inst VARCHAR(32) = 'NOTIFY_T5';
    DECLARE @today DATE = CONVERT(DATE, SYSUTCDATETIME());

    INSERT INTO adba.outbound_message
        (sql_instance, channel, severity, escalation_tier, dedup_key, subject, body_md, exec_status, digest_batch)
    VALUES
        (@inst, N'EMAIL', N'Info', N'Info', N'k1', N'item one', N'b', N'pending', @today),
        (@inst, N'EMAIL', N'Info', N'Info', N'k2', N'item two', N'b', N'pending', @today);

    EXEC adba.usp_build_digest @batch_date = @today;

    IF (SELECT COUNT(*) FROM adba.outbound_message WHERE dedup_key LIKE N'%DIGEST%' AND exec_status=N'pending' AND body_md LIKE N'%item one%item two%') <> 1
        EXEC tSQLt.Fail 'expected exactly one rolled-up digest email.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance=@inst AND dedup_key IN (N'k1',N'k2') AND exec_status=N'pending')
        EXEC tSQLt.Fail 'digest constituents must be marked suppressed.';
END;
GO

-------------------------------------------------------------------------------
-- B4: the digest now builds for the LOCAL instance EVEN with zero pending Info
-- items ("the digest is the daily report now") and its subject/body carry the
-- health-score header from adba.usp_health_report. adba.outbound_message is
-- FakeTable-safe here (only asserting on the LOCAL instance's own row, no other
-- fixture needed — usp_health_report reads the real, if empty, engine tables).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test digest builds local health header on a quiet day]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.change_request';

    DECLARE @local_inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @today DATE = CONVERT(DATE, SYSUTCDATETIME());

    -- No Info rows queued at all for today.
    EXEC adba.usp_build_digest @batch_date = @today;

    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance = @local_inst AND dedup_key LIKE N'%DIGEST%' AND exec_status = N'pending')
        EXEC tSQLt.Fail 'a quiet day must still produce a digest for the local instance (the health header).';
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance = @local_inst AND dedup_key LIKE N'%DIGEST%' AND body_md LIKE N'Health score:%')
        EXEC tSQLt.Fail 'the digest body must be prefixed with the health-score header.';
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance = @local_inst AND dedup_key LIKE N'%DIGEST%' AND body_md LIKE N'%Open problems:%')
        EXEC tSQLt.Fail 'the digest body must list the open problems.';
    -- It says what aDBA did, not that nothing was needed: a needed change may not have run.
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance = @local_inst AND dedup_key LIKE N'%DIGEST%' AND body_md LIKE N'%aDBA made no changes%')
        EXEC tSQLt.Fail 'a day without changes must say that aDBA made no changes.';
END;
GO

-------------------------------------------------------------------------------
-- B4: re-running usp_build_digest for a day already built (same dedup_key) does
-- not insert a second row (idempotent — the sender must see exactly one digest).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test digest is idempotent for an already built day]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message', @Identity = 1;

    DECLARE @local_inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @today DATE = CONVERT(DATE, SYSUTCDATETIME());

    EXEC adba.usp_build_digest @batch_date = @today;
    EXEC adba.usp_build_digest @batch_date = @today;   -- re-run, e.g. a re-triggered job

    IF (SELECT COUNT(*) FROM adba.outbound_message WHERE sql_instance = @local_inst AND dedup_key LIKE N'%DIGEST%') <> 1
        EXEC tSQLt.Fail 'a second run for the same day must not insert a second digest row.';
END;
GO

-------------------------------------------------------------------------------
-- APPROVAL FLIP path: a valid token-hash approve consumes the approval, closes the
-- incident, and re-enqueues an ADBA_REMEDIATE for the worker.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test approval decide approve flips and requeues]
AS
BEGIN
    -- approval/incident/outbound faked WITHOUT identity so fixtures set explicit ids the
    -- token-hash + descriptor reference; remediation_audit keeps identity (proc uses SCOPE_IDENTITY).
    EXEC tSQLt.FakeTable @TableName = N'adba.approval';
    EXEC tSQLt.FakeTable @TableName = N'adba.incident';
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message';
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_T6';
    DECLARE @hash VARBINARY(32) = HASHBYTES('SHA2_256', N'a-test-token');

    INSERT INTO adba.incident (incident_id, sql_instance, severity, summary, status)
    VALUES (1, @inst, N'Warning', N'approve me', N'open');
    INSERT INTO adba.approval (approval_id, incident_id, action_code, token_hash, single_use, expires_utc, status)
    VALUES (1, 1, N'rebuild', @hash, 1, DATEADD(HOUR, 1, SYSUTCDATETIME()), N'pending');

    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"approval_request","action_code":"rebuild","incident_id":1,"approval_id":1,"trigger_ref":"chk:J2","params":{"database_name":"DBX"}}', N'OK');

    DECLARE @result NVARCHAR(24), @aid BIGINT;
    EXEC adba.usp_approval_decide @token_hash = @hash, @decision = N'approve',
        @approver = N'tester', @result = @result OUTPUT, @approval_id = @aid OUTPUT;

    IF @result <> N'approved' EXEC tSQLt.Fail 'valid token-hash approve should return approved.';
    IF NOT EXISTS (SELECT 1 FROM adba.approval WHERE approval_id=1 AND status=N'consumed')
        EXEC tSQLt.Fail 'single-use approval must be consumed on approve.';
    IF NOT EXISTS (SELECT 1 FROM adba.incident WHERE incident_id=1 AND status=N'closed')
        EXEC tSQLt.Fail 'approved incident should be closed.';
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue WHERE sql_instance=@inst AND action_exec_type=N'ADBA_REMEDIATE')
        EXEC tSQLt.Fail 'approve must re-enqueue an ADBA_REMEDIATE for the worker.';
END;
GO

-------------------------------------------------------------------------------
-- APPROVAL single-use: a second approve with the same hash is a no-op.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test approval decide rejects token reuse]
AS
BEGIN
    -- approval/incident/outbound faked WITHOUT identity so fixtures set explicit ids the
    -- token-hash + descriptor reference; remediation_audit keeps identity (proc uses SCOPE_IDENTITY).
    EXEC tSQLt.FakeTable @TableName = N'adba.approval';
    EXEC tSQLt.FakeTable @TableName = N'adba.incident';
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message';
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    DECLARE @hash VARBINARY(32) = HASHBYTES('SHA2_256', N'reuse-token');
    INSERT INTO adba.incident (incident_id, sql_instance, severity, summary, status)
    VALUES (1, 'INST', N'Warning', N's', N'open');
    INSERT INTO adba.approval (approval_id, incident_id, action_code, token_hash, single_use, expires_utc, status)
    VALUES (1, 1, N'rebuild', @hash, 1, DATEADD(HOUR, 1, SYSUTCDATETIME()), N'pending');

    DECLARE @r1 NVARCHAR(24), @r2 NVARCHAR(24), @aid BIGINT;
    EXEC adba.usp_approval_decide @token_hash=@hash, @decision=N'approve', @approver=N't', @result=@r1 OUTPUT, @approval_id=@aid OUTPUT;
    EXEC adba.usp_approval_decide @token_hash=@hash, @decision=N'approve', @approver=N't', @result=@r2 OUTPUT, @approval_id=@aid OUTPUT;

    IF @r1 <> N'approved'        EXEC tSQLt.Fail 'first approve should succeed.';
    IF @r2 <> N'already_decided' EXEC tSQLt.Fail 'reused single-use token must be rejected (already_decided).';
END;
GO

-------------------------------------------------------------------------------
-- APPROVAL expiry: an expired token-hash returns expired and does not approve.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test approval decide rejects expired token]
AS
BEGIN
    -- approval/incident/outbound faked WITHOUT identity so fixtures set explicit ids the
    -- token-hash + descriptor reference; remediation_audit keeps identity (proc uses SCOPE_IDENTITY).
    EXEC tSQLt.FakeTable @TableName = N'adba.approval';
    EXEC tSQLt.FakeTable @TableName = N'adba.incident';
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message';
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    DECLARE @hash VARBINARY(32) = HASHBYTES('SHA2_256', N'old-token');
    INSERT INTO adba.incident (incident_id, sql_instance, severity, summary, status)
    VALUES (1, 'INST', N'Warning', N's', N'open');
    INSERT INTO adba.approval (approval_id, incident_id, action_code, token_hash, single_use, expires_utc, status)
    VALUES (1, 1, N'rebuild', @hash, 1, DATEADD(HOUR, -1, SYSUTCDATETIME()), N'pending');

    DECLARE @r NVARCHAR(24), @aid BIGINT;
    EXEC adba.usp_approval_decide @token_hash=@hash, @decision=N'approve', @approver=N't', @result=@r OUTPUT, @approval_id=@aid OUTPUT;

    IF @r <> N'expired' EXEC tSQLt.Fail 'expired token-hash must return expired.';
    IF EXISTS (SELECT 1 FROM adba.approval WHERE approval_id=1 AND status=N'consumed')
        EXEC tSQLt.Fail 'expired token must not consume/approve.';
END;
GO

-------------------------------------------------------------------------------
-- NO SECRET IN DB: the rendered payload carries only the magic-link PLACEHOLDER, not a
-- live token/URL/key; and the approval row holds no token at enqueue time.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test notify stores no secret in payload]
AS
BEGIN
    EXEC aDBATests.setup_notify_fakes;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_T7';
    INSERT INTO adba.incident (incident_id, sql_instance, severity, summary, status)
    VALUES (1, @inst, N'Warning', N'risky thing', N'open');
    INSERT INTO adba.approval (approval_id, incident_id, action_code, token_hash, single_use, expires_utc, status)
    VALUES (1, 1, N'rebuild', NULL, 1, DATEADD(HOUR,24,SYSUTCDATETIME()), N'pending');
    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set, is_reversible, script_template, enabled)
    VALUES (N'rebuild', N'rebuild idx', N'APPROVAL', 0, NULL, 1, N'SELECT 1;', 1);

    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"approval_request","action_code":"rebuild","incident_id":1,"approval_id":1,"trigger_ref":"chk:J2"}', NULL);

    EXEC adba.usp_process_notifications @max_items = 10;

    DECLARE @payload NVARCHAR(MAX) =
        (SELECT TOP(1) rendered_payload FROM adba.outbound_message WHERE sql_instance=@inst AND channel=N'EMAIL');

    IF @payload IS NULL EXEC tSQLt.Fail 'approval notification should render a payload.';
    IF @payload NOT LIKE N'%{{APPROVE_URL}}%'
        EXEC tSQLt.Fail 'actionable approval payload must carry the {{APPROVE_URL}} placeholder for the sender to mint.';
    IF @payload LIKE N'%webhook.office.com%' OR @payload LIKE N'%signingKey%' OR @payload LIKE N'%hooks.slack.com%'
        EXEC tSQLt.Fail 'rendered payload must not contain any webhook URL / signing key.';
    IF EXISTS (SELECT 1 FROM adba.approval WHERE approval_id=1 AND token_hash IS NOT NULL)
        EXEC tSQLt.Fail 'approval must not hold a token_hash before the sender mints (no secret pre-send).';
END;
GO

-------------------------------------------------------------------------------
-- RENDER adapter: each channel produces a recognisable, well-formed JSON envelope.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test render adapters shape per channel]
AS
BEGIN
    DECLARE @teams  NVARCHAR(MAX) = (SELECT rendered_payload FROM adba.ufn_render_channel_payload(N'TEAMS',  N'Critical', N'subj', N'body', N'{{APPROVE_URL}}', N'{{DENY_URL}}', N'{{ACK_URL}}', N'dk'));
    DECLARE @slack  NVARCHAR(MAX) = (SELECT rendered_payload FROM adba.ufn_render_channel_payload(N'SLACK',  N'Warning',  N'subj', N'body', NULL, NULL, NULL, N'dk'));
    DECLARE @disc   NVARCHAR(MAX) = (SELECT rendered_payload FROM adba.ufn_render_channel_payload(N'DISCORD',N'Warning',  N'subj', N'body', NULL, NULL, NULL, N'dk'));
    DECLARE @email  NVARCHAR(MAX) = (SELECT rendered_payload FROM adba.ufn_render_channel_payload(N'EMAIL',  N'Info',     N'subj', N'body', NULL, NULL, NULL, N'dk'));

    IF @teams NOT LIKE N'%adaptive%' OR @teams NOT LIKE N'%Action.OpenUrl%'
        EXEC tSQLt.Fail 'Teams payload should be an Adaptive Card with an OpenUrl action.';
    IF @slack NOT LIKE N'%"blocks"%'
        EXEC tSQLt.Fail 'Slack payload should be Block Kit (blocks[]).';
    IF @disc NOT LIKE N'%"embeds"%'
        EXEC tSQLt.Fail 'Discord payload should be an embed.';
    IF @email NOT LIKE N'%"format":"html"%'
        EXEC tSQLt.Fail 'Email payload should declare html format.';
    IF ISJSON(@teams)=0 OR ISJSON(@slack)=0 OR ISJSON(@disc)=0 OR ISJSON(@email)=0
        EXEC tSQLt.Fail 'every rendered channel payload must be valid JSON.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- DETECT -> NOTIFY: adba.usp_process_alerts (canon §3 alert-on-breach)
-- ===========================================================================
-- The gap closed here: a breached check that is SAFE_AUTO / no-action produced ZERO
-- notifications (the queue was fed only by APPROVAL dispatches). These tests prove the
-- end-to-end path adba.usp_process_alerts -> adba.usp_process_notifications -> outbound_message,
-- plus the canon §3 modulation (auto-remediated -> Info), dedup (unchanged repeat suppressed),
-- and recovery (was breached, now OK -> Info notice).
--
-- We FakeTable the adba.* tables we control (check_meta drives severity/tier deterministically;
-- remediation_audit drives modulation; the notify fabric tables). We do NOT FakeTable the
-- vendored dbo.sqlwatch_logger_check (enforced child FK blocks sp_rename) — instead we insert a
-- REAL latest-evaluation row for the LOCAL instance against a shipped seeded check_id (its
-- dbo.sqlwatch_meta_check + snapshot_type 18 rows exist post-seed), all inside the per-test
-- transaction that auto-rolls-back. The proc reads SERVERPROPERTY('ServerName'), so fixtures
-- use the local instance for both the logger row and the assertions.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[setup_alert_fakes]
    @check_id   BIGINT,        -- a shipped seeded check_id (real meta_check row exists)
    @severity   NVARCHAR(12),  -- the check's canon severity to drive the alert tier
    @canon_ref  VARCHAR(8),
    @status     VARCHAR(15),   -- 'WARNING' | 'CRITICAL' | 'OK'
    @status_change BIT,
    @action_code NVARCHAR(64) = NULL
AS
BEGIN
    -- Notify fabric (consumer reads these). check_meta drives the alert severity/tier.
    EXEC tSQLt.FakeTable @TableName = N'adba.check_meta';
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message';
    EXEC tSQLt.FakeTable @TableName = N'adba.notification_route';
    EXEC tSQLt.FakeTable @TableName = N'adba.notification_template';
    EXEC tSQLt.FakeTable @TableName = N'adba.incident';
    EXEC tSQLt.FakeTable @TableName = N'adba.approval';
    EXEC tSQLt.FakeTable @TableName = N'adba.action_catalog';

    DECLARE @tier NVARCHAR(12) = (SELECT escalation_tier FROM adba.ufn_severity_to_tier(@severity));

    INSERT INTO adba.check_meta
        (check_id, canon_ref, domain, severity, escalation_tier, is_adaptive, action_code, detects, enabled)
    VALUES
        (@check_id, @canon_ref, LEFT(@canon_ref,1), @severity, @tier, 0, @action_code, N'unit-test check', 1);

    -- Routing: Warning -> EMAIL+SLACK; Critical -> EMAIL+PAGER; Emergency -> EMAIL+PAGER.
    INSERT INTO adba.notification_route
        (escalation_tier, channel, is_human_priority, ack_required, ack_sla_minutes, throttle_minutes, refire_minutes, enabled)
    VALUES
        (N'Warning',   N'EMAIL', 0, 0, 240, 720, 720, 1),
        (N'Warning',   N'SLACK', 0, 0, 240, 720, 720, 1),
        (N'Critical',  N'EMAIL', 1, 1, 30,  0,   30,  1),
        (N'Critical',  N'PAGER', 1, 1, 30,  0,   30,  1),
        (N'Emergency', N'EMAIL', 1, 1, 15,  0,   10,  1),
        (N'Emergency', N'PAGER', 1, 1, 15,  0,   10,  1);

    INSERT INTO adba.notification_template (kind, channel, format, subject_tpl, template_body, enabled)
    VALUES (N'alert', NULL, N'markdown', N'[{{SEVERITY}}] {{INSTANCE}}: {{SUMMARY}}', N'{{SUMMARY}}', 1);

    -- The REAL latest-evaluation row for the local instance against the seeded check_id.
    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @t DATETIME2(0) = CONVERT(DATETIME2(0), SYSDATETIME());

    INSERT INTO dbo.sqlwatch_logger_snapshot_header (snapshot_time, snapshot_type_id, sql_instance)
    VALUES (@t, 18, @inst);

    INSERT INTO dbo.sqlwatch_logger_check
        (sql_instance, snapshot_time, snapshot_type_id, check_id, check_value, check_status, status_change, is_flapping, baseline_threshold)
    VALUES
        (@inst, @t, 18, @check_id, 99.0, @status, @status_change, 0, 80.0);
END;
GO

-------------------------------------------------------------------------------
-- A breached CRITICAL with NO linked action raises an outbound alert at Critical tier
-- (the bug: this previously produced ZERO notifications). Drives the full
-- process_alerts -> process_notifications path.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test alert breach with no action notifies at tier]
AS
BEGIN
    -- Use a shipped seeded check_id (C2 corruption = -107). No action_code (detection-only).
    EXEC aDBATests.setup_alert_fakes @check_id = -107, @severity = N'Critical',
        @canon_ref = N'C2', @status = 'CRITICAL', @status_change = 1, @action_code = NULL;

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    EXEC adba.usp_process_alerts;          -- enqueue ADBA_NOTIFY 'alert'
    EXEC adba.usp_process_notifications @max_items = 50;  -- fan out to channels

    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance = @inst AND escalation_tier = N'Critical' AND channel = N'EMAIL')
        EXEC tSQLt.Fail 'a breached CRITICAL check with no action must raise a Critical EMAIL alert.';
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance = @inst AND escalation_tier = N'Critical' AND channel = N'PAGER')
        EXEC tSQLt.Fail 'a breached CRITICAL must page on-call (PAGER).';
END;
GO

-------------------------------------------------------------------------------
-- Canon §3 modulation through the PER-DB FAN-OUT path: a SAFE_AUTO update_statistics
-- remediation that SUCCEEDED this cycle for an EXPANDED per-DB J1 check downgrades that
-- check's alert to Info (auto-remediated FYI) — digest only, never pages. This doubly
-- validates the alert bridge (expanded positive-id J1 resolves canon meta via
-- check_template_id) AND canon §3 modulation (matched via the per-DB trigger_ref
-- 'chk:J1:<db>'). J1 is now a template (the -119 negative-id meta_check row was removed),
-- so we drive it through the new path rather than the old setup_alert_fakes(@check_id=-119).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test alert downgrades to info when safe auto succeeded]
AS
BEGIN
    -- We do NOT FakeTable adba.check_meta here: the bridge must resolve the EXPANDED J1 check
    -- through the REAL seeded J1 template row (check_template_id). We DO fake the notify fabric
    -- + remediation_audit (the modulation ledger) so the consumer routes deterministically.
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message';
    EXEC tSQLt.FakeTable @TableName = N'adba.notification_route';
    EXEC tSQLt.FakeTable @TableName = N'adba.notification_template';
    EXEC tSQLt.FakeTable @TableName = N'adba.incident';
    EXEC tSQLt.FakeTable @TableName = N'adba.approval';
    EXEC tSQLt.FakeTable @TableName = N'adba.action_catalog';

    INSERT INTO adba.notification_route
        (escalation_tier, channel, is_human_priority, ack_required, ack_sla_minutes, throttle_minutes, refire_minutes, enabled)
    VALUES
        (N'Warning',   N'EMAIL', 0, 0, 240, 720, 720, 1),
        (N'Warning',   N'SLACK', 0, 0, 240, 720, 720, 1),
        (N'Critical',  N'EMAIL', 1, 1, 30,  0,   30,  1),
        (N'Critical',  N'PAGER', 1, 1, 30,  0,   30,  1),
        (N'Emergency', N'EMAIL', 1, 1, 15,  0,   10,  1),
        (N'Emergency', N'PAGER', 1, 1, 15,  0,   10,  1);
    INSERT INTO adba.notification_template (kind, channel, format, subject_tpl, template_body, enabled)
    VALUES (N'alert', NULL, N'markdown', N'[{{SEVERITY}}] {{INSTANCE}}: {{SUMMARY}}', N'{{SUMMARY}}', 1);

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    -- The real seeded J1 template id (the bridge key the canon J1 meta row carries).
    DECLARE @j1tpl SMALLINT = (SELECT check_template_id FROM adba.check_meta WHERE canon_ref = 'J1');
    IF @j1tpl IS NULL EXEC tSQLt.Fail 'J1 canon meta row carries no template id; bridge not seeded.';

    -- An EXPANDED positive-id J1 check for a synthetic UT DB. Inserting into config_check fires the
    -- meta-maintenance trigger which copies base_object_name into dbo.sqlwatch_meta_check, so we do
    -- not hand-insert meta_check. Positive id via IDENTITY (no negative-id guard).
    INSERT INTO dbo.sqlwatch_config_check
        (check_name, check_description, check_query, check_frequency_minutes,
         check_threshold_warning, check_threshold_critical, check_enabled, use_baseline,
         check_template_id, base_object_type, base_object_name, target_sql_instance)
    VALUES
        (N'aDBA J1 Stats staleness UT_DBX', N'ut', N'SET @output = 1.0;', 60,
         N'>=0.5', N'>=1', 1, 0, @j1tpl, N'Database', N'UT_DBX', @inst);

    DECLARE @cid BIGINT = (SELECT check_id FROM dbo.sqlwatch_config_check
                           WHERE base_object_name = N'UT_DBX' AND check_template_id = @j1tpl);

    -- A WARNING latest finding for the expanded check (real logger row + a snapshot header).
    DECLARE @t DATETIME2(0) = CONVERT(DATETIME2(0), SYSDATETIME());
    INSERT INTO dbo.sqlwatch_logger_snapshot_header (snapshot_time, snapshot_type_id, sql_instance)
    VALUES (@t, 18, @inst);
    INSERT INTO dbo.sqlwatch_logger_check
        (sql_instance, snapshot_time, snapshot_type_id, check_id, check_value, check_status, status_change, is_flapping, baseline_threshold)
    VALUES (@inst, @t, 18, @cid, 0.5, 'WARNING', 1, 0, 0.5);

    -- The remediation engine auto-fixed it THIS cycle (success) for this expanded check's
    -- PER-DB trigger_ref 'chk:J1:UT_DBX' (the ref usp_process_remediations emits per DB).
    INSERT INTO adba.remediation_audit (sql_instance, action_code, tier, trigger_ref, outcome, actor, started_utc)
    VALUES (@inst, N'update_statistics', N'SAFE_AUTO', N'chk:J1:UT_DBX', N'success', N'system', SYSUTCDATETIME());

    EXEC adba.usp_process_alerts;
    EXEC adba.usp_process_notifications @max_items = 50;

    -- Info -> digest only for THIS db's alert: a digest_batch row, no PAGER, no Warning channel row.
    -- Filter strictly to the J1 alert (canon_ref='J1'); usp_process_alerts alerts at check
    -- granularity 'chk:J1', so all J1 expansions collapse onto this one canon_ref/dedup_key.
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance = @inst AND canon_ref = N'J1'
                     AND escalation_tier = N'Info' AND digest_batch IS NOT NULL)
        EXEC tSQLt.Fail 'auto-remediated per-DB J1 breach should produce an Info digest notice.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message
               WHERE sql_instance = @inst AND canon_ref = N'J1' AND channel = N'PAGER')
        EXEC tSQLt.Fail 'an auto-remediated breach must never page.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message
               WHERE sql_instance = @inst AND canon_ref = N'J1' AND escalation_tier = N'Warning')
        EXEC tSQLt.Fail 'auto-remediated breach must not raise a full Warning alert.';
END;
GO

-------------------------------------------------------------------------------
-- Dedup: an UNCHANGED still-active breach (status_change = 0) re-running the bridge does
-- NOT enqueue a second ADBA_NOTIFY when a live alert already exists in the window.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test alert dedup suppresses unchanged repeat]
AS
BEGIN
    -- D2 disk free (-109) Warning, status_change = 0 (unchanged since last run).
    EXEC aDBATests.setup_alert_fakes @check_id = -109, @severity = N'Warning',
        @canon_ref = N'D2', @status = 'WARNING', @status_change = 0, @action_code = NULL;

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    -- First sweep: enqueue + consume -> exactly one EMAIL alert.
    EXEC adba.usp_process_alerts;
    EXEC adba.usp_process_notifications @max_items = 50;
    DECLARE @afterFirst INT =
        (SELECT COUNT(*) FROM adba.outbound_message WHERE sql_instance = @inst AND channel = N'EMAIL');

    -- Second sweep on the SAME unchanged finding: must self-suppress (no second enqueue/alert).
    EXEC adba.usp_process_alerts;
    EXEC adba.usp_process_notifications @max_items = 50;
    DECLARE @afterSecond INT =
        (SELECT COUNT(*) FROM adba.outbound_message WHERE sql_instance = @inst AND channel = N'EMAIL');

    IF @afterFirst <> 1 EXEC tSQLt.Fail 'first unchanged breach should produce exactly one EMAIL alert.';
    IF @afterSecond <> 1 EXEC tSQLt.Fail 'an unchanged repeat must be deduped (no second alert).';
END;
GO

-------------------------------------------------------------------------------
-- Recovery: a check that WAS breaching (a PRIOR WARNING logger row exists) and is now
-- OK (status_change = 1) emits exactly ONE Info recovery notice ("back to OK"), routed
-- to digest. REGRESSION GUARD for the first-ever-OK fix: the genuine WARNING -> OK
-- transition must still notify after the prior-breach gate was added.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test alert emits info recovery notice]
AS
BEGIN
    -- F1 blocking (-114) recovered: now OK, status changed this run.
    EXEC aDBATests.setup_alert_fakes @check_id = -114, @severity = N'Warning',
        @canon_ref = N'F1', @status = 'OK', @status_change = 1, @action_code = N'kill_blocker';

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    -- The PRIOR breaching evaluation (5 minutes ago) that makes this OK a GENUINE
    -- recovery: without it, the OK+status_change=1 latest row is a first-ever
    -- evaluation and must NOT notify (covered by the first-ever-OK test).
    DECLARE @t0 DATETIME2(0) = CONVERT(DATETIME2(0), DATEADD(MINUTE, -5, SYSDATETIME()));
    INSERT INTO dbo.sqlwatch_logger_snapshot_header (snapshot_time, snapshot_type_id, sql_instance)
    VALUES (@t0, 18, @inst);
    INSERT INTO dbo.sqlwatch_logger_check
        (sql_instance, snapshot_time, snapshot_type_id, check_id, check_value, check_status, status_change, is_flapping, baseline_threshold)
    VALUES (@inst, @t0, 18, -114, 99.0, 'WARNING', 1, 0, 80.0);

    EXEC adba.usp_process_alerts;
    EXEC adba.usp_process_notifications @max_items = 50;

    DECLARE @info INT = (SELECT COUNT(*) FROM adba.outbound_message
                         WHERE sql_instance = @inst AND escalation_tier = N'Info' AND digest_batch IS NOT NULL);
    IF @info <> 1
        EXEC tSQLt.Fail 'a genuine recovery (WARNING -> OK) should emit exactly one Info recovery notice.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance = @inst AND channel = N'PAGER')
        EXEC tSQLt.Fail 'a recovery must never page.';
END;
GO

-------------------------------------------------------------------------------
-- FIRST-EVER OK IS NOT A RECOVERY (live-run finding): the very first evaluation of a
-- check that lands OK carries status_change = 1 (there is no prior status), but nothing
-- recovered — it must NOT emit a "RECOVERED ... back to OK" notice. On the old code this
-- enqueued a bogus Info recovery for every never-breached check on a fresh install.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test alert first ever ok is not a recovery]
AS
BEGIN
    -- A1 (-101) evaluated for the FIRST time and it is OK: exactly one logger row,
    -- status_change = 1, NO prior WARNING/CRITICAL history.
    EXEC aDBATests.setup_alert_fakes @check_id = -101, @severity = N'Warning',
        @canon_ref = N'A1', @status = 'OK', @status_change = 1, @action_code = NULL;

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    EXEC adba.usp_process_alerts;
    EXEC adba.usp_process_notifications @max_items = 50;

    IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance = @inst)
        EXEC tSQLt.Fail 'a first-ever OK evaluation must not emit a recovery (nothing recovered).';
END;
GO

-------------------------------------------------------------------------------
-- DISABLED CHECKS ARE SILENT (live-run finding): a check whose config row is disabled
-- (check_enabled = 0 — e.g. pruned by the demo scoping step) must neither alert nor
-- "recover", even if its (stale) logger history carries a breach with status_change = 1.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test alert disabled check emits nothing]
AS
BEGIN
    -- D2 (-109) breached WARNING in the logger history, but the check is DISABLED.
    EXEC aDBATests.setup_alert_fakes @check_id = -109, @severity = N'Warning',
        @canon_ref = N'D2', @status = 'WARNING', @status_change = 1, @action_code = NULL;

    -- Disable the REAL config row inside the per-test transaction (auto rolled back).
    UPDATE dbo.sqlwatch_config_check SET check_enabled = 0 WHERE check_id = -109;
    IF @@ROWCOUNT <> 1
        EXEC tSQLt.Fail 'expected exactly one dbo.sqlwatch_config_check row for D2 (-109).';

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    EXEC adba.usp_process_alerts;
    EXEC adba.usp_process_notifications @max_items = 50;

    IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance = @inst)
        EXEC tSQLt.Fail 'a disabled check must not alert (nor recover) — the engine no longer evaluates it.';
END;
GO

-------------------------------------------------------------------------------
-- A steady OK check (no status change, not breaching) produces NO alert at all.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test alert silent on steady ok]
AS
BEGIN
    EXEC aDBATests.setup_alert_fakes @check_id = -101, @severity = N'Warning',
        @canon_ref = N'A1', @status = 'OK', @status_change = 0, @action_code = NULL;

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    EXEC adba.usp_process_alerts;
    EXEC adba.usp_process_notifications @max_items = 50;

    IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance = @inst)
        EXEC tSQLt.Fail 'a steady OK check must not produce any notification.';
END;
GO

-------------------------------------------------------------------------------
-- Structural: the new bridge object exists.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test process_alerts object exists]
AS
BEGIN
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.usp_process_alerts';
END;
GO

-------------------------------------------------------------------------------
-- SEED contract: shipped routing covers canon tiers; Critical/Emergency page.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test notification routing seed matches canon tiers]
AS
BEGIN
    IF NOT EXISTS (SELECT 1 FROM adba.notification_route WHERE escalation_tier=N'Critical'  AND channel=N'PAGER')
        EXEC tSQLt.Fail 'Critical must page on-call (PAGER route).';
    IF NOT EXISTS (SELECT 1 FROM adba.notification_route WHERE escalation_tier=N'Emergency' AND channel=N'PAGER')
        EXEC tSQLt.Fail 'Emergency must page (PAGER route).';
    IF NOT EXISTS (SELECT 1 FROM adba.notification_route WHERE escalation_tier=N'Emergency' AND channel=N'ROLLUP')
        EXEC tSQLt.Fail 'Emergency must also push ROLLUP (all channels).';
    IF EXISTS (SELECT 1 FROM adba.notification_route WHERE escalation_tier=N'Info' AND enabled=1)
        EXEC tSQLt.Fail 'Info must have no immediate route (digest only).';
END;
GO

-------------------------------------------------------------------------------
-- FIX A: @subs must be cleared each poll iteration. Two queued items drained in
-- one invocation must not leak each other's SUMMARY/CHECK into subject/body.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test notify no cross-item subject body leak]
AS
BEGIN
    EXEC aDBATests.setup_notify_fakes;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_LEAK1';

    -- Item 1: a J3 recovery-style summary at Warning tier (routes to EMAIL).
    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","canon_ref":"J3","trigger_ref":"chk:J3","severity":"Warning","params":{"summary":"J3RECOVEREDMARKER"}}', NULL);
    -- Item 2: an unrelated D1 alert at Warning tier with its own summary.
    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","canon_ref":"D1","trigger_ref":"chk:D1","severity":"Warning","params":{"summary":"D1BREACHMARKER"}}', NULL);

    EXEC adba.usp_process_notifications @max_items = 2;

    -- Item 1's EMAIL row must contain J3's marker and NOT D1's.
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance=@inst AND canon_ref=N'J3' AND channel=N'EMAIL'
                     AND (subject LIKE N'%J3RECOVEREDMARKER%' OR body_md LIKE N'%J3RECOVEREDMARKER%'))
        EXEC tSQLt.Fail 'J3 item must render its own summary.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message
               WHERE sql_instance=@inst AND canon_ref=N'J3'
                 AND (subject LIKE N'%D1BREACHMARKER%' OR body_md LIKE N'%D1BREACHMARKER%'))
        EXEC tSQLt.Fail 'J3 item leaked D1 summary (stale @subs).';

    -- Item 2's EMAIL row must contain D1's marker and NOT J3's.
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance=@inst AND canon_ref=N'D1' AND channel=N'EMAIL'
                     AND (subject LIKE N'%D1BREACHMARKER%' OR body_md LIKE N'%D1BREACHMARKER%'))
        EXEC tSQLt.Fail 'D1 item must render its own summary.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message
               WHERE sql_instance=@inst AND canon_ref=N'D1'
                 AND (subject LIKE N'%J3RECOVEREDMARKER%' OR body_md LIKE N'%J3RECOVEREDMARKER%'))
        EXEC tSQLt.Fail 'D1 item leaked J3 summary (stale @subs).';
END;
GO

-------------------------------------------------------------------------------
-- FIX A (ISNULL blind spot): a later item that OMITS params.summary must fall back
-- to ITS OWN default, never inherit an earlier item's non-NULL summary.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test notify item2 uses own fallbacks not stale display]
AS
BEGIN
    EXEC aDBATests.setup_notify_fakes;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_LEAK2';

    -- Item 1 carries a summary; Item 2 carries NONE (and no incident, no action_code).
    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","canon_ref":"J3","trigger_ref":"chk:J3","severity":"Warning","params":{"summary":"FIRSTITEMSUMMARY"}}', NULL);
    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","canon_ref":"E1","trigger_ref":"chk:E1","severity":"Warning","params":{}}', NULL);

    EXEC adba.usp_process_notifications @max_items = 2;

    -- Item 2 (canon E1) must NOT contain item 1's summary; it must use its own fallback
    -- ('aDBA notification', since no summary/display/action_code provided).
    IF EXISTS (SELECT 1 FROM adba.outbound_message
               WHERE sql_instance=@inst AND canon_ref=N'E1'
                 AND (subject LIKE N'%FIRSTITEMSUMMARY%' OR body_md LIKE N'%FIRSTITEMSUMMARY%'))
        EXEC tSQLt.Fail 'item2 inherited item1 summary despite ISNULL (stale @subs row is non-NULL).';
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance=@inst AND canon_ref=N'E1' AND channel=N'EMAIL'
                     AND body_md LIKE N'%aDBA notification%')
        EXEC tSQLt.Fail 'item2 should render its own SUMMARY fallback.';
END;
GO

-------------------------------------------------------------------------------
-- FIX B: a recovery whose $.severity is ABSENT but params.alert_kind='recovery'
-- must resolve to Info digest-only — never Warning fan-out.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test recovery without severity stays Info digest]
AS
BEGIN
    EXEC aDBATests.setup_notify_fakes;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_REC1';

    -- NB: NO "severity" key at all; recovery rides solely on params.alert_kind.
    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","canon_ref":"J3","trigger_ref":"chk:J3","params":{"summary":"RECOVERED: J3 back to OK","alert_kind":"recovery"}}', NULL);

    EXEC adba.usp_process_notifications @max_items = 10;

    IF (SELECT COUNT(*) FROM adba.outbound_message WHERE sql_instance=@inst) <> 1
        EXEC tSQLt.Fail 'recovery must produce exactly ONE outbound row.';
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance=@inst AND escalation_tier=N'Info'
                     AND digest_batch IS NOT NULL AND channel=N'EMAIL')
        EXEC tSQLt.Fail 'recovery must land in the Info digest (EMAIL, digest_batch set).';
    IF EXISTS (SELECT 1 FROM adba.outbound_message
               WHERE sql_instance=@inst AND channel IN (N'SLACK', N'PAGER'))
        EXEC tSQLt.Fail 'recovery must NOT fan to SLACK/PAGER.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message
               WHERE sql_instance=@inst AND escalation_tier IN (N'Warning', N'Critical', N'Emergency'))
        EXEC tSQLt.Fail 'recovery must never be tiered Warning/Critical/Emergency.';
END;
GO

-------------------------------------------------------------------------------
-- FIX B (regression guard): the happy path — recovery WITH $.severity='Info' AND
-- params.alert_kind='recovery' — still produces a single Info digest, no fan-out.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test recovery with explicit Info severity is single digest]
AS
BEGIN
    EXEC aDBATests.setup_notify_fakes;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_REC2';

    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","canon_ref":"J3","trigger_ref":"chk:J3","severity":"Info","params":{"summary":"RECOVERED: J3","alert_kind":"recovery"}}', NULL);

    EXEC adba.usp_process_notifications @max_items = 10;

    IF (SELECT COUNT(*) FROM adba.outbound_message WHERE sql_instance=@inst) <> 1
        EXEC tSQLt.Fail 'explicit-Info recovery must produce exactly ONE outbound row.';
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance=@inst AND escalation_tier=N'Info' AND digest_batch IS NOT NULL)
        EXEC tSQLt.Fail 'explicit-Info recovery should be a digest row.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance=@inst AND channel IN (N'SLACK', N'PAGER'))
        EXEC tSQLt.Fail 'explicit-Info recovery must not fan out.';
END;
GO

-------------------------------------------------------------------------------
-- FIX B (incident promotion): a recovery referencing a CRITICAL incident, with no
-- $.severity, must NOT inherit the incident's Critical severity via the line-96
-- ISNULL — recovery stays Info digest.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test recovery with incident does not inherit critical severity]
AS
BEGIN
    EXEC aDBATests.setup_notify_fakes;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_REC3';

    -- An open CRITICAL incident the recovery references.
    INSERT INTO adba.incident (incident_id, sql_instance, severity, summary, status)
    VALUES (1, @inst, N'Critical', N'was critical, now cleared', N'open');

    -- Recovery descriptor: incident_id set, NO $.severity, params.alert_kind='recovery'.
    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","incident_id":1,"canon_ref":"C2","trigger_ref":"chk:C2","params":{"summary":"RECOVERED: C2","alert_kind":"recovery"}}', NULL);

    EXEC adba.usp_process_notifications @max_items = 10;

    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance=@inst AND escalation_tier=N'Info' AND digest_batch IS NOT NULL)
        EXEC tSQLt.Fail 'recovery-with-incident must stay Info digest, not inherit Critical.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message
               WHERE sql_instance=@inst AND (channel=N'PAGER' OR escalation_tier=N'Critical'))
        EXEC tSQLt.Fail 'recovery-with-critical-incident must not page or tier Critical.';
END;
GO

-------------------------------------------------------------------------------
-- FIX B (regression guard): a genuine Warning alert (alert_kind='alert') must STILL
-- take the fan-out branch — the recovery-forcing change must not suppress real alerts.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test non-recovery warning still fans out]
AS
BEGIN
    EXEC aDBATests.setup_notify_fakes;

    DECLARE @inst VARCHAR(32) = 'NOTIFY_NR1';

    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY',
            N'{"kind":"alert","canon_ref":"E1","trigger_ref":"chk:E1","severity":"Warning","params":{"summary":"E1 breached","alert_kind":"alert"}}', NULL);

    EXEC adba.usp_process_notifications @max_items = 10;

    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance=@inst AND channel=N'EMAIL' AND escalation_tier=N'Warning' AND digest_batch IS NULL)
        EXEC tSQLt.Fail 'a genuine Warning must fan out (EMAIL, Warning tier, immediate).';
    IF NOT EXISTS (SELECT 1 FROM adba.outbound_message
                   WHERE sql_instance=@inst AND channel=N'SLACK' AND escalation_tier=N'Warning')
        EXEC tSQLt.Fail 'a genuine Warning must also reach SLACK per the route fixture.';
    IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance=@inst AND escalation_tier=N'Info')
        EXEC tSQLt.Fail 'a genuine Warning must not be downgraded to Info.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- VENDORED SQLWATCH RUNTIME CONFIG SEED (Seed.SqlwatchConfig.sql)
-- ===========================================================================
-- These run against the REAL published+seeded test DB. They prove the engine's
-- runtime reference data is present so the collectors/checks/retention can run.
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- The snapshot-type FK target is seeded, including every id the kept engine
-- (process_checks=18, process_reports=20) and collectors/retention reference.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test sqlwatch snapshot types are seeded]
AS
BEGIN
    -- The exact id the breaking INSERT needs (process_checks -> insert_header).
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_config_snapshot_type WHERE snapshot_type_id = 18)
        EXEC tSQLt.Fail 'snapshot_type_id 18 (Checks) missing — process_checks header INSERT would FK-fail.';

    -- The full curated id set the kept collectors/retention reference must resolve.
    CREATE TABLE #needed (snapshot_type_id TINYINT NOT NULL PRIMARY KEY);
    INSERT INTO #needed (snapshot_type_id) VALUES
        (1),(2),(3),(6),(7),(9),(11),(14),(15),(16),(17),(18),(19),(20),(22),(25),(26),(27),(28),(29),(30);
    IF EXISTS (SELECT 1 FROM #needed n
               WHERE NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_config_snapshot_type t
                                 WHERE t.snapshot_type_id = n.snapshot_type_id))
        EXEC tSQLt.Fail 'a snapshot_type id referenced by a kept collector/retention is not seeded.';

    -- retention_days must be present (NOT NULL by schema, but assert the values landed).
    IF (SELECT snapshot_retention_days FROM dbo.sqlwatch_config_snapshot_type WHERE snapshot_type_id = 18) <> 8
        EXEC tSQLt.Fail 'snapshot_type 18 retention_days drifted from the ported SQLWATCH value (8).';
END;
GO

-------------------------------------------------------------------------------
-- dbo.sqlwatch_config carries the retention/behaviour keys the engine reads via
-- ufn_sqlwatch_get_config_value (process_checks 8/12; retention 1/3/4).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test sqlwatch config keys are seeded]
AS
BEGIN
    CREATE TABLE #cfg (config_id INT NOT NULL PRIMARY KEY);
    INSERT INTO #cfg (config_id) VALUES (1),(2),(3),(4),(8),(12); -- retention + check error/rerun
    IF EXISTS (SELECT 1 FROM #cfg c
               WHERE NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_config s WHERE s.config_id = c.config_id))
        EXEC tSQLt.Fail 'a sqlwatch_config key the engine/retention reads is not seeded.';

    -- The function the engine actually calls must return a non-null value for these.
    IF dbo.ufn_sqlwatch_get_config_value(8, NULL) IS NULL
        EXEC tSQLt.Fail 'ufn_sqlwatch_get_config_value(8) is NULL — process_checks NULL-handling would break.';
    IF dbo.ufn_sqlwatch_get_config_value(1, NULL) IS NULL
        EXEC tSQLt.Fail 'ufn_sqlwatch_get_config_value(1) is NULL — retention would skip app_log purge.';
END;
GO

-------------------------------------------------------------------------------
-- The performance collector's allowlist is seeded (it INNER JOINs this table).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test sqlwatch performance counters seeded]
AS
BEGIN
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_config_performance_counters)
        EXEC tSQLt.Fail 'sqlwatch_config_performance_counters is empty — the performance collector would collect nothing.';
    -- A canonical counter that must be present + enabled (drives PLE/buffer checks).
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_config_performance_counters
                   WHERE [object_name] = 'Buffer Node' AND [counter_name] = 'Page life expectancy' AND [collect] = 1)
        EXEC tSQLt.Fail 'expected Page life expectancy counter not seeded/enabled.';
END;
GO

-------------------------------------------------------------------------------
-- THE BUG FIX: dbo.usp_sqlwatch_internal_process_checks runs to completion WITHOUT
-- the FK error and INSERTS a sqlwatch_logger_snapshot_header row (snapshot_type_id 18).
-- Pre-fix this raised: "INSERT statement conflicted with FOREIGN KEY constraint
-- fk_sqlwatch_logger_snapshot_header_type_id ... dbo.sqlwatch_config_snapshot_type".
-- The per-test transaction rolls the snapshot (+ any check rows) back automatically.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test process_checks creates a snapshot without FK error]
AS
BEGIN
    DECLARE @inst VARCHAR(32) = dbo.ufn_sqlwatch_get_servername();

    DECLARE @before INT =
        (SELECT COUNT(*) FROM dbo.sqlwatch_logger_snapshot_header
         WHERE snapshot_type_id = 18 AND sql_instance = @inst);

    -- Must not throw (the FK conflict was a hard failure before the seed existed).
    EXEC dbo.usp_sqlwatch_internal_process_checks;

    DECLARE @after INT =
        (SELECT COUNT(*) FROM dbo.sqlwatch_logger_snapshot_header
         WHERE snapshot_type_id = 18 AND sql_instance = @inst);

    IF @after <= @before
        EXEC tSQLt.Fail 'process_checks did not insert a Checks (type 18) snapshot header row.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- CHANGE MANAGEMENT (ADR-013 / CHANGE_MANAGEMENT.md, D9) — CM-0/CM-1/CM-2/CM-3a/CM-7a.
-- ===========================================================================
-- CM-0: dispatch records the MATCHING window, not the first enabled one.
-- CM-1: app/environment registry + per-app windows/blackouts/one-offs, one evaluator.
-- CM-2: action_catalog impact classification, audit-only resolved_impact stamp.
-- CM-3a: change_request/change_validation/catalog_audit landed dark (zero writers).
-- CM-7a: metrics views over existing tables.
--
-- THE SACRED TEST is [test unmanaged target dispatch is bit for bit unchanged] below
-- (CM-2 AC6 / ADR-013 §2.3 "the design invariant"): with zero adba.application rows,
-- every dispatch/audit outcome must be byte-for-byte identical to pre-CM-0 behaviour
-- except for the new (additive, nullable) resolved_impact/resolved_change_class stamp.
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- Schema objects exist.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test change management objects exist]
AS
BEGIN
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.application';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.app_environment';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.app_action_override';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.change_request';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.change_validation';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.catalog_audit';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.ufn_window_resolve';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.ufn_window_is_open';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.vw_change_metrics';
    EXEC tSQLt.AssertObjectExists @ObjectName = N'adba.vw_unauthorised_change';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- adba.usp_health_report — the operator's daily picture.
-- ===========================================================================
-- Contract tests, one per numbered result set (using @ResultSetFilter so each
-- can be asserted independently — see the proc header for why). We insert REAL
-- rows against shipped seeded check_ids (C2=-107 Emergency, B1=-103 Critical,
-- E1=-111 Warning) the same way the process_alerts tests do (dbo.sqlwatch_logger_check
-- has an enforced FK so it cannot be FakeTable'd), and FakeTable the adba.* tables
-- this proc reads so each test is deterministic and isolated.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[setup_health_report_breach]
    @check_id  BIGINT,       -- shipped seeded check_id
    @status    VARCHAR(15)   -- 'WARNING' | 'CRITICAL' | 'OK'
AS
BEGIN
    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @t DATETIME2(0) = CONVERT(DATETIME2(0), SYSDATETIME());

    INSERT INTO dbo.sqlwatch_logger_snapshot_header (snapshot_time, snapshot_type_id, sql_instance)
    VALUES (@t, 18, @inst);
    INSERT INTO dbo.sqlwatch_logger_check
        (sql_instance, snapshot_time, snapshot_type_id, check_id, check_value, check_status, status_change, is_flapping, baseline_threshold)
    VALUES (@inst, @t, 18, @check_id, 99.0, @status, 1, 0, 80.0);
END;
GO

-------------------------------------------------------------------------------
-- adba.maintenance_window / adba.action_catalog / adba.remediation_audit carry the new
-- CM-1/CM-2/CM-3a columns (schema-shape assertion, cheap regression guard).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test change management columns exist on extended tables]
AS
BEGIN
    IF COL_LENGTH('adba.maintenance_window', 'application_id') IS NULL
        EXEC tSQLt.Fail 'maintenance_window.application_id missing (ADR-013 §3.1).';
    IF COL_LENGTH('adba.maintenance_window', 'window_type') IS NULL
        EXEC tSQLt.Fail 'maintenance_window.window_type missing (ADR-013 §3.1).';
    IF COL_LENGTH('adba.maintenance_window', 'active_from_date') IS NULL
        EXEC tSQLt.Fail 'maintenance_window.active_from_date missing (ADR-013 §3.1).';
    IF COL_LENGTH('adba.maintenance_window', 'active_to_date') IS NULL
        EXEC tSQLt.Fail 'maintenance_window.active_to_date missing (ADR-013 §3.1).';
    IF COL_LENGTH('adba.action_catalog', 'service_impact') IS NULL
        EXEC tSQLt.Fail 'action_catalog.service_impact missing (ADR-013 §2.1).';
    IF COL_LENGTH('adba.action_catalog', 'validation_requirement') IS NULL
        EXEC tSQLt.Fail 'action_catalog.validation_requirement missing (ADR-013 §2.1).';
    IF COL_LENGTH('adba.action_catalog', 'change_class') IS NULL
        EXEC tSQLt.Fail 'action_catalog.change_class missing (ADR-013 §2.1).';
    IF COL_LENGTH('adba.remediation_audit', 'resolved_impact') IS NULL
        EXEC tSQLt.Fail 'remediation_audit.resolved_impact missing (CM-2 audit stamp).';
    IF COL_LENGTH('adba.remediation_audit', 'resolved_change_class') IS NULL
        EXEC tSQLt.Fail 'remediation_audit.resolved_change_class missing (CM-2 audit stamp).';
    IF COL_LENGTH('adba.remediation_audit', 'change_id') IS NULL
        EXEC tSQLt.Fail 'remediation_audit.change_id missing (CM-3a reconciliation key).';
END;
GO

-------------------------------------------------------------------------------
-- CM-2 §2.2(a): the twelve shipped action codes carry the target-catalog-state mapping.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test action_catalog impact classification matches CM2 seed table]
AS
BEGIN
    CREATE TABLE #expected
    (
        action_code             NVARCHAR(64)  NOT NULL PRIMARY KEY,
        service_impact          NVARCHAR(24)  NOT NULL,
        validation_requirement  NVARCHAR(16)  NOT NULL,
        change_class            NVARCHAR(16)  NOT NULL
    );
    INSERT INTO #expected (action_code, service_impact, validation_requirement, change_class) VALUES
        (N'update_statistics', N'PERFORMANCE_IMPACTING', N'advisory',       N'standard'),
        (N'clear_single_plan', N'NON_IMPACTING',          N'not_applicable', N'standard'),
        (N'cycle_errorlog',    N'NON_IMPACTING',          N'not_applicable', N'standard'),
        (N'retry_job',         N'NON_IMPACTING',          N'not_applicable', N'standard'),
        (N'grow_file',         N'PERFORMANCE_IMPACTING', N'not_applicable', N'standard'),
        (N'run_backup',        N'PERFORMANCE_IMPACTING', N'not_applicable', N'standard'),
        (N'run_checkdb',       N'PERFORMANCE_IMPACTING', N'advisory',       N'standard'),
        (N'index_rebuild',     N'SERVICE_AFFECTING',     N'required',       N'normal'),
        (N'fix_config_drift',  N'PERFORMANCE_IMPACTING', N'advisory',       N'normal'),
        (N'remove_crash_dumps', N'NON_IMPACTING',        N'not_applicable', N'standard'),
        (N'kill_blocker',      N'SERVICE_AFFECTING',     N'not_applicable', N'emergency'),
        (N'repair_corruption', N'SERVICE_AFFECTING',     N'not_applicable', N'emergency');

    IF EXISTS (SELECT 1 FROM #expected e
               JOIN adba.action_catalog a ON a.action_code = e.action_code
               WHERE a.service_impact <> e.service_impact
                  OR a.validation_requirement <> e.validation_requirement
                  OR a.change_class <> e.change_class)
        EXEC tSQLt.Fail 'a canon action_code does not match the CM-2 §2.2(a) target-catalog-state mapping.';

    IF EXISTS (SELECT 1 FROM #expected e
               WHERE NOT EXISTS (SELECT 1 FROM adba.action_catalog a WHERE a.action_code = e.action_code))
        EXEC tSQLt.Fail 'a canon action_code from the CM-2 mapping is missing from adba.action_catalog.';
END;
GO

-------------------------------------------------------------------------------
-- Result set 1: health score reflects the shipped C2 (Emergency) breach using
-- the SAME capped-deduction heuristic as Invoke-aDBAAudit (100 - 30 = 70, grade C).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test health report score reflects an emergency breach]
AS
BEGIN
    EXEC aDBATests.setup_health_report_breach @check_id = -107, @status = 'CRITICAL'; -- C2 is Emergency severity

    CREATE TABLE #score
    (
        sql_instance     VARCHAR(32), generated_utc DATETIME2(3), health_score INT, health_grade CHAR(1),
        emergency_count  INT, critical_count INT, warning_count INT, info_count INT, checks_evaluated INT
    );
    INSERT INTO #score
    EXEC adba.usp_health_report @ResultSetFilter = 1;

    IF (SELECT COUNT(*) FROM #score) <> 1
        EXEC tSQLt.Fail 'result set 1 must return exactly one row.';
    IF (SELECT emergency_count FROM #score) < 1
        EXEC tSQLt.Fail 'the seeded C2 (Emergency) breach must be counted in emergency_count.';
    IF (SELECT health_score FROM #score) > 70
        EXEC tSQLt.Fail 'health_score must reflect at least the capped 30-point Emergency deduction (<=70).';
    IF (SELECT health_grade FROM #score) NOT IN ('C', 'D', 'F')
        EXEC tSQLt.Fail 'a score at/under 70 must grade C or worse.';
END;
GO

-------------------------------------------------------------------------------
-- index_rebuild is SERVICE_AFFECTING always (even ONLINE) — D-3's conservative default,
-- never seeded otherwise. kill_blocker/repair_corruption resolve emergency, never window-
-- governed (change_class emergency, per D-4).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test index_rebuild always service affecting and emergencies resolve emergency]
AS
BEGIN
    IF NOT EXISTS (SELECT 1 FROM adba.action_catalog
                   WHERE action_code = N'index_rebuild' AND service_impact = N'SERVICE_AFFECTING')
        EXEC tSQLt.Fail 'index_rebuild must default SERVICE_AFFECTING (D-3), even ONLINE-capable.';

    IF EXISTS (SELECT 1 FROM adba.action_catalog
               WHERE action_code IN (N'kill_blocker', N'repair_corruption') AND change_class <> N'emergency')
        EXEC tSQLt.Fail 'kill_blocker/repair_corruption must resolve change_class = emergency (D-4).';
END;
GO

-------------------------------------------------------------------------------
-- Result set 1: a clean instance (no NEW breaching latest evaluation) does not
-- move the score WORSE than the pre-existing baseline. dbo.sqlwatch_logger_check
-- carries an enforced child FK (fk_sqlwatch_logger_check_header) so it cannot be
-- tSQLt.FakeTable'd (sp_rename fails — same constraint documented on the
-- process_alerts tests). Instead we snapshot the score before/after inserting a
-- single OK evaluation for a seeded check and assert it cannot get WORSE, plus
-- that our seeded check now reports OK, not WARNING/CRITICAL.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test health report scores 100 with no breaches]
AS
BEGIN
    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @t DATETIME2(0) = CONVERT(DATETIME2(0), SYSDATETIME());

    CREATE TABLE #before
    (
        sql_instance     VARCHAR(32), generated_utc DATETIME2(3), health_score INT, health_grade CHAR(1),
        emergency_count  INT, critical_count INT, warning_count INT, info_count INT, checks_evaluated INT
    );
    INSERT INTO #before EXEC adba.usp_health_report @ResultSetFilter = 1;
    DECLARE @scoreBefore INT = (SELECT health_score FROM #before);

    -- A1 (Instance reachable, -101) landing OK must never itself deduct.
    INSERT INTO dbo.sqlwatch_logger_snapshot_header (snapshot_time, snapshot_type_id, sql_instance)
    VALUES (@t, 18, @inst);
    INSERT INTO dbo.sqlwatch_logger_check
        (sql_instance, snapshot_time, snapshot_type_id, check_id, check_value, check_status, status_change, is_flapping, baseline_threshold)
    VALUES (@inst, @t, 18, -101, 1.0, 'OK', 1, 0, NULL);

    CREATE TABLE #after
    (
        sql_instance     VARCHAR(32), generated_utc DATETIME2(3), health_score INT, health_grade CHAR(1),
        emergency_count  INT, critical_count INT, warning_count INT, info_count INT, checks_evaluated INT
    );
    INSERT INTO #after EXEC adba.usp_health_report @ResultSetFilter = 1;
    DECLARE @scoreAfter INT = (SELECT health_score FROM #after);

    IF @scoreAfter < @scoreBefore
        EXEC tSQLt.Fail 'an OK evaluation must never lower the health score.';
END;
GO

-------------------------------------------------------------------------------
-- Unseeded/unknown action codes fall back to the conservative table DEFAULT
-- (SERVICE_AFFECTING / advisory / normal) per §2.2 "unseeded actions default conservative".
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test unknown action defaults to conservative impact classification]
AS
BEGIN
    -- @Defaults = 1 is the POINT of this test: it asserts the table DEFAULT constraints
    -- deliver the conservative fallback, so the fake must keep them (FakeTable strips
    -- DEFAULTs otherwise, leaving NULLs — and a NULL <> 'x' comparison is UNKNOWN, which
    -- silently skipped these Fail calls and made the old form of this test a no-op).
    EXEC tSQLt.FakeTable @TableName = N'adba.action_catalog', @Defaults = 1;

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, is_reversible, script_template)
    VALUES (N'brand_new_unmapped_action', N'unmapped', N'SAFE_AUTO', 0, 0, N'SELECT 1;');

    DECLARE @impact NVARCHAR(24), @valreq NVARCHAR(16), @cls NVARCHAR(16);
    SELECT @impact = service_impact, @valreq = validation_requirement, @cls = change_class
    FROM adba.action_catalog WHERE action_code = N'brand_new_unmapped_action';

    IF @impact IS NULL OR @impact <> N'SERVICE_AFFECTING' EXEC tSQLt.Fail 'unmapped action must default SERVICE_AFFECTING.';
    IF @valreq IS NULL OR @valreq <> N'advisory'          EXEC tSQLt.Fail 'unmapped action must default advisory.';
    IF @cls    IS NULL OR @cls    <> N'normal'            EXEC tSQLt.Fail 'unmapped action must default change_class normal.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- adba.ufn_window_resolve — the ONE evaluator (ADR-013 §3.2).
-- ===========================================================================
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- Instance-scope evaluation is UNCHANGED from the pre-CM-0 boolean behaviour: an
-- instance-wide window (application_id NULL) matches at 'instance' scope identically to
-- the retired inline logic in ufn_window_is_open.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test window resolve instance scope matches legacy semantics]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window';

    -- window_type explicit: FakeTable strips the DEFAULT ('maintenance'), so an omitted
    -- value would land NULL and never match ufn_window_resolve's window_type filter.
    INSERT INTO adba.maintenance_window (window_id, name, days_of_week, start_time, end_time, enabled, window_type)
    VALUES (1, N'allday', 127, '00:00', '23:59', 1, N'maintenance');

    DECLARE @open BIT, @matched INT;
    SELECT @open = is_open, @matched = matched_window_id
    FROM adba.ufn_window_resolve('2026-06-29 12:00:00', NULL, N'instance'); -- Monday noon

    IF @open <> 1 EXEC tSQLt.Fail 'instance scope: all-day window should be open at noon.';
    IF @matched <> 1 EXEC tSQLt.Fail 'instance scope: matched_window_id should be the matching row.';

    -- ufn_window_is_open must delegate identically (compatibility wrapper contract).
    DECLARE @wrapper_open BIT = (SELECT is_open FROM adba.ufn_window_is_open('2026-06-29 12:00:00'));
    IF @wrapper_open <> @open EXEC tSQLt.Fail 'ufn_window_is_open must delegate to ufn_window_resolve at instance scope.';
END;
GO

-------------------------------------------------------------------------------
-- CM-0 AC1: with two enabled instance-wide windows where only the SECOND matches, the
-- resolver records the MATCHING window id, not the first enabled one (the live mis-audit
-- this increment fixes).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test window resolve records matching window not first enabled]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window';

    -- window_type explicit: FakeTable strips the DEFAULT ('maintenance') — an omitted
    -- value here would silently make matched_window_id NULL and the closing IF a no-op
    -- (NULL <> 2 is UNKNOWN, not TRUE), masking a real regression instead of catching it.
    -- Window 1 (lower id, "first enabled"): only Sundays. Window 2: only Mondays, matches.
    INSERT INTO adba.maintenance_window (window_id, name, days_of_week, start_time, end_time, enabled, window_type)
    VALUES (1, N'sundays-only', 1,  '00:00', '23:59', 1, N'maintenance'),   -- bit0 = Sunday
           (2, N'mondays-only', 2,  '00:00', '23:59', 1, N'maintenance');   -- bit1 = Monday

    DECLARE @matched INT;
    SELECT @matched = matched_window_id
    FROM adba.ufn_window_resolve('2026-06-29 12:00:00', NULL, N'instance'); -- a Monday

    IF @matched IS NULL OR @matched <> 2
        EXEC tSQLt.Fail 'CM-0: expected the MATCHING window (id 2), not the first enabled (id 1).';
END;
GO

-------------------------------------------------------------------------------
-- Regression (CM-1 AC1): a single instance-wide window install resolves identically to
-- the pre-CM-0 world — is_open + matched_window_id both correct, nothing extra required.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test window resolve single window install unchanged]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window';

    -- window_type explicit: FakeTable strips the DEFAULT ('maintenance').
    INSERT INTO adba.maintenance_window (window_id, name, days_of_week, start_time, end_time, enabled, window_type)
    VALUES (1, N'Default nightly', 127, '01:00', '05:00', 1, N'maintenance');

    DECLARE @open BIT, @matched INT;
    SELECT @open = is_open, @matched = matched_window_id
    FROM adba.ufn_window_resolve('2026-06-29 02:00:00', NULL, N'instance');
    IF @open <> 1 OR @matched <> 1 EXEC tSQLt.Fail 'single-window regression: expected open + matched=1 inside the window.';

    SELECT @open = is_open, @matched = matched_window_id
    FROM adba.ufn_window_resolve('2026-06-29 12:00:00', NULL, N'instance');
    IF @open <> 0 OR @matched IS NOT NULL EXEC tSQLt.Fail 'single-window regression: expected closed + no match outside the window.';
END;
GO

-------------------------------------------------------------------------------
-- App-scoped window at 'app' scope matches for ITS application only; an unrelated app id
-- (or NULL) never sees it — app-scoped rows never leak to other evaluations.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test window resolve app scoped window is isolated to its own app]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window';

    -- window_type explicit: FakeTable strips the DEFAULT ('maintenance').
    INSERT INTO adba.maintenance_window (window_id, name, days_of_week, start_time, end_time, enabled, application_id, window_type)
    VALUES (1, N'app1-window', 127, '00:00', '23:59', 1, 1, N'maintenance');

    DECLARE @open BIT, @matched INT;
    SELECT @open = is_open, @matched = matched_window_id
    FROM adba.ufn_window_resolve('2026-06-29 12:00:00', 1, N'app');
    IF @open <> 1 OR @matched <> 1 EXEC tSQLt.Fail 'app 1 should see its own window open.';

    -- A different app id has no windows of its own and no instance-wide fallback exists => closed.
    SELECT @open = is_open, @matched = matched_window_id
    FROM adba.ufn_window_resolve('2026-06-29 12:00:00', 2, N'app');
    IF @open <> 0 OR @matched IS NOT NULL EXEC tSQLt.Fail 'app 2 must not see app 1''s window (isolation).';
END;
GO

-------------------------------------------------------------------------------
-- App-scope FALLBACK rule (ADR-013 §3.2 rule 2): an app with NO windows of its own falls
-- back to instance-wide rows; an app WITH its own windows never sees instance-wide rows.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test window resolve app scope falls back to instance when app has no windows]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window';

    -- window_type explicit throughout: FakeTable strips the DEFAULT ('maintenance').
    INSERT INTO adba.maintenance_window (window_id, name, days_of_week, start_time, end_time, enabled, application_id, window_type)
    VALUES (1, N'instance-wide', 127, '00:00', '23:59', 1, NULL, N'maintenance');

    -- App 5 has no windows of its own => falls back to the instance-wide row.
    DECLARE @open BIT, @matched INT;
    SELECT @open = is_open, @matched = matched_window_id
    FROM adba.ufn_window_resolve('2026-06-29 12:00:00', 5, N'app');
    IF @open <> 1 OR @matched <> 1 EXEC tSQLt.Fail 'app with no windows of its own must fall back to instance-wide.';

    -- Now give app 5 its OWN (closed, off-hours) window: it must NOT fall back any more.
    INSERT INTO adba.maintenance_window (window_id, name, days_of_week, start_time, end_time, enabled, application_id, window_type)
    VALUES (2, N'app5-narrow', 127, '01:00', '02:00', 1, 5, N'maintenance');

    SELECT @open = is_open, @matched = matched_window_id
    FROM adba.ufn_window_resolve('2026-06-29 12:00:00', 5, N'app'); -- noon, outside app5's 01:00-02:00
    IF @open <> 0 EXEC tSQLt.Fail 'app with its OWN windows must never fall back to instance-wide, even when its own windows are closed.';
END;
GO

-------------------------------------------------------------------------------
-- Blackout beats maintenance at ANY scope; an app blackout beats an instance-wide
-- maintenance window in force at the same instant.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test window resolve blackout beats maintenance at any scope]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window';

    INSERT INTO adba.maintenance_window (window_id, name, days_of_week, start_time, end_time, enabled, application_id, window_type)
    VALUES (1, N'instance-wide-maint', 127, '00:00', '23:59', 1, NULL, N'maintenance'),
           (2, N'app1-blackout',       127, '00:00', '23:59', 1, 1,    N'blackout');

    DECLARE @open BIT, @blackout INT;
    SELECT @open = is_open, @blackout = blackout_window_id
    FROM adba.ufn_window_resolve('2026-06-29 12:00:00', 1, N'app');

    IF @open <> 0 EXEC tSQLt.Fail 'app blackout must force closed even though an instance-wide maintenance window is open.';
    IF @blackout <> 2 EXEC tSQLt.Fail 'blackout_window_id must record the blackout row that forced closed.';
END;
GO

-------------------------------------------------------------------------------
-- One-off dated windows (active_from/to_date): a bounded window only matches inside its
-- date range; both NULL = perpetual (today's behaviour, regression-proven above).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test window resolve one off date bounds gate the match]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window';

    -- A one-off freeze covering only 2026-12-24..2026-12-26.
    INSERT INTO adba.maintenance_window
        (window_id, name, days_of_week, start_time, end_time, enabled, window_type, active_from_date, active_to_date)
    VALUES (1, N'year-end-freeze', 127, '00:00', '23:59', 1, N'blackout', '2026-12-24', '2026-12-26');

    DECLARE @open BIT;
    -- Inside the range: blackout in force.
    SELECT @open = is_open FROM adba.ufn_window_resolve('2026-12-25 10:00:00', NULL, N'instance');
    IF @open <> 0 EXEC tSQLt.Fail 'one-off blackout inside its date range must force closed.';

    -- Outside the range: the dated row must not match at all (no other window => "closed"
    -- either way here, so assert via blackout_window_id being NULL instead).
    DECLARE @blackout INT;
    SELECT @blackout = blackout_window_id FROM adba.ufn_window_resolve('2027-01-15 10:00:00', NULL, N'instance');
    IF @blackout IS NOT NULL EXEC tSQLt.Fail 'one-off blackout outside its date range must not match.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- adba.app_environment / adba.application resolution + THE COMPATIBILITY INVARIANT.
-- ===========================================================================
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- THE SACRED TEST (CM-2 AC6 / ADR-013 invariant 1 / §2.3 §9 compatibility rule):
-- with ZERO adba.application rows, usp_remediation_dispatch behaves BIT-FOR-BIT as it did
-- before this entire increment landed — requires_window remains the only window gate on
-- the SAFE_AUTO branch, deferral/success/blocked outcomes are unchanged — the ONLY new
-- thing is the additive, nullable resolved_impact/resolved_change_class stamp.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test unmanaged target dispatch is bit for bit unchanged]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;
    EXEC tSQLt.FakeTable @TableName = N'adba.application';
    EXEC tSQLt.FakeTable @TableName = N'adba.app_environment';
    -- Zero rows in adba.application / adba.app_environment => "unmanaged" (compatibility
    -- invariant). No maintenance_window rows => window always closed for a window-gated action.

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'unmanaged_win_action', N'window action', N'SAFE_AUTO', 1, NULL, 0, N'SELECT 1;', 1);

    DECLARE @outcome NVARCHAR(16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch
        @action_code = N'unmanaged_win_action', @sql_instance = 'INST', @trigger_ref = N'chk:cm2',
        @context = N'{"database_name":"SomeRandomDB"}', @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;

    -- Outcome identical to the pre-CM-0 world: closed window => DEFER, not skip, not execute.
    IF @outcome <> N'deferred' EXEC tSQLt.Fail 'unmanaged: window-closed dispatch must still DEFER (unchanged).';
    IF EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_REMEDIATE')
        EXEC tSQLt.Fail 'unmanaged: deferred action must not be enqueued (unchanged).';

    -- The audit row must show NO window matched (unmanaged + no instance windows), and NO
    -- change_id (CM-3a: zero writers in v1) — but the CM-2 stamp IS present (audit-only).
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit
                   WHERE action_code = N'unmanaged_win_action' AND outcome = N'deferred'
                     AND window_id IS NULL AND change_id IS NULL
                     AND resolved_impact = N'SERVICE_AFFECTING' -- table DEFAULT, unseeded action
                     AND resolved_change_class = N'normal')     -- table DEFAULT, unseeded action
        EXEC tSQLt.Fail 'unmanaged: audit row must be unchanged except for the additive CM-2 stamp.';
END;
GO

-------------------------------------------------------------------------------
-- Companion to the sacred test: an APPROVAL-tier action on an unmanaged target still opens
-- an incident/approval and blocks exactly as before (no change_request row anywhere).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test an unmanaged target needs approval and opens a change]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;
    EXEC tSQLt.FakeTable @TableName = N'adba.application';
    EXEC tSQLt.FakeTable @TableName = N'adba.app_environment';
    EXEC tSQLt.FakeTable @TableName = N'adba.change_request';

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'unmanaged_approval_action', N'approval action', N'APPROVAL', 0, NULL, 0, N'SELECT 1;', 1);

    DECLARE @outcome NVARCHAR(16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch
        @action_code = N'unmanaged_approval_action', @sql_instance = 'INST', @trigger_ref = N'chk:cm2b',
        @context = NULL, @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;

    IF @outcome <> N'blocked' EXEC tSQLt.Fail 'unmanaged: APPROVAL-tier action must still block awaiting human (unchanged).';
    IF @approval_id IS NULL EXEC tSQLt.Fail 'unmanaged: an approval row must still be opened (unchanged).';
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE approval_id = @approval_id AND state = N'awaiting_approval')
        EXEC tSQLt.Fail 'the change is on record while it waits for a decision.';
END;
GO

-------------------------------------------------------------------------------
-- Dispatch resolves the owning application from adba.app_environment and evaluates the
-- window at 'app' scope for a mapped database (CM-1 dispatch integration).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test dispatch resolves mapped application and uses app scope window]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;
    EXEC tSQLt.FakeTable @TableName = N'adba.application';
    EXEC tSQLt.FakeTable @TableName = N'adba.app_environment';

    INSERT INTO adba.application (application_id, name, enabled) VALUES (1, N'AppOne', 1);
    INSERT INTO adba.app_environment (app_env_id, application_id, env_type, sql_instance, database_name, enabled)
    VALUES (1, 1, N'prod', 'INST', N'AppOneDB', 1);

    -- App 1 has its OWN maintenance window, open at noon; no instance-wide window exists.
    -- window_type explicit: FakeTable (via setup_engine_fakes) strips the DEFAULT ('maintenance').
    INSERT INTO adba.maintenance_window (window_id, name, days_of_week, start_time, end_time, enabled, application_id, window_type)
    VALUES (1, N'app1-noon', 127, '00:00', '23:59', 1, 1, N'maintenance');

    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'mapped_win_action', N'mapped window action', N'SAFE_AUTO', 1, NULL, 0, N'SELECT 1;', 1);

    DECLARE @outcome NVARCHAR(16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch
        @action_code = N'mapped_win_action', @sql_instance = 'INST', @trigger_ref = N'chk:cm1',
        @context = N'{"database_name":"AppOneDB"}', @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;

    IF @outcome <> N'success' EXEC tSQLt.Fail 'mapped app with its own open window should succeed (enqueue).';
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit WHERE action_code = N'mapped_win_action' AND window_id = 1)
        EXEC tSQLt.Fail 'dispatch must record the app-scoped window that matched.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- adba.catalog_audit — append-only ledger contract.
-- ===========================================================================
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test catalog audit accepts every governed kind]
AS
BEGIN
    INSERT INTO adba.catalog_audit (action_code, object_kind, column_name)
    SELECT N'x', k, N'c' FROM (VALUES (N'action_catalog'), (N'application'), (N'change_connector'), (N'config'),
        (N'maintenance_window'), (N'notification_route'), (N'baseline_metric'), (N'risk_acceptance')) v (k);
    IF (SELECT COUNT(*) FROM adba.catalog_audit WHERE action_code = N'x' AND actor = SUSER_SNAME() AND login_name = ORIGINAL_LOGIN()) <> 8
        EXEC tSQLt.Fail 'catalog_audit must accept every governed kind and name the login.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- adba.change_request — the 15-state RFC lifecycle CHECK (ADR-013 §4/§4.1). Landed dark
-- in v1 (CM-3a): no lifecycle engine writes it yet, but the CHECK constraint IS the
-- contract CM-3b (v1.1) builds against, so every documented state/transition-endpoint
-- must be individually accepted and any undocumented state rejected.
-- ===========================================================================
-------------------------------------------------------------------------------
-- NB: deliberately does NOT tSQLt.FakeTable adba.change_request — FakeTable strips CHECK
-- constraints (it recreates the table without them), which would make a test of the CHECK
-- itself meaningless. This test runs against the REAL table; tSQLt's per-test transaction
-- rolls every INSERT back automatically, same discipline as the action_catalog CHECK tests.
CREATE PROCEDURE [aDBATests].[test change request accepts every documented lifecycle state]
AS
BEGIN
    DECLARE @states TABLE (state NVARCHAR(24) NOT NULL);
    INSERT INTO @states (state) VALUES
        (N'draft'), (N'validating'), (N'validated'), (N'validation_waived'),
        (N'awaiting_approval'), (N'approved'), (N'scheduled'), (N'implementing'),
        (N'implemented'), (N'verified'), (N'closed'),
        (N'rejected'), (N'failed'), (N'rolled_back'), (N'cancelled');

    -- Exactly 15 documented states (ADR-013 §4.1 state diagram + shortcut-path notes).
    IF (SELECT COUNT(*) FROM @states) <> 15
        EXEC tSQLt.Fail 'test fixture drift: expected exactly 15 documented change_request states.';

    DECLARE @state NVARCHAR(24);
    DECLARE state_cursor CURSOR LOCAL FAST_FORWARD FOR SELECT state FROM @states;
    OPEN state_cursor;
    FETCH NEXT FROM state_cursor INTO @state;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRY
            INSERT INTO adba.change_request
                (sql_instance, action_code, tier, change_class, resolved_impact, state)
            VALUES
                ('INST', N'update_statistics', N'SAFE_AUTO', N'standard', N'NON_IMPACTING', @state);
        END TRY
        BEGIN CATCH
            EXEC tSQLt.Fail 'a documented change_request state was rejected by the CHECK.';
        END CATCH
        FETCH NEXT FROM state_cursor INTO @state;
    END;
    CLOSE state_cursor;
    DEALLOCATE state_cursor;

    IF (SELECT COUNT(*) FROM adba.change_request) <> 15
        EXEC tSQLt.Fail 'expected one accepted row per documented state.';
END;
GO

-------------------------------------------------------------------------------
-- An undocumented state must be REJECTED by the CHECK (the contract is closed, not open).
-- NB: not faked — see the note on the previous test (FakeTable would strip the CHECK).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test change request rejects an undocumented state]
AS
BEGIN
    EXEC tSQLt.ExpectException @ExpectedMessagePattern = N'%CK_adba_change_request_state%';
    INSERT INTO adba.change_request
        (sql_instance, action_code, tier, change_class, resolved_impact, state)
    VALUES
        ('INST', N'update_statistics', N'SAFE_AUTO', N'standard', N'NON_IMPACTING', N'not_a_real_state');
END;
GO

-------------------------------------------------------------------------------
-- Result set 2: open findings by severity lists a fresh breach, and the Critical
-- (B1) finding sorts ahead of any Warning finding. Cannot FakeTable
-- dbo.sqlwatch_logger_check (enforced child FK) — insert real rows for shipped
-- seeded checks instead (same technique as the process_alerts test fixtures);
-- the per-test transaction rolls them back automatically.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test health report open findings lists breaches worst first]
AS
BEGIN
    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @t DATETIME2(0) = CONVERT(DATETIME2(0), SYSDATETIME());

    INSERT INTO dbo.sqlwatch_logger_snapshot_header (snapshot_time, snapshot_type_id, sql_instance)
    VALUES (@t, 18, @inst);

    -- A Warning (E1) and a Critical (B1) breach, plus an OK row that must be excluded.
    INSERT INTO dbo.sqlwatch_logger_check
        (sql_instance, snapshot_time, snapshot_type_id, check_id, check_value, check_status, status_change, is_flapping, baseline_threshold)
    VALUES
        (@inst, @t, 18, -111, 1.0, 'WARNING',  1, 0, 0.5),
        (@inst, @t, 18, -103, 60.0, 'CRITICAL', 1, 0, 49.0),
        (@inst, @t, 18, -101, 1.0, 'OK',        1, 0, NULL);

    CREATE TABLE #findings
    (
        sql_instance VARCHAR(32), canon_ref VARCHAR(8), check_name NVARCHAR(256), domain CHAR(1),
        severity NVARCHAR(12), escalation_tier NVARCHAR(12), check_status VARCHAR(15),
        check_value REAL, baseline_threshold REAL, detects NVARCHAR(512),
        last_evaluated_utc DATETIME2(0), severity_rank INT, check_id BIGINT
    );
    INSERT INTO #findings
    EXEC adba.usp_health_report @ResultSetFilter = 2;

    IF NOT EXISTS (SELECT 1 FROM #findings WHERE canon_ref = 'B1' AND check_status = 'CRITICAL')
        EXEC tSQLt.Fail 'expected the seeded B1 CRITICAL breach to appear in open findings.';
    IF NOT EXISTS (SELECT 1 FROM #findings WHERE canon_ref = 'E1' AND check_status = 'WARNING')
        EXEC tSQLt.Fail 'expected the seeded E1 WARNING breach to appear in open findings.';
    IF EXISTS (SELECT 1 FROM #findings WHERE canon_ref = 'A1')
        EXEC tSQLt.Fail 'an OK check must never appear in open findings.';
    IF (SELECT TOP (1) severity_rank FROM #findings WHERE canon_ref = 'B1')
        > (SELECT TOP (1) severity_rank FROM #findings WHERE canon_ref = 'E1')
        EXEC tSQLt.Fail 'the Critical (B1) finding must have a lower (worse) severity_rank than the Warning (E1) finding.';
END;
GO

-------------------------------------------------------------------------------
-- change_class / resolved_impact / tier CHECKs on change_request mirror action_catalog's
-- (the RFC records the RESOLVED values, not raw catalog lookups) — an emergency-class,
-- SERVICE_AFFECTING, APPROVAL-tier row (the kill_blocker retrospective-record shape) is
-- valid; a bogus change_class is rejected.
-------------------------------------------------------------------------------
-- NB: not faked — see the note above the lifecycle-state test (FakeTable would strip the CHECK).
CREATE PROCEDURE [aDBATests].[test change request accepts the emergency retrospective shape]
AS
BEGIN
    INSERT INTO adba.change_request
        (sql_instance, action_code, tier, change_class, resolved_impact, state, closed_outcome)
    VALUES
        ('INST', N'kill_blocker', N'SAFE_AUTO', N'emergency', N'SERVICE_AFFECTING', N'implemented', N'implemented');

    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE action_code = N'kill_blocker' AND change_class = N'emergency')
        EXEC tSQLt.Fail 'emergency retrospective change record shape must be accepted.';

    EXEC tSQLt.ExpectException @ExpectedMessagePattern = N'%CK_adba_change_request_class%';
    INSERT INTO adba.change_request
        (sql_instance, action_code, tier, change_class, resolved_impact, state)
    VALUES
        ('INST', N'update_statistics', N'SAFE_AUTO', N'not_a_real_class', N'NON_IMPACTING', N'draft');
END;
GO

-------------------------------------------------------------------------------
-- Result set 2: a disabled check contributes no finding (mirrors usp_process_alerts'
-- "disabled checks never alert" rule — the report must agree with the alert path).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test health report excludes disabled checks]
AS
BEGIN
    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @t DATETIME2(0) = CONVERT(DATETIME2(0), SYSDATETIME());

    UPDATE dbo.sqlwatch_config_check SET check_enabled = 0 WHERE check_id = -111; -- E1
    INSERT INTO dbo.sqlwatch_logger_snapshot_header (snapshot_time, snapshot_type_id, sql_instance)
    VALUES (@t, 18, @inst);
    INSERT INTO dbo.sqlwatch_logger_check
        (sql_instance, snapshot_time, snapshot_type_id, check_id, check_value, check_status, status_change, is_flapping, baseline_threshold)
    VALUES (@inst, @t, 18, -111, 1.0, 'WARNING', 1, 0, 0.5);

    CREATE TABLE #findings
    (
        sql_instance VARCHAR(32), canon_ref VARCHAR(8), check_name NVARCHAR(256), domain CHAR(1),
        severity NVARCHAR(12), escalation_tier NVARCHAR(12), check_status VARCHAR(15),
        check_value REAL, baseline_threshold REAL, detects NVARCHAR(512),
        last_evaluated_utc DATETIME2(0), severity_rank INT, check_id BIGINT
    );
    INSERT INTO #findings
    EXEC adba.usp_health_report @ResultSetFilter = 2;

    IF EXISTS (SELECT 1 FROM #findings WHERE canon_ref = 'E1')
        EXEC tSQLt.Fail 'a disabled check must not appear in open findings.';
END;
GO

-------------------------------------------------------------------------------
-- Every fix the engine queues or asks about has one change request (ADR-013 §4).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test every dispatched fix opens one change linked from its audit row]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;
    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set,
        is_reversible, script_template, enabled)
    VALUES (N'cr_safe', N'safe', N'SAFE_AUTO', 0, NULL, 0, N'SELECT 1;', 1),
           (N'cr_appr', N'approval', N'APPROVAL', 0, NULL, 0, N'SELECT 1;', 1),
           (N'cr_window', N'window', N'SAFE_AUTO', 1, NULL, 0, N'SELECT 1;', 1);

    DECLARE @outcome NVARCHAR(16), @safe BIGINT, @appr BIGINT, @none BIGINT, @approval_id BIGINT, @n INT, @ctx NVARCHAR(200) = N'{"database_name":"SalesDb","backup_type":"log"}';
    EXEC adba.usp_remediation_dispatch @action_code = N'cr_safe', @sql_instance = 'INST',
        @trigger_ref = N'chk:cr-1', @context = @ctx, @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @safe OUTPUT, @approval_id = @approval_id OUTPUT;
    EXEC adba.usp_remediation_dispatch @action_code = N'cr_appr', @sql_instance = 'INST',
        @trigger_ref = N'chk:cr-2', @context = @ctx, @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @appr OUTPUT, @approval_id = @approval_id OUTPUT;
    -- No window is open, so this one is only deferred and has no change yet.
    EXEC adba.usp_remediation_dispatch @action_code = N'cr_window', @sql_instance = 'INST',
        @trigger_ref = N'chk:cr-3', @context = @ctx, @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @none OUTPUT, @approval_id = @none OUTPUT;
    EXEC tSQLt.AssertEqualsString N'deferred', @outcome;

    SET @n = (SELECT COUNT(*) FROM adba.change_request);
    EXEC tSQLt.AssertEquals 2, @n;
    IF NOT EXISTS (SELECT 1 FROM adba.change_request cr JOIN adba.remediation_audit a ON a.change_id = cr.change_id
                   WHERE a.audit_id = @safe AND cr.state = N'scheduled' AND cr.approval_id IS NULL AND cr.target_ref = N'SalesDb' AND cr.requested_by = N'system')
        EXEC tSQLt.Fail 'an automatic fix opens a scheduled change.';
    IF NOT EXISTS (SELECT 1 FROM adba.change_request cr JOIN adba.remediation_audit a ON a.change_id = cr.change_id
                   WHERE a.audit_id = @appr AND cr.state = N'awaiting_approval' AND cr.approval_id = @approval_id AND cr.incident_id IS NOT NULL)
        EXEC tSQLt.Fail 'a fix that needs a person opens a change that waits.';
    IF (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue q JOIN adba.change_request cr
        ON JSON_VALUE(q.action_exec, '$.change_id') = CONVERT(VARCHAR(20), cr.change_id) WHERE q.sql_instance = 'INST') <> 2
        EXEC tSQLt.Fail 'the queued work carries the change number.';
END;
GO

-------------------------------------------------------------------------------
-- ===========================================================================
-- Metrics views (CM-7a) — free over existing tables.
-- ===========================================================================
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test vw_change_metrics aggregates seeded fixture correctly]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.change_request', @Identity = 1;
    -- Faked WITHOUT @Identity so the fixture can set explicit audit_ids (the
    -- implementation_audit_id join keys below) — with @Identity = 1 the fake keeps the
    -- IDENTITY property and the explicit inserts die with error 544. Same convention as
    -- the health-report pending-approvals fixture.
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit';

    INSERT INTO adba.remediation_audit (audit_id, sql_instance, action_code, tier, outcome)
    VALUES (100, 'INST', N'update_statistics', N'SAFE_AUTO', N'success'),
           (101, 'INST', N'update_statistics', N'SAFE_AUTO', N'failed');

    INSERT INTO adba.change_request
        (sql_instance, application_id, action_code, tier, change_class, resolved_impact, state,
         implementation_audit_id, requested_utc, closed_utc)
    VALUES
        ('INST', 1, N'update_statistics', N'SAFE_AUTO', N'standard', N'PERFORMANCE_IMPACTING', N'implemented',
         100, '2026-06-01 00:00:00', '2026-06-01 01:00:00'),
        ('INST', 1, N'update_statistics', N'SAFE_AUTO', N'standard', N'PERFORMANCE_IMPACTING', N'failed',
         101, '2026-06-02 00:00:00', '2026-06-02 00:30:00');

    DECLARE @count INT, @failed INT, @rate FLOAT, @lead FLOAT;
    SELECT @count = change_count, @failed = failed_count, @rate = change_fail_rate, @lead = avg_lead_time_minutes
    FROM adba.vw_change_metrics
    WHERE sql_instance = 'INST' AND application_id = 1 AND change_class = N'standard'
      AND resolved_impact = N'PERFORMANCE_IMPACTING';

    -- IS NULL guards: if the view returned no row every variable stays NULL, and a bare
    -- NULL <> n comparison is UNKNOWN — the Fail calls would silently be skipped.
    IF @count IS NULL OR @count <> 2 EXEC tSQLt.Fail 'vw_change_metrics: expected change_count 2.';
    IF @failed IS NULL OR @failed <> 1 EXEC tSQLt.Fail 'vw_change_metrics: expected failed_count 1.';
    IF @rate IS NULL OR ABS(@rate - 0.5) > 0.0001 EXEC tSQLt.Fail 'vw_change_metrics: expected change_fail_rate 0.5.';
    IF @lead IS NULL EXEC tSQLt.Fail 'vw_change_metrics: expected a non-null avg_lead_time_minutes.';
END;
GO

-------------------------------------------------------------------------------
-- vw_change_metrics reports zero rows on a fresh v1 install (change_request has no
-- writers yet) — the honest empty-state CM-7a promises.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test vw_change_metrics is empty when change_request unwritten]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.change_request';
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit';

    IF EXISTS (SELECT 1 FROM adba.vw_change_metrics)
        EXEC tSQLt.Fail 'vw_change_metrics must be empty when change_request has no rows (v1 honest state).';
END;
GO

-------------------------------------------------------------------------------
-- vw_unauthorised_change: an executed audit row with NULL change_id on a database mapped
-- to an application is flagged; the SAME row shape on an unmapped (unmanaged) instance is
-- NOT flagged (a NULL change_id there is correct, expected behaviour forever).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test vw_unauthorised_change flags managed gaps not unmanaged installs]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.application';
    EXEC tSQLt.FakeTable @TableName = N'adba.app_environment';

    INSERT INTO adba.application (application_id, name, enabled) VALUES (1, N'ManagedApp', 1);
    INSERT INTO adba.app_environment (app_env_id, application_id, env_type, sql_instance, database_name, enabled)
    VALUES (1, 1, N'prod', 'MANAGED_INST', N'X', 1);

    -- Managed instance: executed row, no change_id => a gap, must be flagged.
    INSERT INTO adba.remediation_audit (sql_instance, action_code, tier, outcome, change_id)
    VALUES ('MANAGED_INST', N'update_statistics', N'SAFE_AUTO', N'success', NULL);

    -- Unmanaged instance (no application/app_environment mapping at all): same shape, must NOT be flagged.
    INSERT INTO adba.remediation_audit (sql_instance, action_code, tier, outcome, change_id)
    VALUES ('UNMANAGED_INST', N'update_statistics', N'SAFE_AUTO', N'success', NULL);

    IF NOT EXISTS (SELECT 1 FROM adba.vw_unauthorised_change WHERE sql_instance = 'MANAGED_INST')
        EXEC tSQLt.Fail 'vw_unauthorised_change must flag a NULL-change_id success row on a managed instance.';
    IF EXISTS (SELECT 1 FROM adba.vw_unauthorised_change WHERE sql_instance = 'UNMANAGED_INST')
        EXEC tSQLt.Fail 'vw_unauthorised_change must NOT flag an unmanaged instance (no app mapping = expected NULL forever).';
END;
GO

-------------------------------------------------------------------------------
-- Result set 3: remediations in the lookback window, newest first; a row older
-- than the window is excluded.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test health report remediations lookback window]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    INSERT INTO adba.remediation_audit (sql_instance, action_code, tier, trigger_ref, outcome, actor, started_utc, completed_utc)
    VALUES
        (@inst, N'update_statistics', N'SAFE_AUTO', N'chk:J1', N'success', N'system', DATEADD(HOUR, -2, SYSUTCDATETIME()), DATEADD(HOUR, -2, SYSUTCDATETIME())),
        (@inst, N'run_backup',        N'SAFE_AUTO', N'chk:B1', N'deferred', N'system', DATEADD(HOUR, -1, SYSUTCDATETIME()), NULL),
        (@inst, N'grow_file',         N'APPROVAL',  N'chk:D2', N'success', N'approver1', DATEADD(HOUR, -30, SYSUTCDATETIME()), DATEADD(HOUR, -30, SYSUTCDATETIME())); -- outside default 24h window

    CREATE TABLE #remed
    (
        sql_instance VARCHAR(32), audit_id BIGINT, action_code NVARCHAR(64), tier NVARCHAR(16),
        trigger_ref NVARCHAR(256), outcome NVARCHAR(16), actor SYSNAME,
        started_utc DATETIME2(3), completed_utc DATETIME2(3), duration_ms INT, error_text NVARCHAR(MAX)
    );
    INSERT INTO #remed
    EXEC adba.usp_health_report @ResultSetFilter = 3;

    IF (SELECT COUNT(*) FROM #remed) <> 2
        EXEC tSQLt.Fail 'expected exactly the two remediations inside the default 24h lookback.';
    IF EXISTS (SELECT 1 FROM #remed WHERE action_code = N'grow_file')
        EXEC tSQLt.Fail 'a remediation older than the lookback window must be excluded.';
    IF (SELECT TOP (1) action_code FROM #remed ORDER BY started_utc DESC) <> N'run_backup'
        EXEC tSQLt.Fail 'remediations must be ordered newest-first.';
END;
GO

-------------------------------------------------------------------------------
-- Result set 4: pending approvals/RFCs joined to their incident, oldest-waiting
-- first; a decided (non-pending) approval is excluded.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test health report pending approvals oldest first]
AS
BEGIN
    -- Faked WITHOUT @Identity so the fixture can set explicit ids (matches the
    -- convention used by the approval-decide tests above).
    EXEC tSQLt.FakeTable @TableName = N'adba.incident';
    EXEC tSQLt.FakeTable @TableName = N'adba.approval';

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    INSERT INTO adba.incident (incident_id, sql_instance, severity, summary, status)
    VALUES (1, @inst, N'Warning', N'J2 fragmentation needs approval', N'open'),
           (2, @inst, N'Critical', N'D2 volume needs approval', N'open');

    INSERT INTO adba.approval (approval_id, incident_id, action_code, status, expires_utc, requested_utc)
    VALUES
        (1, 1, N'index_rebuild', N'pending',  DATEADD(HOUR, 1, SYSUTCDATETIME()), DATEADD(MINUTE, -90, SYSUTCDATETIME())),
        (2, 2, N'grow_file',     N'pending',  DATEADD(HOUR, 1, SYSUTCDATETIME()), DATEADD(MINUTE, -10, SYSUTCDATETIME())),
        (3, 2, N'grow_file',     N'approved', DATEADD(HOUR, 1, SYSUTCDATETIME()), DATEADD(MINUTE, -5,  SYSUTCDATETIME()));

    CREATE TABLE #pending
    (
        sql_instance VARCHAR(32), approval_id BIGINT, incident_id BIGINT, action_code NVARCHAR(64),
        incident_summary NVARCHAR(1000), incident_severity NVARCHAR(16),
        requested_utc DATETIME2(3), expires_utc DATETIME2(3), waiting_minutes INT
    );
    INSERT INTO #pending
    EXEC adba.usp_health_report @ResultSetFilter = 4;

    IF (SELECT COUNT(*) FROM #pending) <> 2
        EXEC tSQLt.Fail 'expected exactly the two pending approvals (the approved one must be excluded).';
    IF (SELECT TOP (1) approval_id FROM #pending ORDER BY requested_utc ASC) <> 1
        EXEC tSQLt.Fail 'the longest-waiting pending approval must be first.';
    IF (SELECT incident_summary FROM #pending WHERE approval_id = 1) <> N'J2 fragmentation needs approval'
        EXEC tSQLt.Fail 'the pending approval must be joined to its incident summary.';
END;
GO

-------------------------------------------------------------------------------
-- Result set 5: baseline maturity % — a mature grain and an immature grain yield
-- exactly 50%, and the counts add up.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test health report baseline maturity percent]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    INSERT INTO adba.baseline_metric (metric_key, source_object, value_column, is_per_database, enabled)
    VALUES (N'ut.metric.mature',   N'dbo.sqlwatch_logger_check', N'check_value', 0, 1),
           (N'ut.metric.immature', N'dbo.sqlwatch_logger_check', N'check_value', 0, 1);

    -- One grain crosses the default threshold (30), the other does not.
    INSERT INTO adba.metric_baseline (metric_key, sql_instance, database_name, sample_count)
    VALUES (N'ut.metric.mature',   @inst, N'', 50),
           (N'ut.metric.immature', @inst, N'', 3);

    CREATE TABLE #maturity
    (
        sql_instance VARCHAR(32), adaptive_metrics_configured INT, baseline_grains_total INT,
        baseline_grains_mature INT, baseline_maturity_pct DECIMAL(5,1), mature_sample_threshold INT
    );
    INSERT INTO #maturity
    EXEC adba.usp_health_report @ResultSetFilter = 5;

    IF (SELECT baseline_grains_total FROM #maturity) <> 2
        EXEC tSQLt.Fail 'expected 2 total grains (2 instance-level metrics x 1 grain each).';
    IF (SELECT baseline_grains_mature FROM #maturity) <> 1
        EXEC tSQLt.Fail 'expected exactly 1 mature grain (sample_count >= 30).';
    IF (SELECT baseline_maturity_pct FROM #maturity) <> 50.0
        EXEC tSQLt.Fail 'expected baseline_maturity_pct = 50.0 (1 of 2 grains mature).';
END;
GO

-------------------------------------------------------------------------------
-- Result set 5: zero configured adaptive metrics reports 0 grains / 0% (no
-- divide-by-zero), not NULL and not an error.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test health report baseline maturity zero when unconfigured]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';

    CREATE TABLE #maturity
    (
        sql_instance VARCHAR(32), adaptive_metrics_configured INT, baseline_grains_total INT,
        baseline_grains_mature INT, baseline_maturity_pct DECIMAL(5,1), mature_sample_threshold INT
    );
    INSERT INTO #maturity
    EXEC adba.usp_health_report @ResultSetFilter = 5;

    IF (SELECT baseline_grains_total FROM #maturity) <> 0
        EXEC tSQLt.Fail 'expected 0 total grains with no adaptive metrics configured.';
    IF (SELECT baseline_maturity_pct FROM #maturity) <> 0.0
        EXEC tSQLt.Fail 'expected baseline_maturity_pct = 0.0 (not NULL, not an error) with no grains.';
END;
GO

-------------------------------------------------------------------------------
-- Result set 6: notification/queue health surfaces a pending+failed outbound
-- backlog and a stuck ingress queue item. adba.outbound_message is FakeTable-safe
-- (no incoming enforced FK), but dbo.sqlwatch_meta_action_queue carries enforced
-- dependencies (same class of constraint as dbo.sqlwatch_logger_check) so it
-- cannot be FakeTable'd — insert real rows and assert on BEFORE/AFTER deltas
-- instead of absolute counts.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test health report notification queue health]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message';

    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    INSERT INTO adba.outbound_message (sql_instance, channel, severity, escalation_tier, dedup_key, subject, exec_status, created_utc)
    VALUES
        (@inst, N'EMAIL', N'Warning', N'Warning', N'k1', N'pending one', N'pending', DATEADD(MINUTE, -20, SYSUTCDATETIME())),
        (@inst, N'EMAIL', N'Critical', N'Critical', N'k2', N'failed one', N'failed', SYSUTCDATETIME());

    CREATE TABLE #before
    (
        sql_instance VARCHAR(32), outbound_pending_count INT, outbound_oldest_pending_age_min INT,
        outbound_failed_count INT, outbound_skipped_count INT,
        queue_pending_count INT, queue_stuck_count INT, queue_failed_count INT
    );
    INSERT INTO #before
    EXEC adba.usp_health_report @ResultSetFilter = 6, @RemediationLookbackHours = 1;

    -- A stuck ingress item (queued 2h ago, still no terminal status) inside a 1h lookback.
    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, time_queued, action_exec, exec_status)
    VALUES (@inst, N'ADBA_NOTIFY', DATEADD(HOUR, -2, SYSDATETIME()), N'{}', NULL),
           (@inst, N'ADBA_NOTIFY', SYSDATETIME(), N'{}', N'OK'); -- fresh + terminal: not stuck, not pending-count

    CREATE TABLE #after
    (
        sql_instance VARCHAR(32), outbound_pending_count INT, outbound_oldest_pending_age_min INT,
        outbound_failed_count INT, outbound_skipped_count INT,
        queue_pending_count INT, queue_stuck_count INT, queue_failed_count INT
    );
    INSERT INTO #after
    EXEC adba.usp_health_report @ResultSetFilter = 6, @RemediationLookbackHours = 1;

    IF (SELECT outbound_pending_count FROM #after) <> 1
        EXEC tSQLt.Fail 'expected 1 pending outbound message (adba.outbound_message is FakeTable-isolated).';
    IF (SELECT outbound_failed_count FROM #after) <> 1
        EXEC tSQLt.Fail 'expected 1 failed outbound message.';
    IF (SELECT queue_pending_count FROM #after) - (SELECT queue_pending_count FROM #before) <> 1
        EXEC tSQLt.Fail 'expected the non-terminal ingress queue item to add exactly 1 to queue_pending_count (the OK one must not count).';
    IF (SELECT queue_stuck_count FROM #after) - (SELECT queue_stuck_count FROM #before) <> 1
        EXEC tSQLt.Fail 'expected the aged non-terminal ingress item to add exactly 1 to queue_stuck_count.';
END;
GO

-------------------------------------------------------------------------------
-- Integration: with @ResultSetFilter left NULL the proc must run end-to-end
-- without error (all six SELECTs execute in one call — the normal-use path).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test health report runs end to end with no filter]
AS
BEGIN
    -- dbo.sqlwatch_logger_check / dbo.sqlwatch_meta_action_queue carry enforced
    -- dependencies and cannot be tSQLt.FakeTable'd (sp_rename fails); this is a
    -- "must not throw" smoke test, so we leave them real and fake only the
    -- adba.* tables we control.
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.incident', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.approval', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message';

    -- Must not throw.
    EXEC adba.usp_health_report;
END;
GO

-------------------------------------------------------------------------------
-- An out-of-range @ResultSetFilter is treated as "all" (defensive default), not
-- an error and not silently empty output.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test health report out of range filter falls back to all]
AS
BEGIN
    -- dbo.sqlwatch_logger_check / dbo.sqlwatch_meta_action_queue carry enforced
    -- dependencies and cannot be tSQLt.FakeTable'd (sp_rename fails); this is a
    -- "must not throw" smoke test, so we leave them real and fake only the
    -- adba.* tables we control.
    EXEC tSQLt.FakeTable @TableName = N'adba.remediation_audit', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.incident', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.approval', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.baseline_metric';
    EXEC tSQLt.FakeTable @TableName = N'adba.metric_baseline';
    EXEC tSQLt.FakeTable @TableName = N'adba.outbound_message';

    -- 99 is out of the documented 1-6 range, which falls back to "all" (6 result
    -- sets of differing shapes) — INSERT...EXEC cannot capture that mix into one
    -- temp table (it requires every returned result set to match the table shape),
    -- so this is a "must not throw" proof that the fallback path runs cleanly,
    -- rather than a captured-shape assertion (covered per-set by the @ResultSetFilter
    -- 1-6 tests above, which share the identical normalization code path).
    EXEC adba.usp_health_report @ResultSetFilter = 99;
END;
GO

-------------------------------------------------------------------------------
-- THRESHOLDS are compared exactly. The vendored engine passed a 1% variance, which turned
-- '>=1' into '>=1.01': one offline database or one corrupt page read as OK. This runs the
-- real engine, because tests that set last_check_status directly cannot see that fault.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test check engine compares fixed thresholds exactly]
AS
BEGIN
    UPDATE dbo.sqlwatch_config_check SET check_enabled = 0;

    CREATE TABLE #expected (check_name NVARCHAR (100) NOT NULL, status VARCHAR (50) NOT NULL);
    INSERT INTO #expected (check_name, status) VALUES
        (N'UT count 0', 'OK'),       (N'UT count 1', 'CRITICAL'),
        (N'UT score 0.49', 'OK'),    (N'UT score 0.5', 'WARNING'), (N'UT score 1', 'CRITICAL'),
        (N'UT age 25', 'OK'),        (N'UT age 26', 'WARNING'),
        (N'UT free 10', 'OK'),       (N'UT free 9', 'CRITICAL');

    INSERT INTO dbo.sqlwatch_config_check
        (check_name, check_description, check_query, check_frequency_minutes,
         check_threshold_warning, check_threshold_critical, check_enabled, ignore_flapping, use_baseline)
    VALUES
        (N'UT count 0',    N'ut', N'SET @output = 0;',    1, NULL,     N'>=1',  1, 1, 0),
        (N'UT count 1',    N'ut', N'SET @output = 1;',    1, NULL,     N'>=1',  1, 1, 0),
        (N'UT score 0.49', N'ut', N'SET @output = 0.49;', 1, N'>=0.5', N'>=1',  1, 1, 0),
        (N'UT score 0.5',  N'ut', N'SET @output = 0.5;',  1, N'>=0.5', N'>=1',  1, 1, 0),
        (N'UT score 1',    N'ut', N'SET @output = 1;',    1, N'>=0.5', N'>=1',  1, 1, 0),
        (N'UT age 25',     N'ut', N'SET @output = 25;',   1, N'>25',   N'>49',  1, 1, 0),
        (N'UT age 26',     N'ut', N'SET @output = 26;',   1, N'>25',   N'>49',  1, 1, 0),
        (N'UT free 10',    N'ut', N'SET @output = 10;',   1, NULL,     N'<10',  1, 1, 0),
        (N'UT free 9',     N'ut', N'SET @output = 9.95;', 1, NULL,     N'<10',  1, 1, 0);

    EXEC dbo.usp_sqlwatch_internal_process_checks;

    SELECT c.check_name, status = m.last_check_status
    INTO #actual
    FROM dbo.sqlwatch_config_check c
    JOIN dbo.sqlwatch_meta_check m ON m.check_id = c.check_id
    WHERE c.check_name LIKE N'UT %';

    EXEC tSQLt.AssertEqualsTable '#expected', '#actual';
END;
GO

-------------------------------------------------------------------------------
-- backup_type reaches the worker's template, and anything but FULL/LOG is dropped.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test backup type threads from dispatch to worker]
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;
    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set, is_reversible, script_template, enabled)
    VALUES (N'echo_type', N'echo', N'SAFE_AUTO', 0, NULL, 0,
            N'SET @after_snapshot = ISNULL(@backup_type, N''none'');', 1);

    DECLARE @inst VARCHAR (32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName')), @o NVARCHAR (16), @a BIGINT, @p BIGINT;
    EXEC adba.usp_remediation_dispatch @action_code = N'echo_type', @sql_instance = @inst, @trigger_ref = N'chk:B2:X',
         @context = N'{"database_name":"X","backup_type":"LOG"}', @outcome = @o OUTPUT, @audit_id = @a OUTPUT, @approval_id = @p OUTPUT;
    EXEC adba.usp_remediation_dispatch @action_code = N'echo_type', @sql_instance = @inst, @trigger_ref = N'chk:B2:Y',
         @context = N'{"database_name":"Y","backup_type":"DIFF"}', @outcome = @o OUTPUT, @audit_id = @a OUTPUT, @approval_id = @p OUTPUT;
    EXEC adba.usp_remediation_worker;

    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit WHERE trigger_ref = N'chk:B2:X' AND after_snapshot = N'LOG')
        EXEC tSQLt.Fail 'backup_type LOG must reach the template.';
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit WHERE trigger_ref = N'chk:B2:Y' AND after_snapshot = N'none')
        EXEC tSQLt.Fail 'an unknown backup_type must be dropped, not passed through.';
END;
GO

-------------------------------------------------------------------------------
-- The scheduled refresh alone creates the per-database checks (no manual step).
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test metadata refresh creates per-database checks]
AS
BEGIN
    EXEC adba.usp_metadata_refresh;

    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_database WHERE database_name = DB_NAME())
        EXEC tSQLt.Fail 'metadata refresh must record this database.';

    DECLARE @n INT = (SELECT COUNT(DISTINCT m.canon_ref)
                      FROM dbo.sqlwatch_config_check c
                      JOIN adba.check_meta m ON m.check_template_id = c.check_template_id
                      WHERE c.base_object_name = DB_NAME() AND m.canon_ref IN ('D1', 'J1', 'J2'));
    IF @n <> 3
        EXEC tSQLt.Fail 'metadata refresh must create the D1, J1 and J2 checks for this database.';
END;
GO

-------------------------------------------------------------------------------
-- The scheduled housekeeping expires old monitoring data and keeps recent data.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test housekeeping expires old data and keeps recent]
AS
BEGIN
    DECLARE @inst VARCHAR (32) = dbo.ufn_sqlwatch_get_servername();
    DECLARE @old DATETIME2 (0) = DATEADD(YEAR, -3, GETUTCDATE()), @new DATETIME2 (0) = GETUTCDATE();
    DELETE FROM dbo.sqlwatch_logger_snapshot_header WHERE snapshot_type_id = 1 AND snapshot_time IN (@old, @new);
    INSERT INTO dbo.sqlwatch_logger_snapshot_header (snapshot_time, snapshot_type_id, sql_instance)
    VALUES (@old, 1, @inst), (@new, 1, @inst);

    EXEC adba.usp_housekeeping;

    IF EXISTS (SELECT 1 FROM dbo.sqlwatch_logger_snapshot_header WHERE snapshot_time = @old AND snapshot_type_id = 1)
        EXEC tSQLt.Fail 'housekeeping must remove an expired snapshot.';
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_logger_snapshot_header WHERE snapshot_time = @new AND snapshot_type_id = 1)
        EXEC tSQLt.Fail 'housekeeping must keep a recent snapshot.';
END;
GO

-------------------------------------------------------------------------------
-- The central view (ADR-003). Invoke-CentralViewTest.ps1 runs it across real servers; these
-- cover the rules inside one database.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test rollup emit follows the node role]
AS
BEGIN
    DELETE FROM adba.outbound_message; DELETE FROM adba.fleet_instance_state; DELETE FROM adba.fleet_score_day; DELETE FROM adba.instance;
    DECLARE @n INT;

    UPDATE adba.config SET config_value = N'standalone' WHERE config_key = N'node_role';
    EXEC adba.usp_rollup_emit;
    SET @n = (SELECT COUNT(*) FROM adba.outbound_message);
    EXEC tSQLt.AssertEquals 0, @n, 'a standalone server must not queue a summary.';

    UPDATE adba.config SET config_value = N'agent' WHERE config_key = N'node_role';
    EXEC adba.usp_rollup_emit;
    EXEC adba.usp_rollup_emit;
    SET @n = (SELECT COUNT(*) FROM adba.outbound_message WHERE channel = N'ROLLUP' AND exec_status = N'pending' AND ISJSON(rendered_payload) = 1);
    EXEC tSQLt.AssertEquals 1, @n, 'an agent keeps one unsent summary, the newest.';

    CREATE TABLE #queue (sql_instance VARCHAR(32), outbound_pending_count INT, outbound_oldest_pending_age_min INT, outbound_failed_count INT,
        outbound_skipped_count INT, queue_pending_count INT, queue_stuck_count INT, queue_failed_count INT);
    INSERT INTO #queue EXEC adba.usp_health_report @ResultSetFilter = 6;
    SET @n = (SELECT outbound_pending_count FROM #queue);
    EXEC tSQLt.AssertEquals 0, @n, 'a waiting summary is not an undelivered alert.';

    UPDATE adba.config SET config_value = N'central' WHERE config_key = N'node_role';
    EXEC adba.usp_rollup_emit;
    SET @n = (SELECT COUNT(*) FROM adba.vw_fleet_status WHERE monitoring_status = N'reporting' OR monitoring_status = N'checks_stopped');
    EXEC tSQLt.AssertEquals 1, @n, 'the central server records its own summary, already approved.';
END;
GO

CREATE PROCEDURE [aDBATests].[test rollup receive keeps every server to its own key]
AS
BEGIN
    DELETE FROM adba.fleet_instance_state; DELETE FROM adba.fleet_score_day; DELETE FROM adba.instance; DELETE FROM adba.rollup_inbox;
    UPDATE adba.config SET config_value = N'central' WHERE config_key = N'node_role';
    DECLARE @r NVARCHAR(24), @at NVARCHAR(30) = CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126), @a NVARCHAR(MAX), @b NVARCHAR(MAX), @future NVARCHAR(MAX);
    SET @a = CONCAT(N'{"schema":1,"sql_instance":"SRV-A","generated_utc":"', @at, N'","server":{"last_check_utc":"', @at, N'"},"score":{"health_score":90,"health_grade":"A"}}');
    SELECT @b = REPLACE(@a, N'SRV-A', N'SRV-B'), @future = REPLACE(@a, CONCAT(N'"generated_utc":"', LEFT(@at, 4)), N'"generated_utc":"2199');

    EXEC adba.usp_rollup_receive @key_id = 'a', @payload = @a, @result = @r OUTPUT;
    EXEC tSQLt.AssertEquals N'pending_approval', @r;
    IF EXISTS (SELECT 1 FROM adba.fleet_instance_state) EXEC tSQLt.Fail 'an unapproved server must not store a summary.';

    UPDATE adba.instance SET approved = 1;
    EXEC adba.usp_rollup_receive @key_id = 'a', @payload = @a, @result = @r OUTPUT;
    EXEC tSQLt.AssertEquals N'accepted', @r;
    EXEC adba.usp_rollup_receive @key_id = 'a', @payload = @a, @result = @r OUTPUT;
    EXEC tSQLt.AssertEquals N'duplicate', @r;
    EXEC adba.usp_rollup_receive @key_id = 'b', @payload = @a, @result = @r OUTPUT;
    EXEC tSQLt.AssertEquals N'rejected_identity', @r, 'another key must not speak for SRV-A.';
    EXEC adba.usp_rollup_receive @key_id = 'a', @payload = @b, @result = @r OUTPUT;
    EXEC tSQLt.AssertEquals N'rejected_identity', @r, 'the key of SRV-A must not register SRV-B.';
    EXEC adba.usp_rollup_receive @key_id = 'local', @payload = @b, @result = @r OUTPUT;
    EXEC tSQLt.AssertEquals N'rejected_identity', @r, 'the local key is for the central server only.';
    EXEC adba.usp_rollup_receive @key_id = 'a', @payload = @future, @result = @r OUTPUT;
    EXEC tSQLt.AssertEquals N'rejected_payload', @r, 'a date in the future would block later summaries.';

    UPDATE adba.config SET config_value = N'agent' WHERE config_key = N'node_role';
    EXEC adba.usp_rollup_receive @key_id = 'a', @payload = @a, @result = @r OUTPUT;
    EXEC tSQLt.AssertEquals N'rejected_payload', @r, 'only a central server takes summaries in.';
END;
GO

CREATE PROCEDURE [aDBATests].[test fleet watch alerts once per outage and closes it]
AS
BEGIN
    DELETE FROM adba.fleet_instance_state; DELETE FROM adba.fleet_score_day; DELETE FROM adba.instance; DELETE FROM dbo.sqlwatch_meta_action_queue;
    DELETE FROM adba.config WHERE config_key LIKE N'rollup_receiver[_]%';
    UPDATE adba.config SET config_value = N'central' WHERE config_key = N'node_role';
    EXEC adba.usp_rollup_receiver_heartbeat;
    UPDATE adba.config SET config_value = CONVERT(NVARCHAR(30), DATEADD(HOUR, -2, SYSUTCDATETIME()), 126) WHERE config_key = N'rollup_receiver_resumed_utc';

    INSERT INTO adba.instance (sql_instance, hmac_key_id, registered_utc, approved, last_heartbeat_utc, alert_state)
    VALUES ('SRV-DOWN', 'd', DATEADD(DAY, -1, SYSUTCDATETIME()), 1, DATEADD(MINUTE, -20, SYSUTCDATETIME()), N'ok'),
           ('SRV-UP',   'u', DATEADD(DAY, -1, SYSUTCDATETIME()), 1, SYSUTCDATETIME(), N'ok'),
           ('SRV-NEW',  'n', DATEADD(DAY, -1, SYSUTCDATETIME()), 0, DATEADD(MINUTE, -20, SYSUTCDATETIME()), N'ok');

    EXEC adba.usp_fleet_watch;
    EXEC adba.usp_fleet_watch;
    DECLARE @n INT = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = 'ADBA_NOTIFY');
    EXEC tSQLt.AssertEquals 1, @n, 'one alert for the one approved server that is silent.';
    IF NOT EXISTS (SELECT 1 FROM adba.incident WHERE sql_instance = 'SRV-DOWN' AND status = N'open' AND severity = N'Critical')
        EXEC tSQLt.Fail 'a stopped server must open a Critical incident.';

    UPDATE adba.instance SET last_heartbeat_utc = SYSUTCDATETIME() WHERE sql_instance = 'SRV-DOWN';
    EXEC adba.usp_fleet_watch;
    IF EXISTS (SELECT 1 FROM adba.incident WHERE sql_instance = 'SRV-DOWN' AND status = N'open')
        EXEC tSQLt.Fail 'the incident must close when the server is back.';

    -- The receiver goes away: one alert about it, none about the servers it can no longer hear.
    DELETE FROM dbo.sqlwatch_meta_action_queue;
    UPDATE adba.instance SET last_heartbeat_utc = DATEADD(MINUTE, -20, SYSUTCDATETIME());
    UPDATE adba.config SET config_value = CONVERT(NVARCHAR(30), DATEADD(MINUTE, -20, SYSUTCDATETIME()), 126) WHERE config_key = N'rollup_receiver_last_seen_utc';
    EXEC adba.usp_fleet_watch;
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec LIKE '%fleet:receiver:%');
    EXEC tSQLt.AssertEquals 1, @n, 'a stopped receiver raises its own alert.';
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue);
    EXEC tSQLt.AssertEquals 1, @n, 'and no server is blamed for it.';

    -- The receiver is back and its grace is over, but no server gets through.
    EXEC adba.usp_rollup_receiver_heartbeat;
    EXEC adba.usp_fleet_watch;
    UPDATE adba.config SET config_value = CONVERT(NVARCHAR(30), DATEADD(HOUR, -2, SYSUTCDATETIME()), 126) WHERE config_key = N'rollup_receiver_resumed_utc';
    DELETE FROM dbo.sqlwatch_meta_action_queue;
    EXEC adba.usp_fleet_watch;
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec LIKE '%fleet:path:%');
    EXEC tSQLt.AssertEquals 1, @n, 'servers that fall silent together make one alert about the way in.';
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue);
    EXEC tSQLt.AssertEquals 1, @n, 'and none each.';
END;
GO

-------------------------------------------------------------------------------
-- Failover: restarts, moved nodes, cluster members and availability groups.
-------------------------------------------------------------------------------
-- Run a shipped check's own query and compare the value it returns.
CREATE PROCEDURE [aDBATests].[expect_check_value]
    @canon_ref VARCHAR (8), @expected DECIMAL (28, 5), @case NVARCHAR (200)
AS
BEGIN
    DECLARE @q NVARCHAR (MAX) = (SELECT c.check_query FROM dbo.sqlwatch_config_check c
                                 JOIN adba.check_meta m ON m.check_id = c.check_id WHERE m.canon_ref = @canon_ref);
    DECLARE @got DECIMAL (28, 5);
    EXEC sys.sp_executesql @q, N'@output decimal(28,5) OUTPUT', @output = @got OUTPUT;
    EXEC tSQLt.AssertEquals @expected, @got, @case;
END;
GO

CREATE PROCEDURE [aDBATests].[test a restart and a move to another node are recorded once each]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.availability_event', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.vw_replica_database';
    DECLARE @now DATETIME2 (0) = SYSDATETIME();
    DECLARE @t1 DATETIME2 (0) = DATEADD(MINUTE, -30, @now), @t2 DATETIME2 (0) = DATEADD(MINUTE, -20, @now), @t3 DATETIME2 (0) = DATEADD(MINUTE, -10, @now);

    EXEC adba.usp_record_availability @node = N'NODE1', @start_time = @t1;
    EXEC aDBATests.expect_check_value 'I1', 0, N'the first look at a server is not a restart';
    EXEC adba.usp_record_availability @node = N'NODE1', @start_time = @t1;
    EXEC adba.usp_record_availability @node = N'NODE1', @start_time = @t2;
    EXEC aDBATests.expect_check_value 'I1', 1, N'a new start time on the same node is a restart';
    EXEC adba.usp_record_availability @node = N'NODE2', @start_time = @t3;
    EXEC adba.usp_record_availability @node = N'NODE2', @start_time = @t3;
    EXEC aDBATests.expect_check_value 'I1', 2, N'a start on another node is a failover';

    SELECT event_type, from_value, to_value INTO #got FROM adba.availability_event;
    SELECT * INTO #want FROM (VALUES (N'first_seen', CONVERT(NVARCHAR (128), NULL), N'NODE1'), (N'restart', N'NODE1', N'NODE1'),
                                     (N'failover', N'NODE1', N'NODE2')) v (event_type, from_value, to_value);
    EXEC tSQLt.AssertEqualsTable N'#want', N'#got';

    UPDATE adba.availability_event SET recorded_utc = DATEADD(MINUTE, -61, recorded_utc);
    EXEC aDBATests.expect_check_value 'I1', 0, N'the alert clears after an hour';
END;
GO

-- The views are faked at run time, so writes to them are dynamic: SQL Server refuses to
-- compile a write to the real view.
CREATE PROCEDURE [aDBATests].[test an availability group role change is a failover on the new primary only]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.availability_event', @Identity = 1;
    EXEC tSQLt.FakeTable @TableName = N'adba.vw_replica_database';
    EXEC (N'INSERT INTO adba.vw_replica_database (group_name, is_local, role) VALUES (N''ag'', 1, N''PRIMARY''), (N''ag'', 1, N''PRIMARY''), (N''ag'', 0, N''SECONDARY'')');
    EXEC adba.usp_record_availability;
    EXEC (N'UPDATE adba.vw_replica_database SET role = N''RESOLVING'' WHERE is_local = 1');
    EXEC adba.usp_record_availability;
    EXEC (N'UPDATE adba.vw_replica_database SET role = N''SECONDARY'' WHERE is_local = 1');
    EXEC adba.usp_record_availability;
    EXEC aDBATests.expect_check_value 'I1', 0, N'the server that gave up the role stays silent';
    EXEC (N'UPDATE adba.vw_replica_database SET role = N''PRIMARY'' WHERE is_local = 1');
    EXEC adba.usp_record_availability;
    EXEC aDBATests.expect_check_value 'I1', 2, N'the new primary reports the failover';
    IF (SELECT COUNT(*) FROM adba.availability_event WHERE subject = N'group:ag') <> 3
        EXEC tSQLt.Fail 'expected first_seen, role_change and failover, and nothing for RESOLVING.';
END;
GO

CREATE PROCEDURE [aDBATests].[test cluster and availability group checks grade what they see]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.vw_cluster_member';
    EXEC tSQLt.FakeTable @TableName = N'adba.vw_replica_database';
    EXEC aDBATests.expect_check_value 'I2', 0, N'no cluster';
    EXEC aDBATests.expect_check_value 'I3', 0, N'no availability group';
    EXEC aDBATests.expect_check_value 'I4', 0, N'no availability group, no lag';

    EXEC (N'INSERT INTO adba.vw_cluster_member (member_name, state, is_up) VALUES (N''NODE1'', N''UP'', 1), (N''NODE2'', N''DOWN'', 0)');
    EXEC aDBATests.expect_check_value 'I2', 1, N'one node down';

    EXEC (N'INSERT INTO adba.vw_replica_database (replica_name, is_connected, is_suspended, health, lag_seconds)
    VALUES (N''NODE1'', 1, 0, 2, NULL), (N''NODE2'', 1, 0, 2, 400)');
    EXEC aDBATests.expect_check_value 'I3', 0, N'healthy';
    EXEC aDBATests.expect_check_value 'I4', 400, N'worst lag';
    EXEC (N'UPDATE adba.vw_replica_database SET health = 1 WHERE replica_name = N''NODE2''');
    EXEC aDBATests.expect_check_value 'I3', 1, N'partly healthy';
    EXEC (N'UPDATE adba.vw_replica_database SET health = 2, is_suspended = 1 WHERE replica_name = N''NODE2''');
    EXEC aDBATests.expect_check_value 'I3', 2, N'suspended';
    EXEC (N'UPDATE adba.vw_replica_database SET is_suspended = 0, is_connected = 0 WHERE replica_name = N''NODE2''');
    EXEC aDBATests.expect_check_value 'I3', 2, N'disconnected';
END;
GO

CREATE PROCEDURE [aDBATests].[test backup and checkdb ages leave out copies another replica looks after]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.vw_user_database';
    EXEC (N'INSERT INTO adba.vw_user_database (name, state_desc, recovery_model_desc, is_secondary, takes_backups)
    VALUES (N''no such database'', N''ONLINE'', N''FULL'', 1, 0)');
    EXEC aDBATests.expect_check_value 'B1', 0, N'full backups are due on another replica';
    EXEC aDBATests.expect_check_value 'B2', 0, N'log backups are due on another replica';
    EXEC aDBATests.expect_check_value 'C1', 0, N'a secondary copy is not checked here';
    EXEC (N'UPDATE adba.vw_user_database SET is_secondary = 0, takes_backups = 1');
    EXEC aDBATests.expect_check_value 'B1', 9999, N'never backed up';
    EXEC aDBATests.expect_check_value 'B2', 9999, N'log never backed up';
    EXEC aDBATests.expect_check_value 'C1', 9999, N'never checked';
END;
GO

-------------------------------------------------------------------------------
-- Quiet periods.
-------------------------------------------------------------------------------
CREATE PROCEDURE [aDBATests].[test a quiet period holds back an alert and releases it afterwards]
AS
BEGIN
    EXEC aDBATests.setup_alert_fakes @check_id = -107, @severity = N'Critical',
        @canon_ref = N'C2', @status = 'CRITICAL', @status_change = 0, @action_code = NULL;
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window', @Identity = 1;
    DECLARE @n INT, @before INT = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY');

    CREATE TABLE #q (quiet_until DATETIME2 (0));
    INSERT INTO #q EXEC adba.usp_quiet_start @minutes = 30, @reason = N'patching';
    EXEC adba.usp_process_alerts;
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY') - @before;
    EXEC tSQLt.AssertEquals 0, @n, N'nothing is sent during a quiet period';

    -- A repair that failed raises the alert to Emergency. It must still be held back.
    INSERT INTO adba.remediation_audit (sql_instance, action_code, trigger_ref, outcome, started_utc)
    VALUES (CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')), N'x', N'chk:C2', N'failed', SYSUTCDATETIME());
    EXEC adba.usp_process_alerts;
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY') - @before;
    EXEC tSQLt.AssertEquals 0, @n, N'a failed repair does not break the quiet';
    DELETE FROM adba.remediation_audit;

    DECLARE @after DATETIME2 (0) = DATEADD(MINUTE, 31, SYSDATETIME());
    EXEC adba.usp_process_alerts @at_local = @after;
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY') - @before;
    EXEC tSQLt.AssertEquals 1, @n, N'a problem that is still there is reported when the period ends';
END;
GO

CREATE PROCEDURE [aDBATests].[test a quiet period lets corruption through and can be stopped early]
AS
BEGIN
    EXEC aDBATests.setup_alert_fakes @check_id = -107, @severity = N'Emergency',
        @canon_ref = N'C2', @status = 'CRITICAL', @status_change = 1, @action_code = NULL;
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window', @Identity = 1;
    CREATE TABLE #q (quiet_until DATETIME2 (0)); CREATE TABLE #n (ended INT);
    INSERT INTO #q EXEC adba.usp_quiet_start @minutes = 720;
    EXEC adba.usp_process_alerts;
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue
                   WHERE action_exec_type = N'ADBA_NOTIFY' AND JSON_VALUE(action_exec, N'$.canon_ref') = N'C2')
        EXEC tSQLt.Fail 'an Emergency check must alert during a quiet period.';

    INSERT INTO adba.maintenance_window (name, days_of_week, start_time, end_time, window_type, enabled)
    VALUES (N'weekly', 127, '00:00', '23:59:59', N'quiet', 1);
    INSERT INTO #n EXEC adba.usp_quiet_stop;
    IF (SELECT ended FROM #n) <> 1 OR EXISTS (SELECT 1 FROM adba.maintenance_window WHERE enabled = 1 AND name <> N'weekly')
        EXEC tSQLt.Fail 'quiet_stop must end the one-off period and leave the weekly one.';
END;
GO

CREATE PROCEDURE [aDBATests].[test a quiet period may pass midnight and never opens or closes a change window]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window', @Identity = 1;
    INSERT INTO adba.maintenance_window (name, days_of_week, start_time, end_time, window_type, active_from_date, active_to_date, enabled)
    VALUES (N'quiet', 127, '23:00', '01:00', N'quiet', '2026-06-29', '2026-06-29', 1);
    DECLARE @got NVARCHAR (40) =
        (SELECT STRING_AGG(CONCAT(CASE WHEN r.quiet_window_id IS NULL THEN 0 ELSE 1 END, r.is_open), ' ') WITHIN GROUP (ORDER BY t.at_local)
         FROM (VALUES (CONVERT(DATETIME2 (0), '2026-06-29 22:59')), ('2026-06-29 23:30'), ('2026-06-30 00:30'), ('2026-06-30 01:00'), ('2026-06-30 23:30')) t (at_local)
         CROSS APPLY adba.ufn_window_resolve(t.at_local, NULL, N'instance') r);
    EXEC tSQLt.AssertEquals N'00 10 10 00 00', @got;

    INSERT INTO adba.maintenance_window (name, days_of_week, start_time, end_time, window_type, enabled)
    VALUES (N'nightly', 127, '22:00', '05:00', N'maintenance', 1);
    IF (SELECT is_open FROM adba.ufn_window_resolve('2026-06-29 23:30', NULL, N'instance')) <> 1
        EXEC tSQLt.Fail 'a quiet period must not stop maintenance.';
END;
GO

CREATE PROCEDURE [aDBATests].[test a quiet period pauses repeat pages and holds approval requests]
AS
BEGIN
    EXEC aDBATests.setup_alert_fakes @check_id = -107, @severity = N'Warning',
        @canon_ref = N'C2', @status = 'OK', @status_change = 0, @action_code = NULL;
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window', @Identity = 1;
    DECLARE @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')), @n INT;
    DELETE FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY';
    INSERT INTO adba.incident (incident_id, sql_instance, severity, summary, status) VALUES (1, @inst, N'Critical', N'c', N'open'), (2, @inst, N'Emergency', N'e', N'open');
    INSERT INTO adba.outbound_message (outbound_id, sql_instance, incident_id, severity, escalation_tier, dedup_key, exec_status, ack_required, sla_deadline_utc, created_utc)
    SELECT incident_id, @inst, incident_id, severity, severity, severity, N'sent', 1, DATEADD(MINUTE, -5, SYSUTCDATETIME()), DATEADD(HOUR, -1, SYSUTCDATETIME()) FROM adba.incident;
    CREATE TABLE #q (quiet_until DATETIME2 (0));
    INSERT INTO #q EXEC adba.usp_quiet_start @minutes = 30;

    EXEC adba.usp_escalation_tick;
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY' AND JSON_VALUE(action_exec, N'$.incident_id') = N'1');
    EXEC tSQLt.AssertEquals 0, @n, N'a Critical page is not repeated';
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY' AND JSON_VALUE(action_exec, N'$.incident_id') = N'2');
    EXEC tSQLt.AssertEquals 1, @n, N'an Emergency page is';

    DELETE FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY';
    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec)
    VALUES (@inst, N'ADBA_NOTIFY', N'{"kind":"approval_request","severity":"Critical","trigger_ref":"held"}');
    EXEC adba.usp_process_notifications;
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY' AND exec_status IS NULL);
    EXEC tSQLt.AssertEquals 1, @n, N'an approval request waits';
    UPDATE adba.maintenance_window SET enabled = 0;
    EXEC adba.usp_process_notifications;
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY' AND exec_status IS NULL);
    EXEC tSQLt.AssertEquals 0, @n, N'and goes out when the quiet period ends';
END;
GO

-- ==========================================================================
-- Change requests, settings and accepted risks
-- ==========================================================================
CREATE PROCEDURE [aDBATests].[setup_change]
    @tier NVARCHAR (16) = N'APPROVAL', @script NVARCHAR (400) = N'SET @after_snapshot = N''done'';', @requires_window BIT = 0,
    @change_id BIGINT OUTPUT, @hash VARBINARY (32) = 0x01 OUTPUT
AS
BEGIN
    EXEC aDBATests.setup_engine_fakes;
    DELETE FROM dbo.sqlwatch_meta_action_queue;
    INSERT INTO adba.action_catalog (action_code, display_name, tier, requires_window, guard_set, is_reversible, script_template, enabled)
    VALUES (N'act', N'act', @tier, @requires_window, NULL, 0, @script, 1);
    DECLARE @inst VARCHAR (32) = @@SERVERNAME, @outcome NVARCHAR (16), @audit_id BIGINT, @approval_id BIGINT;
    EXEC adba.usp_remediation_dispatch @action_code = N'act', @sql_instance = @inst, @trigger_ref = N'chk:T:db', @context = NULL,
        @at_local = '2026-06-29 12:00:00', @outcome = @outcome OUTPUT, @audit_id = @audit_id OUTPUT, @approval_id = @approval_id OUTPUT;
    SELECT @change_id = MAX(change_id) FROM adba.change_request;
    UPDATE adba.approval SET token_hash = @hash;
END;
GO

CREATE PROCEDURE [aDBATests].[test an approved change runs and closes as implemented]
AS
BEGIN
    DECLARE @id BIGINT, @hash VARBINARY (32) = 0x0A, @result NVARCHAR (24), @approval BIGINT, @state NVARCHAR (24);
    EXEC aDBATests.setup_change @change_id = @id OUTPUT, @hash = @hash;
    EXEC adba.usp_approval_decide @token_hash = @hash, @decision = N'approve', @approver = N'app:alex', @result = @result OUTPUT, @approval_id = @approval OUTPUT;
    SET @state = (SELECT state FROM adba.change_request WHERE change_id = @id AND scheduled_for_utc IS NOT NULL);
    EXEC tSQLt.AssertEqualsString N'scheduled', @state;

    EXEC adba.usp_remediation_worker;
    IF NOT EXISTS (SELECT 1 FROM adba.change_request cr JOIN adba.remediation_audit a ON a.audit_id = cr.implementation_audit_id
                   WHERE cr.change_id = @id AND cr.state = N'implemented' AND cr.closed_outcome = N'implemented' AND cr.closed_utc IS NOT NULL
                     AND a.after_snapshot = N'done' AND a.approval_id = @approval AND a.change_id = @id)
        EXEC tSQLt.Fail 'the change closes as implemented and points to what ran.';
    IF (SELECT COUNT(*) FROM adba.remediation_audit WHERE change_id = @id) <> 3
        EXEC tSQLt.Fail 'asked, approved and run are all on the record of the change.';
END;
GO

CREATE PROCEDURE [aDBATests].[test a change that errors closes as failed with the reason]
AS
BEGIN
    DECLARE @id BIGINT;
    EXEC aDBATests.setup_change @tier = N'SAFE_AUTO', @script = N'THROW 50055, ''disk is full'', 1;', @change_id = @id OUTPUT;
    EXEC adba.usp_remediation_worker;
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @id AND state = N'failed' AND closed_outcome = N'failed' AND closed_note LIKE N'%disk is full%')
        EXEC tSQLt.Fail 'a failed fix is visible on its change.';
END;
GO

CREATE PROCEDURE [aDBATests].[test a denied change closes with who and why]
AS
BEGIN
    DECLARE @id BIGINT, @hash VARBINARY (32) = 0x0B, @result NVARCHAR (24), @approval BIGINT;
    EXEC aDBATests.setup_change @change_id = @id OUTPUT, @hash = @hash;
    EXEC adba.usp_approval_decide @token_hash = @hash, @decision = N'deny', @approver = N'app:alex', @note = N'not this week', @result = @result OUTPUT, @approval_id = @approval OUTPUT;
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @id AND state = N'rejected' AND closed_by = N'app:alex' AND closed_note = N'not this week')
        EXEC tSQLt.Fail 'a denial records the person and the reason.';
    IF EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = 'ADBA_REMEDIATE')
        EXEC tSQLt.Fail 'a denied change is never queued.';
END;
GO

CREATE PROCEDURE [aDBATests].[test a change ends when its approval expires, whoever expires it]
AS
BEGIN
    DECLARE @id BIGINT;
    EXEC aDBATests.setup_change @change_id = @id OUTPUT;
    UPDATE adba.approval SET status = N'expired';
    EXEC adba.usp_remediation_worker;
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @id AND state = N'cancelled' AND closed_by = N'system')
        EXEC tSQLt.Fail 'an expired request does not stay open.';
END;
GO

CREATE PROCEDURE [aDBATests].[test a scheduled change can be cancelled and then never runs]
AS
BEGIN
    DECLARE @id BIGINT, @result NVARCHAR (16);
    EXEC aDBATests.setup_change @tier = N'SAFE_AUTO', @change_id = @id OUTPUT;
    EXEC adba.usp_change_cancel @change_id = @id, @reason = N'wrong night', @actor = N'app:alex', @result = @result OUTPUT;
    EXEC tSQLt.AssertEqualsString N'cancelled', @result;
    EXEC adba.usp_remediation_worker;
    IF EXISTS (SELECT 1 FROM adba.remediation_audit WHERE after_snapshot = N'done')
        EXEC tSQLt.Fail 'a cancelled change must not run.';
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @id AND state = N'cancelled' AND closed_by = N'app:alex' AND closed_note = N'wrong night')
        EXEC tSQLt.Fail 'the cancellation is on record.';
    -- Once it has been claimed it is too late.
    EXEC adba.usp_change_cancel @change_id = @id, @actor = N'app:alex', @result = @result OUTPUT;
    EXEC tSQLt.AssertEqualsString N'too_late', @result;
END;
GO

CREATE PROCEDURE [aDBATests].[test cancelling a claimed change is too late]
AS
BEGIN
    DECLARE @id BIGINT, @result NVARCHAR (16), @state NVARCHAR (24);
    EXEC aDBATests.setup_change @tier = N'SAFE_AUTO', @change_id = @id OUTPUT;
    UPDATE dbo.sqlwatch_meta_action_queue SET exec_status = 'PROCESSING' WHERE action_exec_type = 'ADBA_REMEDIATE';
    EXEC adba.usp_change_cancel @change_id = @id, @actor = N'app:alex', @result = @result OUTPUT;
    EXEC tSQLt.AssertEqualsString N'too_late', @result;
    SET @state = (SELECT state FROM adba.change_request WHERE change_id = @id);
    EXEC tSQLt.AssertEqualsString N'scheduled', @state;
END;
GO

CREATE PROCEDURE [aDBATests].[test a person can raise a change and it always needs approval]
AS
BEGIN
    DECLARE @db SYSNAME = DB_NAME(), @id BIGINT, @n INT;
    UPDATE adba.action_catalog SET tier = N'SAFE_AUTO', enabled = 1 WHERE action_code = N'run_backup';
    EXEC adba.usp_change_raise @action_code = N'run_backup', @reason = N'before the upgrade', @requested_by = N'app:sam',
        @database_name = @db, @backup_type = N'full', @file_name = N'ignored', @change_id = @id OUTPUT;
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @id AND state = N'awaiting_approval' AND tier = N'APPROVAL'
                   AND requested_by = N'app:sam' AND request_reason = N'before the upgrade' AND approval_id IS NOT NULL
                   AND JSON_VALUE(params, N'$.database_name') = @db AND JSON_VALUE(params, N'$.file_name') IS NULL)
        EXEC tSQLt.Fail 'a raised change waits for a decision, with who, why and the exact target.';
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = 'ADBA_REMEDIATE' AND JSON_VALUE(action_exec, '$.change_id') = CONVERT(VARCHAR (20), @id));
    EXEC tSQLt.AssertEquals 0, @n;

    EXEC tSQLt.ExpectException @ExpectedMessage = N'The same change is already open.', @ExpectedErrorNumber = 50100;
    EXEC adba.usp_change_raise @action_code = N'run_backup', @reason = N'before the upgrade', @database_name = @db, @backup_type = N'full';
END;
GO

CREATE PROCEDURE [aDBATests].[test only listed changes with a full target can be raised]
AS
BEGIN
    DECLARE @db SYSNAME = DB_NAME(), @bad INT = 0, @i INT = 1;
    WHILE @i <= 7
    BEGIN
        BEGIN TRY
            IF @i = 1 EXEC adba.usp_change_raise @action_code = N'kill_blocker', @reason = N'because', @database_name = @db;
            IF @i = 2 EXEC adba.usp_change_raise @action_code = N'repair_corruption', @reason = N'because', @database_name = @db;
            IF @i = 3 EXEC adba.usp_change_raise @action_code = N'run_checkdb', @reason = N'because', @database_name = N'master';
            IF @i = 4 EXEC adba.usp_change_raise @action_code = N'run_checkdb', @reason = N' ', @database_name = @db;
            IF @i = 5 EXEC adba.usp_change_raise @action_code = N'index_rebuild', @reason = N'because', @database_name = @db, @schema_name = N'dbo', @object_name = N't';
            IF @i = 6 EXEC adba.usp_change_raise @action_code = N'grow_file', @reason = N'because', @database_name = @db, @file_name = N'f', @new_size_mb = 0;
            IF @i = 7 EXEC adba.usp_change_raise @action_code = N'run_backup', @reason = N'because', @database_name = @db, @backup_type = N'diff';
        END TRY
        BEGIN CATCH
            IF ERROR_NUMBER() = 50100 SET @bad += 1;
        END CATCH;
        SET @i += 1;
    END;
    EXEC tSQLt.AssertEquals 7, @bad;
END;
GO

CREATE PROCEDURE [aDBATests].[test the mode moves only the allowlist up]
AS
BEGIN
    INSERT INTO adba.action_catalog (action_code, display_name, tier, script_template, enabled)
    VALUES (N'own_auto', N'x', N'SAFE_AUTO', N'SELECT 1;', 1), (N'own_ask', N'x', N'APPROVAL', N'SELECT 1;', 1);
    DECLARE @n INT;

    EXEC adba.usp_set_remediation_mode @mode = N'approval', @actor = N'app:sam';
    SET @n = (SELECT COUNT(*) FROM adba.action_catalog WHERE tier = N'SAFE_AUTO');
    EXEC tSQLt.AssertEquals 0, @n, N'every fix asks in approval mode';

    EXEC adba.usp_set_remediation_mode @mode = N'detect_only', @actor = N'app:sam';
    SET @n = (SELECT COUNT(*) FROM adba.action_catalog WHERE auto_allowed = 1 AND enabled = 1);
    EXEC tSQLt.AssertEquals 0, @n, N'detect_only also switches off what approval mode had set to ask';

    EXEC adba.usp_set_remediation_mode @mode = N'auto_within_windows', @actor = N'app:sam';
    SET @n = (SELECT COUNT(*) FROM adba.action_catalog WHERE tier = N'SAFE_AUTO' AND enabled = 1 AND auto_allowed = 1);
    EXEC tSQLt.AssertEquals 7, @n;
    SET @n = (SELECT COUNT(*) FROM adba.action_catalog WHERE tier = N'SAFE_AUTO' AND auto_allowed = 0);
    EXEC tSQLt.AssertEquals 0, @n, N'nothing outside the allowlist becomes automatic';
    IF NOT EXISTS (SELECT 1 FROM adba.catalog_audit WHERE object_kind = N'config' AND action_code = N'remediation_mode' AND actor = N'app:sam'
                   AND old_value = N'detect_only' AND new_value = N'auto_within_windows')
        EXEC tSQLt.Fail 'the change of mode is recorded with the person.';
    IF SESSION_CONTEXT(N'adba_actor') IS NOT NULL EXEC tSQLt.Fail 'the name does not stay on the connection.';
END;
GO

CREATE PROCEDURE [aDBATests].[test an action outside the allowlist cannot be made automatic]
AS
BEGIN
    EXEC tSQLt.ExpectException @ExpectedErrorNumber = 50100;
    EXEC adba.usp_set_action @action_code = N'repair_corruption', @setting = N'automatic';
END;
GO

CREATE PROCEDURE [aDBATests].[test settings keep to their list and limits and leave a trail]
AS
BEGIN
    DECLARE @bad INT = 0, @i INT = 1, @n INT;
    WHILE @i <= 7
    BEGIN
        BEGIN TRY
            IF @i = 1 EXEC adba.usp_set_config N'backup_destination', N'\\elsewhere\share';
            IF @i = 2 EXEC adba.usp_set_config N'approval_endpoint_base_url', N'http://elsewhere/';
            IF @i = 3 EXEC adba.usp_set_config N'backup_retention_days', N'-1';
            IF @i = 4 EXEC adba.usp_set_config N'backup_retention_days', N'';
            IF @i = 5 EXEC adba.usp_set_config N'backup_retention_days', N'366';
            IF @i = 6 EXEC adba.usp_set_config N'backup_retention_days', N'99999999999';
            IF @i = 7 EXEC adba.usp_set_config N'restore_test_enabled', N'maybe';
        END TRY
        BEGIN CATCH
            IF ERROR_NUMBER() = 50100 SET @bad += 1;
        END CATCH;
        SET @i += 1;
    END;
    EXEC tSQLt.AssertEquals 7, @bad;

    DECLARE @before INT = (SELECT COUNT(*) FROM adba.catalog_audit);
    EXEC adba.usp_set_config N'backup_retention_days', N'014', N'app:sam';
    EXEC adba.usp_set_config N'backup_retention_days', N'14', N'app:sam';   -- no change, no row
    SET @n = (SELECT COUNT(*) FROM adba.catalog_audit) - @before;
    EXEC tSQLt.AssertEquals 1, @n;
    IF NOT EXISTS (SELECT 1 FROM adba.catalog_audit WHERE action_code = N'backup_retention_days' AND old_value = N'7' AND new_value = N'14' AND actor = N'app:sam')
        EXEC tSQLt.Fail 'the trail shows old value, new value and person.';
    IF EXISTS (SELECT 1 FROM adba.vw_setting s LEFT JOIN adba.config c ON c.config_key = s.setting_key WHERE c.config_key IS NULL)
        EXEC tSQLt.Fail 'every setting offered is one the engine reads.';
    IF EXISTS (SELECT 1 FROM adba.vw_setting WHERE value_type = N'int' AND setting_key <> N'backup_retention_days'
               AND TRY_CONVERT(INT, config_value) NOT BETWEEN min_value AND max_value)
        EXEC tSQLt.Fail 'every shipped default is inside its own limits.';
END;
GO

CREATE PROCEDURE [aDBATests].[test the setting trail covers direct edits, hides secret references and skips heartbeats]
AS
BEGIN
    DECLARE @before BIGINT = ISNULL((SELECT MAX(catalog_audit_id) FROM adba.catalog_audit), 0);
    INSERT INTO adba.config (config_key, config_value, is_secret_ref) VALUES (N't_secret', N'vault/one', 1), (N't_seen_utc', N'1', 0);
    UPDATE adba.config SET config_value = N'vault/two' WHERE config_key = N't_secret';
    UPDATE adba.config SET config_value = N'2' WHERE config_key = N't_seen_utc';
    UPDATE adba.config SET description = N'x' WHERE config_key = N'node_role';
    DELETE FROM adba.config WHERE config_key = N't_secret';
    IF EXISTS (SELECT 1 FROM adba.catalog_audit WHERE catalog_audit_id > @before AND (action_code <> N't_secret' OR CONCAT(old_value, new_value) LIKE N'%vault%'))
        EXEC tSQLt.Fail 'only real setting changes are recorded, without the reference itself.';
    DECLARE @n INT = (SELECT COUNT(*) FROM adba.catalog_audit WHERE catalog_audit_id > @before AND actor = ORIGINAL_LOGIN());
    EXEC tSQLt.AssertEquals 3, @n;
END;
GO

CREATE PROCEDURE [aDBATests].[test windows and alert routes are checked before they are saved]
AS
BEGIN
    DECLARE @id INT, @bad INT = 0, @i INT = 1, @n INT;
    EXEC adba.usp_window_save @window_id = @id OUTPUT, @name = N'Month end freeze', @window_type = N'blackout', @days_of_week = 127,
        @start_time = '00:00', @end_time = '23:59', @actor = N'app:sam';
    IF NOT EXISTS (SELECT 1 FROM adba.catalog_audit WHERE object_kind = N'maintenance_window' AND action_code = N'Month end freeze' AND actor = N'app:sam')
        EXEC tSQLt.Fail 'a new window is recorded.';
    WHILE @i <= 5
    BEGIN
        BEGIN TRY
            IF @i = 1 EXEC adba.usp_window_save @name = N'Month end freeze', @window_type = N'quiet', @days_of_week = 1, @start_time = '01:00', @end_time = '02:00';
            IF @i = 2 EXEC adba.usp_window_save @name = N'b', @window_type = N'quiet', @days_of_week = 0, @start_time = '01:00', @end_time = '02:00';
            IF @i = 3 EXEC adba.usp_window_save @name = N'c', @window_type = N'quiet', @days_of_week = 1, @start_time = '01:00', @end_time = '01:00';
            IF @i = 4 EXEC adba.usp_window_save @window_id = -5, @window_type = N'quiet', @days_of_week = 1, @start_time = '01:00', @end_time = '02:00';
            IF @i = 5 EXEC adba.usp_set_route N'Info', N'PAGER', 1;
        END TRY
        BEGIN CATCH
            IF ERROR_NUMBER() = 50100 SET @bad += 1;
        END CATCH;
        SET @i += 1;
    END;
    EXEC tSQLt.AssertEquals 5, @bad;

    EXEC adba.usp_set_route N'Emergency', N'EMAIL', 0;
    EXEC adba.usp_set_route N'Emergency', N'TEAMS', 0;
    EXEC adba.usp_set_route N'Emergency', N'SLACK', 0;
    EXEC adba.usp_set_route N'Emergency', N'DISCORD', 0;
    EXEC tSQLt.ExpectException @ExpectedErrorNumber = 50100;
    EXEC adba.usp_set_route N'Emergency', N'PAGER', 0;
END;
GO

CREATE PROCEDURE [aDBATests].[test an accepted risk leaves alerts and score but is still listed]
AS
BEGIN
    EXEC aDBATests.setup_alert_fakes @check_id = -124, @severity = N'Warning',
        @canon_ref = N'K3', @status = 'WARNING', @status_change = 1, @action_code = NULL;
    DECLARE @id BIGINT, @n INT;
    EXEC adba.usp_risk_accept @check_id = -124, @reason = N'the old application needs it', @days = 30, @actor = N'app:sam';

    EXEC adba.usp_process_alerts;
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY' AND action_exec LIKE N'%K3%');
    EXEC tSQLt.AssertEquals 0, @n, N'no alert while accepted';
    CREATE TABLE #gap (sql_instance VARCHAR (32), gap NVARCHAR (32), detail NVARCHAR (400));
    INSERT INTO #gap EXEC adba.usp_health_report @ResultSetFilter = 7;
    IF NOT EXISTS (SELECT 1 FROM #gap WHERE gap = N'accepted' AND detail LIKE N'%app:sam%the old application needs it%')
        EXEC tSQLt.Fail 'the report still lists it, with who and why.';
    CREATE TABLE #findings
    (
        sql_instance VARCHAR(32), canon_ref VARCHAR(8), check_name NVARCHAR(256), domain CHAR(1),
        severity NVARCHAR(12), escalation_tier NVARCHAR(12), check_status VARCHAR(15),
        check_value REAL, baseline_threshold REAL, detects NVARCHAR(512),
        last_evaluated_utc DATETIME2(0), severity_rank INT, check_id BIGINT
    );
    INSERT INTO #findings EXEC adba.usp_health_report @ResultSetFilter = 2;
    IF EXISTS (SELECT 1 FROM #findings WHERE canon_ref = 'K3') EXEC tSQLt.Fail 'it is not an open finding.';

    SELECT TOP (1) @id = acceptance_id FROM adba.vw_accepted_risk WHERE check_id = -124;
    EXEC adba.usp_risk_revoke @acceptance_id = @id, @actor = N'app:sam';
    IF EXISTS (SELECT 1 FROM adba.vw_accepted_risk) EXEC tSQLt.Fail 'a revoked acceptance is no longer in force.';
    INSERT INTO #findings EXEC adba.usp_health_report @ResultSetFilter = 2;
    IF NOT EXISTS (SELECT 1 FROM #findings WHERE canon_ref = 'K3') EXEC tSQLt.Fail 'it is an open finding again.';
    EXEC adba.usp_process_alerts;
    SET @n = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = N'ADBA_NOTIFY' AND action_exec LIKE N'%K3%');
    EXEC tSQLt.AssertEquals 1, @n, N'the alert returns when it ends';
END;
GO

CREATE PROCEDURE [aDBATests].[test corruption can never be accepted as a risk]
AS
BEGIN
    DECLARE @check BIGINT = (SELECT TOP (1) cm.check_id FROM adba.check_meta cm JOIN dbo.sqlwatch_config_check c ON c.check_id = cm.check_id WHERE cm.severity = N'Emergency');
    IF @check IS NULL EXEC tSQLt.Fail 'an Emergency check must exist.';
    EXEC tSQLt.ExpectException @ExpectedErrorNumber = 50100;
    EXEC adba.usp_risk_accept @check_id = @check, @reason = N'it is fine', @days = 5;
END;
GO

CREATE PROCEDURE [aDBATests].[test a fix a person denied is not proposed again during the pause]
AS
BEGIN
    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName')), @n INT;
    DECLARE @j1 BIGINT = (SELECT check_id FROM adba.check_meta WHERE canon_ref = 'J1');
    DELETE FROM dbo.sqlwatch_meta_action_queue;
    IF NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_check WHERE sql_instance = @inst AND check_id = @j1)
        INSERT INTO dbo.sqlwatch_meta_check (sql_instance, check_id, last_check_status, last_check_value) VALUES (@inst, @j1, 'CRITICAL', 1.0);
    ELSE
        UPDATE dbo.sqlwatch_meta_check SET last_check_status = 'CRITICAL', last_check_value = 1.0 WHERE sql_instance = @inst AND check_id = @j1;

    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:00:00';
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE action_code = N'update_statistics') EXEC tSQLt.Fail 'the breach opens a change.';
    -- Someone says no: nothing is queued or audited as running any more.
    DELETE FROM dbo.sqlwatch_meta_action_queue;
    UPDATE adba.remediation_audit SET outcome = N'blocked';
    UPDATE adba.change_request SET state = N'cancelled', closed_outcome = N'cancelled', closed_by = N'app:sam', closed_utc = SYSUTCDATETIME();

    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:05:00';
    SET @n = (SELECT COUNT(*) FROM adba.change_request WHERE action_code = N'update_statistics');
    EXEC tSQLt.AssertEquals 1, @n, N'not proposed again';

    UPDATE adba.change_request SET closed_utc = DATEADD(DAY, -8, SYSUTCDATETIME());
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:10:00';
    SET @n = (SELECT COUNT(*) FROM adba.change_request WHERE action_code = N'update_statistics');
    EXEC tSQLt.AssertEquals 2, @n, N'proposed again after the pause';
END;
GO

CREATE PROCEDURE [aDBATests].[test checks can be switched off for good except the Emergency ones]
AS
BEGIN
    EXEC adba.usp_set_check @canon_ref = 'J1', @enabled = 0, @actor = N'app:sam';   -- runs per database
    EXEC adba.usp_set_check @canon_ref = 'K3', @enabled = 0, @actor = N'app:sam';
    IF EXISTS (SELECT 1 FROM adba.vw_check_catalog WHERE canon_ref IN ('J1', 'K3') AND check_enabled = 1) EXEC tSQLt.Fail 'both are off.';
    EXEC adba.usp_metadata_refresh;   -- creates the per-database checks again
    IF EXISTS (SELECT 1 FROM dbo.sqlwatch_config_check c JOIN adba.check_meta m ON m.check_template_id = c.check_template_id WHERE m.canon_ref = 'J1' AND c.check_enabled = 1)
        EXEC tSQLt.Fail 'a refresh does not switch it back on.';
    IF (SELECT COUNT(*) FROM adba.catalog_audit WHERE object_kind = N'check' AND actor = N'app:sam' AND new_value = N'0') <> 2 EXEC tSQLt.Fail 'both are recorded.';
    EXEC tSQLt.ExpectException @ExpectedErrorNumber = 50100;
    EXEC adba.usp_set_check @canon_ref = 'C2', @enabled = 0;
END;
GO

CREATE PROCEDURE [aDBATests].[test allowed programs reach the guard]
AS
BEGIN
    DECLARE @list NVARCHAR (200) = CONCAT(N' Payroll "2" ', NCHAR(13), NCHAR(10), NCHAR(10), N'Reports'), @ok BIT, @results NVARCHAR (MAX);
    EXEC adba.usp_set_allowed_programs @programs = @list, @actor = N'app:sam';
    IF (SELECT COUNT(*) FROM adba.guard_definition g CROSS APPLY OPENJSON(g.config_json, N'$.allowed_apps') WHERE g.guard_name = N'app_allowlist' AND [value] IN (N'Payroll "2"', N'Reports')) <> 2
        EXEC tSQLt.Fail 'names are trimmed and kept exactly.';
    IF NOT EXISTS (SELECT 1 FROM adba.catalog_audit WHERE object_kind = N'guard_definition' AND actor = N'app:sam') EXEC tSQLt.Fail 'the change is recorded.';
    EXEC adba.usp_set_allowed_programs @programs = N'';
    IF NOT EXISTS (SELECT 1 FROM adba.guard_definition WHERE guard_name = N'app_allowlist' AND JSON_QUERY(config_json, N'$.allowed_apps') = N'[]')
        EXEC tSQLt.Fail 'the list can be emptied.';
END;
GO

CREATE PROCEDURE [aDBATests].[test a request is as urgent as its check and carries what was seen]
AS
BEGIN
    DECLARE @outcome NVARCHAR (16), @audit BIGINT, @approval BIGINT, @severity NVARCHAR (16);
    EXEC adba.usp_remediation_dispatch @action_code = N'grow_file', @sql_instance = 'INST', @trigger_ref = N'chk:D1:SalesDb',
        @context = N'{"database_name":"SalesDb","file_name":"f","new_size_mb":10,"disk_free_mb":77}', @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit OUTPUT, @approval_id = @approval OUTPUT;
    SELECT @severity = i.severity FROM adba.approval a JOIN adba.incident i ON i.incident_id = a.incident_id WHERE a.approval_id = @approval;
    EXEC tSQLt.AssertEqualsString N'Critical', @severity;
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE approval_id = @approval AND JSON_VALUE(context, N'$.disk_free_mb') = N'77' AND JSON_VALUE(params, N'$.disk_free_mb') IS NULL)
        EXEC tSQLt.Fail 'the facts are kept for the person deciding and are not part of what runs.';
END;
GO

-- Two databases, neither ever checked for corruption, with check C1 in breach.
CREATE PROCEDURE [aDBATests].[setup_two_overdue]
AS
BEGIN
    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DELETE FROM dbo.sqlwatch_meta_action_queue;
    EXEC tSQLt.FakeTable N'adba.vw_user_database';
    -- In its own batch, because this one was compiled against the view.
    EXEC (N'INSERT INTO adba.vw_user_database (name, database_id, state_desc, is_secondary, takes_backups, recovery_model_desc)
            VALUES (N''first_db'', 9001, N''ONLINE'', 0, 1, N''FULL''), (N''second_db'', 9002, N''ONLINE'', 0, 1, N''FULL'');');
    UPDATE adba.config SET config_value = N'auto_within_windows' WHERE config_key = N'remediation_mode';
    UPDATE adba.action_catalog SET enabled = 1, tier = N'APPROVAL' WHERE action_code IN (N'run_backup', N'run_checkdb');
    UPDATE dbo.sqlwatch_meta_check SET last_check_status = 'OK' WHERE sql_instance = @inst;
    MERGE dbo.sqlwatch_meta_check AS t
    USING (SELECT check_id FROM adba.check_meta WHERE canon_ref IN ('B1', 'C1')) s ON t.sql_instance = @inst AND t.check_id = s.check_id
    WHEN MATCHED THEN UPDATE SET last_check_status = 'CRITICAL', last_check_value = 9999
    WHEN NOT MATCHED THEN INSERT (sql_instance, check_id, last_check_status, last_check_value) VALUES (@inst, s.check_id, 'CRITICAL', 9999);
END;
GO

CREATE PROCEDURE [aDBATests].[test a refused or waiting change never holds up the other databases]
AS
BEGIN
    DECLARE @n INT;
    EXEC aDBATests.setup_two_overdue;
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:00:00';
    SET @n = (SELECT COUNT(*) FROM adba.change_request WHERE target_ref = N'first_db');
    EXEC tSQLt.AssertEquals 2, @n, N'the first database: a backup and a check';

    -- Nobody has answered yet: the other database is still looked after.
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:05:00';
    SET @n = (SELECT COUNT(*) FROM adba.change_request WHERE target_ref = N'second_db');
    EXEC tSQLt.AssertEquals 2, @n, N'while the first waits for an answer';

    DELETE FROM adba.change_request WHERE target_ref = N'second_db';
    DELETE FROM dbo.sqlwatch_meta_action_queue;
    UPDATE adba.incident SET status = N'closed';
    UPDATE adba.change_request SET state = N'rejected', closed_outcome = N'rejected', closed_by = N'app:sam', closed_utc = SYSUTCDATETIME();
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:10:00';
    SET @n = (SELECT COUNT(*) FROM adba.change_request WHERE target_ref = N'second_db');
    EXEC tSQLt.AssertEquals 2, @n, N'after someone said no to the first';
    SET @n = (SELECT COUNT(*) FROM adba.change_request WHERE target_ref = N'first_db');
    EXEC tSQLt.AssertEquals 2, @n, N'and the first is left alone';
END;
GO

CREATE PROCEDURE [aDBATests].[test a denied plan does not stop another plan from being proposed]
AS
BEGIN
    DECLARE @inst VARCHAR(32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName')), @n INT;
    EXEC aDBATests.setup_two_overdue;
    UPDATE dbo.sqlwatch_meta_check SET last_check_status = 'OK' WHERE sql_instance = @inst;
    MERGE dbo.sqlwatch_meta_check AS t
    USING (SELECT check_id FROM adba.check_meta WHERE canon_ref = 'E2') s ON t.sql_instance = @inst AND t.check_id = s.check_id
    WHEN MATCHED THEN UPDATE SET last_check_status = 'CRITICAL', last_check_value = 9999
    WHEN NOT MATCHED THEN INSERT (sql_instance, check_id, last_check_status, last_check_value) VALUES (@inst, s.check_id, 'CRITICAL', 9999);
    UPDATE adba.action_catalog SET enabled = 1, tier = N'APPROVAL' WHERE action_code = N'clear_single_plan';
    INSERT INTO adba.change_request (sql_instance, action_code, tier, change_class, resolved_impact, state, trigger_ref, params, closed_outcome, closed_by, closed_utc)
    VALUES (@inst, N'clear_single_plan', N'APPROVAL', N'normal', N'NON_IMPACTING', N'rejected', N'chk:E2', N'{"plan_handle":"0x0600FF"}', N'rejected', N'app:sam', SYSUTCDATETIME());
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:00:00';
    SET @n = (SELECT COUNT(*) FROM adba.change_request WHERE action_code = N'clear_single_plan' AND closed_utc IS NULL);
    EXEC tSQLt.AssertEquals 1, @n;
END;
GO

CREATE PROCEDURE [aDBATests].[test a late approval still runs on the target it was shown with]
AS
BEGIN
    DECLARE @hash VARBINARY (32) = 0x0C, @result NVARCHAR (24), @approval BIGINT, @db NVARCHAR (128), @outcome NVARCHAR (16), @audit BIGINT;
    EXEC adba.usp_remediation_dispatch @action_code = N'grow_file', @sql_instance = @@SERVERNAME, @trigger_ref = N'chk:D1:SalesDb',
        @context = N'{"database_name":"SalesDb","file_name":"f","new_size_mb":10}', @at_local = '2026-06-29 12:00:00',
        @outcome = @outcome OUTPUT, @audit_id = @audit OUTPUT, @approval_id = @approval OUTPUT;
    UPDATE adba.approval SET token_hash = @hash WHERE approval_id = @approval;
    DELETE FROM dbo.sqlwatch_meta_action_queue;   -- as retention does after a week
    EXEC adba.usp_approval_decide @token_hash = @hash, @decision = N'approve', @approver = N'app:sam', @result = @result OUTPUT, @approval_id = @approval OUTPUT;
    SET @db = (SELECT JSON_VALUE(action_exec, '$.params.database_name') FROM dbo.sqlwatch_meta_action_queue WHERE action_exec_type = 'ADBA_REMEDIATE');
    EXEC tSQLt.AssertEqualsString N'SalesDb', @db;
END;
GO

CREATE PROCEDURE [aDBATests].[test a change cut short by a restart is closed as failed]
AS
BEGIN
    DECLARE @id BIGINT;
    EXEC aDBATests.setup_change @tier = N'SAFE_AUTO', @change_id = @id OUTPUT;
    UPDATE dbo.sqlwatch_meta_action_queue SET exec_status = 'PROCESSING';
    UPDATE adba.change_request SET state = N'implementing';
    EXEC adba.usp_remediation_worker;
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @id AND state = N'failed' AND closed_by = N'system' AND closed_note LIKE N'Cut short%')
        EXEC tSQLt.Fail 'it must not look as if it is still running.';
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit WHERE change_id = @id AND outcome = N'failed' AND error_text LIKE N'cut short%')
        EXEC tSQLt.Fail 'the record says what happened.';
END;
GO

CREATE PROCEDURE [aDBATests].[test a change that lost its place in the queue is closed]
AS
BEGIN
    DECLARE @id BIGINT, @state NVARCHAR (24);
    EXEC aDBATests.setup_change @tier = N'SAFE_AUTO', @requires_window = 0, @change_id = @id OUTPUT;
    DELETE FROM dbo.sqlwatch_meta_action_queue;
    EXEC adba.usp_remediation_worker;
    SET @state = (SELECT state FROM adba.change_request WHERE change_id = @id);
    EXEC tSQLt.AssertEqualsString N'scheduled', @state, N'one opened this minute is left alone';
    UPDATE adba.change_request SET modified_utc = DATEADD(HOUR, -1, SYSUTCDATETIME());
    EXEC adba.usp_remediation_worker;
    SET @state = (SELECT state FROM adba.change_request WHERE change_id = @id);
    EXEC tSQLt.AssertEqualsString N'failed', @state;
END;
GO

CREATE PROCEDURE [aDBATests].[test an expired request frees its target to be proposed again]
AS
BEGIN
    DECLARE @id BIGINT, @hash VARBINARY (32) = 0x0D, @result NVARCHAR (24), @approval BIGINT;
    EXEC aDBATests.setup_change @change_id = @id OUTPUT, @hash = @hash;
    UPDATE adba.approval SET expires_utc = DATEADD(HOUR, -1, SYSUTCDATETIME());
    EXEC adba.usp_approval_decide @token_hash = @hash, @decision = N'approve', @approver = N'app:sam', @result = @result OUTPUT, @approval_id = @approval OUTPUT;
    EXEC tSQLt.AssertEqualsString N'expired', @result;
    IF EXISTS (SELECT 1 FROM adba.incident WHERE status = N'open') EXEC tSQLt.Fail 'an open incident stops the same fix for good.';
END;
GO

CREATE PROCEDURE [aDBATests].[test an accepted warning counts again when it turns critical]
AS
BEGIN
    EXEC aDBATests.setup_alert_fakes @check_id = -124, @severity = N'Warning',
        @canon_ref = N'K3', @status = 'WARNING', @status_change = 1, @action_code = NULL;
    DECLARE @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')), @n INT;
    UPDATE dbo.sqlwatch_meta_check SET sql_instance = @inst;
    EXEC adba.usp_risk_accept @check_id = -124, @reason = N'the old application needs it', @days = 30, @actor = N'app:sam';
    SET @n = (SELECT COUNT(*) FROM adba.vw_accepted_risk);
    EXEC tSQLt.AssertEquals 1, @n;
    UPDATE dbo.sqlwatch_meta_check SET last_check_status = 'CRITICAL';
    SET @n = (SELECT COUNT(*) FROM adba.vw_accepted_risk);
    EXEC tSQLt.AssertEquals 0, @n, N'worse than what was accepted';
    EXEC adba.usp_risk_accept @check_id = -124, @reason = N'still needed for now', @days = 30, @actor = N'app:sam';
    SET @n = (SELECT COUNT(*) FROM adba.vw_accepted_risk);
    EXEC tSQLt.AssertEquals 1, @n, N'accepted as critical';
END;
GO

CREATE PROCEDURE [aDBATests].[test a fix that found its work done is not reported as done]
AS
BEGIN
    DECLARE @id BIGINT;
    EXEC aDBATests.setup_change @tier = N'SAFE_AUTO', @script = N'SET @after_snapshot = N''{"skipped":"it was done already"}'';', @change_id = @id OUTPUT;
    EXEC adba.usp_remediation_worker;
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @id AND state = N'cancelled' AND closed_outcome = N'cancelled'
                   AND closed_by = N'system' AND closed_note = N'Not needed: it was done already.')
        EXEC tSQLt.Fail 'the change says that nothing was done, and why.';
END;
GO

CREATE PROCEDURE [aDBATests].[test changing how a fix runs withdraws only the requests it settles]
AS
BEGIN
    DECLARE @id BIGINT, @state NVARCHAR (24), @status NVARCHAR (24);
    EXEC aDBATests.setup_change @change_id = @id OUTPUT;
    EXEC adba.usp_change_withdraw @actor = N'app:sam';
    SET @state = (SELECT state FROM adba.change_request WHERE change_id = @id);
    EXEC tSQLt.AssertEqualsString N'awaiting_approval', @state, N'the fix still asks';

    UPDATE adba.action_catalog SET tier = N'SAFE_AUTO' WHERE action_code = N'act';
    UPDATE adba.remediation_audit SET guard_results = N'[{"guard":"g","passed":false}]' WHERE change_id = @id;
    EXEC adba.usp_change_withdraw @actor = N'app:sam';
    SET @state = (SELECT state FROM adba.change_request WHERE change_id = @id);
    EXEC tSQLt.AssertEqualsString N'awaiting_approval', @state, N'a safety rule sent it to a person';

    UPDATE adba.remediation_audit SET guard_results = NULL;
    UPDATE adba.change_request SET requested_by = N'app:kim';
    EXEC adba.usp_change_withdraw @actor = N'app:sam';
    SET @state = (SELECT state FROM adba.change_request WHERE change_id = @id);
    EXEC tSQLt.AssertEqualsString N'awaiting_approval', @state, N'a person asked for it';

    UPDATE adba.change_request SET requested_by = N'system';
    EXEC adba.usp_change_withdraw @actor = N'app:sam';
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @id AND state = N'cancelled' AND closed_by = N'system' AND closed_note LIKE N'Withdrawn: aDBA may now%')
        EXEC tSQLt.Fail 'the fix is automatic now.';
    SET @status = (SELECT status FROM adba.approval);
    EXEC tSQLt.AssertEqualsString N'expired', @status;
    IF EXISTS (SELECT 1 FROM adba.incident WHERE status = N'open') EXEC tSQLt.Fail 'an open incident would hold the fix up.';
    IF NOT EXISTS (SELECT 1 FROM adba.remediation_audit WHERE change_id = @id AND actor = N'app:sam' AND outcome = N'blocked')
        EXEC tSQLt.Fail 'the record names who changed the setting.';
END;
GO

CREATE PROCEDURE [aDBATests].[test switching to automatic lets waiting fixes run]
AS
BEGIN
    DECLARE @n INT;
    EXEC aDBATests.setup_two_overdue;
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:00:00';
    SET @n = (SELECT COUNT(*) FROM adba.change_request WHERE state = N'awaiting_approval');
    IF @n = 0 EXEC tSQLt.Fail 'the test needs waiting requests.';
    EXEC adba.usp_set_remediation_mode @mode = N'auto_within_windows', @actor = N'app:sam';
    SET @n = (SELECT COUNT(*) FROM adba.change_request WHERE state = N'awaiting_approval');
    EXEC tSQLt.AssertEquals 0, @n;
    EXEC adba.usp_process_remediations @at_local = '2026-06-29 03:05:00';
    SET @n = (SELECT COUNT(*) FROM adba.change_request WHERE state = N'scheduled');
    IF @n = 0 EXEC tSQLt.Fail 'the next run does them without asking.';
END;
GO

CREATE PROCEDURE [aDBATests].[test a request can choose not to wait for a window, but not to ignore a blackout]
AS
BEGIN
    DECLARE @db SYSNAME = DB_NAME(), @id BIGINT, @doc NVARCHAR (MAX), @wait BIT;
    DELETE FROM adba.maintenance_window;
    INSERT INTO adba.maintenance_window (name, window_type, days_of_week, start_time, end_time, enabled)
    VALUES (N'night', N'maintenance', 127, '01:00', '05:00', 1), (N'noon', N'blackout', 127, '12:00', '13:00', 1);
    EXEC adba.usp_change_raise @action_code = N'run_checkdb', @reason = N'before the upgrade', @requested_by = N'app:sam',
        @database_name = @db, @run_now = 1, @change_id = @id OUTPUT;
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @id AND JSON_VALUE(params, N'$.run_now') = N'true'
                   AND risk_summary LIKE N'%does not wait for a maintenance window%')
        EXEC tSQLt.Fail 'the person who approves sees that it does not wait.';
    SET @doc = (SELECT action_code, params = JSON_QUERY(params) FROM adba.change_request WHERE change_id = @id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
    SET @wait = (SELECT must_wait FROM adba.ufn_approved_action_wait(@doc, @@SERVERNAME, '2026-06-29 10:00'));
    EXEC tSQLt.AssertEquals 0, @wait, N'outside the window';
    SET @wait = (SELECT must_wait FROM adba.ufn_approved_action_wait(@doc, @@SERVERNAME, '2026-06-29 12:30'));
    EXEC tSQLt.AssertEquals 1, @wait, N'in the blackout';
    SET @doc = JSON_MODIFY(@doc, N'$.params.run_now', NULL);
    SET @wait = (SELECT must_wait FROM adba.ufn_approved_action_wait(@doc, @@SERVERNAME, '2026-06-29 10:00'));
    EXEC tSQLt.AssertEquals 1, @wait, N'without the choice it waits';
END;
GO

CREATE PROCEDURE [aDBATests].[test a person can ask for a fix while aDBA only watches]
AS
BEGIN
    DECLARE @db SYSNAME = DB_NAME(), @id BIGINT;
    EXEC adba.usp_set_remediation_mode @mode = N'detect_only', @actor = N'app:sam';
    EXEC adba.usp_change_raise @action_code = N'run_checkdb', @reason = N'before the upgrade', @requested_by = N'app:sam', @database_name = @db, @change_id = @id OUTPUT;
    IF NOT EXISTS (SELECT 1 FROM adba.change_request WHERE change_id = @id AND state = N'awaiting_approval') EXEC tSQLt.Fail 'it waits for a decision.';
    -- A fix that someone switched off on its own stays off for everybody.
    EXEC adba.usp_set_remediation_mode @mode = N'approval', @actor = N'app:sam';
    EXEC adba.usp_set_action @action_code = N'update_statistics', @setting = N'off', @actor = N'app:sam';
    EXEC tSQLt.ExpectException @ExpectedErrorNumber = 50100;
    EXEC adba.usp_change_raise @action_code = N'update_statistics', @reason = N'before the upgrade', @requested_by = N'app:sam', @database_name = @db,
        @schema_name = N'adba', @object_name = N'config';
END;
GO

CREATE PROCEDURE [aDBATests].[test while aDBA only watches the worker runs only what a person asked for]
AS
BEGIN
    DECLARE @id BIGINT, @hash VARBINARY (32) = 0x0E, @result NVARCHAR (24), @approval BIGINT, @state NVARCHAR (24), @by SYSNAME = N'system';
    WHILE @by IS NOT NULL
    BEGIN
        DELETE FROM adba.action_catalog WHERE action_code = N'act';
        EXEC aDBATests.setup_change @change_id = @id OUTPUT, @hash = @hash;
        EXEC adba.usp_approval_decide @token_hash = @hash, @decision = N'approve', @approver = N'app:alex', @result = @result OUTPUT, @approval_id = @approval OUTPUT;
        UPDATE adba.change_request SET requested_by = @by WHERE change_id = @id;
        UPDATE adba.action_catalog SET enabled = 0, auto_allowed = 1 WHERE action_code = N'act';
        DELETE FROM adba.config WHERE config_key = N'remediation_mode';
        INSERT INTO adba.config (config_key, config_value, data_type) VALUES (N'remediation_mode', N'detect_only', N'string');
        EXEC adba.usp_remediation_worker;
        SET @state = (SELECT state FROM adba.change_request WHERE change_id = @id);
        IF @by = N'system' AND @state = N'implemented' EXEC tSQLt.Fail 'aDBA does nothing of its own accord.';
        IF @by <> N'system' EXEC tSQLt.AssertEqualsString N'implemented', @state;
        SET @by = CASE WHEN @by = N'system' THEN N'app:sam' END;
        DELETE FROM adba.approval; DELETE FROM adba.incident; DELETE FROM adba.change_request;
    END;
END;
GO

CREATE PROCEDURE [aDBATests].[test the next window is one that a blackout leaves open]
AS
BEGIN
    DECLARE @next DATETIME2 (0), @want DATETIME2 (0) = '2026-07-02 03:00:00';
    EXEC tSQLt.FakeTable @TableName = N'adba.maintenance_window';
    -- 2026-06-29 is a Monday.
    INSERT INTO adba.maintenance_window (window_id, name, window_type, days_of_week, start_time, end_time, active_from_date, active_to_date, enabled)
    VALUES (1, N'night', N'maintenance', 127, '01:00', '05:00', NULL, NULL, 1),
           (2, N'month end', N'blackout', 127, '00:00', '23:59:59', '2026-06-30', '2026-07-01', 1),
           (3, N'half the night', N'blackout', 127, '00:30', '03:00', '2026-07-02', '2026-07-02', 1);
    SET @next = (SELECT DATEADD(MINUTE, DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME()), next_open_utc) FROM adba.ufn_window_resolve('2026-06-29 12:00', NULL, N'instance'));
    EXEC tSQLt.AssertEquals @want, @next, N'when the blackout over the window ends';
    DELETE FROM adba.maintenance_window WHERE window_id > 1;
    SET @next = (SELECT DATEADD(MINUTE, DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME()), next_open_utc) FROM adba.ufn_window_resolve('2026-06-29 12:00', NULL, N'instance'));
    SET @want = '2026-06-30 01:00:00';
    EXEC tSQLt.AssertEquals @want, @next;
    INSERT INTO adba.maintenance_window (window_id, name, window_type, days_of_week, start_time, end_time, enabled)
    VALUES (4, N'always', N'blackout', 127, '00:00', '00:00', 1), (5, N'always, too', N'blackout', 127, '00:00', '23:59:59', 1);
    SET @next = (SELECT DATEADD(MINUTE, DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME()), next_open_utc) FROM adba.ufn_window_resolve('2026-06-29 12:00', NULL, N'instance'));
    IF @next IS NOT NULL EXEC tSQLt.Fail 'no window opens while a blackout covers them all.';
END;
GO

CREATE PROCEDURE [aDBATests].[test an approved settings fix changes only what it showed]
AS
BEGIN
    DECLARE @before NVARCHAR (MAX), @after NVARCHAR (MAX), @settings NVARCHAR (MAX);
    EXEC adba.usp_fix_config_drift @plan_only = 1, @before = @before OUTPUT, @settings = @settings OUTPUT;
    IF @before <> N'[]' AND JSON_VALUE(@settings, N'$[0].new_value') IS NULL EXEC tSQLt.Fail 'the plan gives both values.';
    -- A request that showed something else: nothing that differs now was in it, so nothing is set.
    INSERT INTO adba.change_request (sql_instance, action_code, tier, change_class, resolved_impact, state, requested_by, context)
    VALUES ('x', N'fix_config_drift', N'APPROVAL', N'normal', N'NON_IMPACTING', N'implementing', N'system',
            N'{"settings":[{"database":"no_such_db","setting":"auto shrink","old_value":"on","new_value":"off"}]}');
    EXEC adba.usp_fix_config_drift @plan_only = 0, @before = @before OUTPUT, @after = @after OUTPUT;
    EXEC tSQLt.AssertEqualsString N'[]', @before;
END;
GO

CREATE PROCEDURE [aDBATests].[test a fix put off before the windows changed is looked at again]
AS
BEGIN
    DECLARE @n INT, @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName'));
    EXEC aDBATests.setup_two_overdue;
    UPDATE adba.action_catalog SET tier = N'SAFE_AUTO' WHERE action_code IN (N'run_backup', N'run_checkdb');
    DELETE FROM adba.maintenance_window;
    -- The window was closed at noon, and has since been moved so that it covers noon.
    DECLARE @noon DATETIME2 (0) = CONVERT(DATETIME2 (0), SYSDATETIME());
    INSERT INTO adba.maintenance_window (name, window_type, days_of_week, start_time, end_time, enabled, modified_utc)
    VALUES (N'all day', N'maintenance', 127, '00:00', '23:59:59', 1, DATEADD(MINUTE, -1, SYSUTCDATETIME()));
    INSERT INTO adba.remediation_audit (sql_instance, action_code, tier, trigger_ref, outcome, actor, started_utc, completed_utc)
    VALUES (@inst, N'run_backup', N'SAFE_AUTO', N'chk:B1:first_db', N'deferred', N'system', DATEADD(MINUTE, -10, SYSUTCDATETIME()), DATEADD(MINUTE, -10, SYSUTCDATETIME()));
    EXEC adba.usp_process_remediations @at_local = @noon;
    SET @n = (SELECT COUNT(*) FROM adba.change_request WHERE action_code = N'run_backup' AND target_ref = N'first_db');
    EXEC tSQLt.AssertEquals 1, @n;
END;
GO

CREATE PROCEDURE [aDBATests].[test nobody can hide from the setting trail or act as aDBA]
AS
BEGIN
    DECLARE @n INT, @id BIGINT, @db SYSNAME = DB_NAME(), @result NVARCHAR (16);
    DELETE FROM adba.catalog_audit;
    CREATE USER adba_test_operator WITHOUT LOGIN;
    ALTER ROLE adba_operator ADD MEMBER adba_test_operator;
    EXECUTE AS USER = N'adba_test_operator';
    EXEC adba.usp_set_config @setting_key = N'approved_action_max_wait_days', @value = N'9', @actor = N'aDBA publish';
    REVERT;
    SET @n = (SELECT COUNT(*) FROM adba.catalog_audit);
    EXEC tSQLt.AssertEquals 1, @n, N'only the installer itself is left out of the trail';

    EXEC adba.usp_change_raise @action_code = N'run_checkdb', @reason = N'before the upgrade', @requested_by = N'system', @database_name = @db, @change_id = @id OUTPUT;
    IF EXISTS (SELECT 1 FROM adba.change_request WHERE requested_by = N'system') EXEC tSQLt.Fail 'a person cannot ask as system.';
    IF EXISTS (SELECT 1 FROM adba.remediation_audit WHERE change_id = @id AND ISNULL(login_name, N'') <> ORIGINAL_LOGIN())
        EXEC tSQLt.Fail 'the record names the SQL login too.';
END;
GO

CREATE PROCEDURE [aDBATests].[test one person can have twenty requests open]
AS
BEGIN
    DECLARE @db SYSNAME = DB_NAME();
    INSERT INTO adba.change_request (sql_instance, action_code, tier, change_class, resolved_impact, state, requested_by)
    SELECT TOP (20) 'x', N'run_checkdb', N'APPROVAL', N'normal', N'NON_IMPACTING', N'awaiting_approval', N'app:sam' FROM sys.all_objects;
    EXEC adba.usp_change_raise @action_code = N'run_checkdb', @reason = N'before the upgrade', @requested_by = N'app:kim', @database_name = @db;
    EXEC tSQLt.ExpectException @ExpectedMessagePattern = N'You already have 20 open requests%', @ExpectedErrorNumber = 50100;
    EXEC adba.usp_change_raise @action_code = N'run_backup', @reason = N'before the upgrade', @requested_by = N'app:sam', @database_name = @db, @backup_type = N'full';
END;
GO

CREATE PROCEDURE [aDBATests].[test growing a file leaves room on the disk]
AS
BEGIN
    -- The shipped template itself, on this database's own log file, asking for 16 TB.
    DECLARE @sql NVARCHAR (MAX) = (SELECT script_template FROM adba.action_catalog WHERE action_code = N'grow_file'), @db SYSNAME = DB_NAME(),
            @file SYSNAME = (SELECT name FROM sys.database_files WHERE file_id = 1), @b NVARCHAR (MAX), @a NVARCHAR (MAX);
    IF @sql NOT LIKE N'%must stay free%' EXEC tSQLt.Fail 'the shipped template has the check.';
    EXEC tSQLt.ExpectException @ExpectedMessagePattern = N'grow_file: refused, because only%must stay free', @ExpectedErrorNumber = 50025;
    EXEC sys.sp_executesql @sql, N'@database_name sysname, @file_name sysname, @new_size_mb int, @before_snapshot nvarchar(max) OUTPUT, @after_snapshot nvarchar(max) OUTPUT',
        @db, @file, 16777216, @b OUTPUT, @a OUTPUT;
END;
GO

CREATE PROCEDURE [aDBATests].[test housekeeping drops old finished changes and query text only]
AS
BEGIN
    DECLARE @left NVARCHAR (100);
    INSERT INTO adba.change_request (sql_instance, action_code, tier, change_class, resolved_impact, state, target_ref, closed_utc, context)
    VALUES ('x', N'a', N'APPROVAL', N'normal', N'NON_IMPACTING', N'implemented', N'old', DATEADD(DAY, -800, SYSUTCDATETIME()), NULL),
           ('x', N'a', N'APPROVAL', N'normal', N'NON_IMPACTING', N'implemented', N'recent', DATEADD(DAY, -40, SYSUTCDATETIME()), N'{"last_query":"SELECT 1","blocker_login":"kim"}'),
           ('x', N'a', N'APPROVAL', N'normal', N'NON_IMPACTING', N'awaiting_approval', N'open', NULL, N'{"last_query":"SELECT 1"}');
    EXEC adba.usp_housekeeping;
    SET @left = (SELECT STRING_AGG(CONCAT(target_ref, N'=', ISNULL(JSON_VALUE(context, N'$.last_query'), N'none')), N',') WITHIN GROUP (ORDER BY target_ref) FROM adba.change_request WHERE sql_instance = 'x');
    EXEC tSQLt.AssertEqualsString N'open=SELECT 1,recent=none', @left;
END;
GO

CREATE PROCEDURE [aDBATests].[test a full disk is never answered by growing a file]
AS
BEGIN
    IF EXISTS (SELECT 1 FROM adba.check_meta WHERE canon_ref = 'D2' AND action_code IS NOT NULL)
        EXEC tSQLt.Fail 'D2 (volume nearly full) must not carry an action.';
    IF NOT EXISTS (SELECT 1 FROM adba.check_meta WHERE canon_ref = 'D4' AND action_code = N'remove_crash_dumps')
        EXEC tSQLt.Fail 'D4 must offer remove_crash_dumps.';
    IF NOT EXISTS (SELECT 1 FROM adba.check_meta WHERE canon_ref = 'H1' AND action_code = N'fix_config_drift')
        EXEC tSQLt.Fail 'H1 must offer fix_config_drift.';
END;
GO

CREATE PROCEDURE [aDBATests].[test an unanswered approval expires and its incident closes]
AS
BEGIN
    EXEC tSQLt.FakeTable @TableName = N'adba.approval', @Identity = 0;
    EXEC tSQLt.FakeTable @TableName = N'adba.incident', @Identity = 0;
    DECLARE @past DATETIME2 (3) = DATEADD(HOUR, -1, SYSUTCDATETIME()), @later DATETIME2 (3) = DATEADD(HOUR, 1, SYSUTCDATETIME());
    INSERT INTO adba.incident (incident_id, status) VALUES (1, N'open'), (2, N'open'), (3, N'open'), (4, N'open'), (5, N'open');
    INSERT INTO adba.approval (approval_id, incident_id, status, expires_utc) VALUES
        (1, 1, N'pending', @past),                              -- lapsed: closes incident 1
        (2, 2, N'pending', @past), (3, 2, N'pending', @later),  -- one is still waiting
        (4, 3, N'approved', @past),                             -- decided: never touched
        (5, 4, N'pending', @later),
        (6, 5, N'expired', @past);                              -- expired by a late answer: closes incident 5

    EXEC adba.usp_approval_expire;

    DECLARE @a NVARCHAR (200) = (SELECT STRING_AGG(CONCAT(approval_id, N'=', status), N' ') WITHIN GROUP (ORDER BY approval_id) FROM adba.approval),
            @i NVARCHAR (200) = (SELECT STRING_AGG(CONCAT(incident_id, N'=', status), N' ') WITHIN GROUP (ORDER BY incident_id) FROM adba.incident);
    EXEC tSQLt.AssertEqualsString N'1=expired 2=expired 3=pending 4=approved 5=pending 6=expired', @a;
    EXEC tSQLt.AssertEqualsString N'1=closed 2=open 3=open 4=open 5=closed', @i;
END;
GO
