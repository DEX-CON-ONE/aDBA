-- =============================================================================
-- adba.usp_rollup_emit — build this server's summary for the central server (ADR-003).
-- =============================================================================
-- Run by the 'aDBA - Rollup' job. Does nothing on a standalone server.
--   * agent   : queues the summary in adba.outbound_message (channel ROLLUP). The sender
--               (scripts/Send-aDBANotifications.ps1) signs it and posts it over HTTPS.
--   * central : hands its own summary straight to adba.usp_rollup_receive.
--
-- The summary is what adba.usp_health_report shows: score, open findings, recent fixes, waiting
-- approvals and the state of aDBA itself. It holds names (checks, databases, jobs), counts and
-- times. It holds no query text, no table data and no secret.
--
-- Only the newest summary matters, so an unsent older one is replaced. A central server that is
-- away for a week costs this server one queued row, not two thousand.
--
-- @summary returns the JSON; @debug = 1 builds it and queues nothing.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_rollup_emit]
    @debug   BIT            = 0,
    @summary NVARCHAR (MAX) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @role NVARCHAR (16) = (SELECT config_value FROM adba.config WHERE config_key = N'node_role');
    IF ISNULL(@role, N'standalone') NOT IN (N'agent', N'central') AND @debug = 0 RETURN;

    DECLARE @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')),
            @now DATETIME2 (3) = SYSUTCDATETIME();

    -- The report's own result sets, so the central view and the local report cannot disagree.
    CREATE TABLE #score (sql_instance VARCHAR (32), generated_utc DATETIME2 (3), health_score INT, health_grade CHAR (1),
        emergency_count INT, critical_count INT, warning_count INT, info_count INT, checks_evaluated INT);
    CREATE TABLE #finding (sql_instance VARCHAR (32), canon_ref VARCHAR (8), check_name NVARCHAR (256), domain CHAR (1),
        severity NVARCHAR (12), escalation_tier NVARCHAR (12), check_status VARCHAR (15), check_value REAL, baseline_threshold REAL,
        detects NVARCHAR (512), last_evaluated_utc DATETIME2 (0), severity_rank INT, check_id BIGINT);
    CREATE TABLE #fix (sql_instance VARCHAR (32), audit_id BIGINT, action_code NVARCHAR (64), tier NVARCHAR (32), trigger_ref NVARCHAR (256),
        outcome NVARCHAR (32), actor NVARCHAR (256), started_utc DATETIME2 (3), completed_utc DATETIME2 (3), duration_ms BIGINT, error_text NVARCHAR (MAX));
    CREATE TABLE #approval (sql_instance VARCHAR (32), approval_id BIGINT, incident_id BIGINT, action_code NVARCHAR (64), incident_summary NVARCHAR (1000),
        incident_severity NVARCHAR (16), requested_utc DATETIME2 (3), expires_utc DATETIME2 (3), waiting_minutes INT);
    CREATE TABLE #baseline (sql_instance VARCHAR (32), adaptive_metrics_configured INT, baseline_grains_total INT, baseline_grains_mature INT,
        baseline_maturity_pct DECIMAL (5, 1), mature_sample_threshold INT);
    CREATE TABLE #queue (sql_instance VARCHAR (32), outbound_pending_count INT, outbound_oldest_pending_age_min INT, outbound_failed_count INT,
        outbound_skipped_count INT, queue_pending_count INT, queue_stuck_count INT, queue_failed_count INT);
    CREATE TABLE #gap (sql_instance VARCHAR (32), gap NVARCHAR (32), detail NVARCHAR (400));

    INSERT INTO #score    EXEC adba.usp_health_report @ResultSetFilter = 1;
    INSERT INTO #finding  EXEC adba.usp_health_report @ResultSetFilter = 2;
    INSERT INTO #fix      EXEC adba.usp_health_report @ResultSetFilter = 3;
    INSERT INTO #approval EXEC adba.usp_health_report @ResultSetFilter = 4;
    INSERT INTO #baseline EXEC adba.usp_health_report @ResultSetFilter = 5;
    INSERT INTO #queue    EXEC adba.usp_health_report @ResultSetFilter = 6;
    INSERT INTO #gap      EXEC adba.usp_health_report @ResultSetFilter = 7;

    -- A server can be up while its checks have stopped; the central server watches for that too.
    DECLARE @last_check DATETIME2 (3) = (SELECT MAX(snapshot_time) FROM dbo.sqlwatch_logger_check WHERE sql_instance = @inst);

    SET @summary =
    (
        SELECT
            [schema]      = 1,
            sql_instance  = @inst,
            generated_utc = @now,
            [server]      = JSON_QUERY((
                SELECT node_role       = @role,
                       environment     = (SELECT config_value FROM adba.config WHERE config_key = N'server_environment'),
                       adba_version    = (SELECT TOP (1) version FROM adba.adba_version ORDER BY applied_utc DESC, version_id DESC),
                       product_version = CONVERT(NVARCHAR (64), SERVERPROPERTY('ProductVersion')),
                       edition         = CONVERT(NVARCHAR (128), SERVERPROPERTY('Edition')),
                       host_name       = CONVERT(NVARCHAR (128), SERVERPROPERTY('ComputerNamePhysicalNetBIOS')),
                       is_clustered    = CONVERT(INT, SERVERPROPERTY('IsClustered')),
                       last_check_utc  = @last_check
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)),
            score         = JSON_QUERY((
                SELECT health_score, health_grade, emergency_count, critical_count, warning_count, info_count, checks_evaluated
                FROM #score FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)),
            fixes_succeeded_24h = (SELECT COUNT(*) FROM #fix WHERE outcome = N'success'),
            fixes_failed_24h    = (SELECT COUNT(*) FROM #fix WHERE outcome = N'failed'),
            pending_approvals   = (SELECT COUNT(*) FROM #approval),
            findings      = JSON_QUERY((
                SELECT TOP (100) f.canon_ref, f.check_name, f.domain, f.severity, f.check_status, f.check_value,
                       f.baseline_threshold, f.detects, f.last_evaluated_utc, ok.last_ok_utc
                FROM #finding f
                OUTER APPLY (SELECT last_ok_utc = MAX(l.snapshot_time)
                             FROM dbo.sqlwatch_config_check c
                             JOIN dbo.sqlwatch_logger_check l ON l.check_id = c.check_id
                             WHERE c.check_name = f.check_name AND l.sql_instance = @inst AND l.check_status = 'OK') ok
                ORDER BY f.severity_rank, f.canon_ref, f.check_name
                FOR JSON PATH)),
            fixes         = JSON_QUERY((
                SELECT TOP (50) action_code, tier, trigger_ref, outcome, actor, started_utc, completed_utc, duration_ms,
                       error_text = LEFT(error_text, 300)
                FROM #fix ORDER BY started_utc DESC
                FOR JSON PATH)),
            approvals     = JSON_QUERY((
                SELECT TOP (50) approval_id, action_code, incident_summary, incident_severity, requested_utc, expires_utc, waiting_minutes
                FROM #approval ORDER BY requested_utc
                FOR JSON PATH)),
            baselines     = JSON_QUERY((SELECT baseline_grains_total, baseline_grains_mature FROM #baseline FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)),
            [queue]       = JSON_QUERY((
                SELECT outbound_pending_count, outbound_oldest_pending_age_min, outbound_failed_count, queue_pending_count, queue_stuck_count
                FROM #queue FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)),
            gaps          = JSON_QUERY((SELECT TOP (50) gap, detail FROM #gap FOR JSON PATH))
        FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
    );

    IF @debug = 1 RETURN;

    IF @role = N'central'
    BEGIN
        DECLARE @result NVARCHAR (24), @detail NVARCHAR (400);
        EXEC adba.usp_rollup_receive @key_id = 'local', @payload = @summary, @result = @result OUTPUT, @detail = @detail OUTPUT;
        IF @result <> N'accepted'
        BEGIN
            SET @detail = CONCAT(N'The central server could not record its own summary: ', @detail);
            THROW 50019, @detail, 1;
        END;
        RETURN;
    END;

    DECLARE @key NVARCHAR (256) = CONCAT(@inst, N'|ROLLUP|SUMMARY');

    -- Replace what was not sent, including a row whose sender died. Keep the last day that was.
    DELETE FROM adba.outbound_message
    WHERE channel = N'ROLLUP' AND dedup_key = @key
      AND (exec_status IN (N'pending', N'failed', N'skipped')
           OR (exec_status = N'sending' AND ISNULL(claimed_utc, created_utc) < DATEADD(MINUTE, -15, @now))
           OR created_utc < DATEADD(DAY, -1, @now));

    INSERT INTO adba.outbound_message
        (sql_instance, channel, severity, escalation_tier, dedup_key, subject, rendered_payload, exec_status, retry_count, created_utc)
    VALUES (@inst, N'ROLLUP', N'Info', N'Info', @key, N'Summary for the central server', @summary, N'pending', 0, @now);
END;
GO
