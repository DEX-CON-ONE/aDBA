-- =============================================================================
-- adba.usp_health_report — the operator's daily picture, in one call.
-- =============================================================================
-- "Give results a face": everything an operator needs to see on a normal morning,
-- as ORDERED RESULT SETS from a single proc call, so a thin renderer (or a human
-- running this in SSMS) never has to know the engine's internal table layout.
--
-- Reuses existing read surfaces only — this proc INSERTs / UPDATEs nothing:
--   1. Health score               — SAME shape/heuristic as Invoke-aDBAAudit's
--                                    Get-AuditScore (start 100; deduct up to 30/
--                                    Emergency, 40/Critical, 25/Warning, 5/Info;
--                                    floor 0; grade bands A>=90,B>=75,C>=60,D>=40,F<40),
--                                    computed here from the LATEST evaluation per
--                                    check (same "latest per check_id" pattern as
--                                    adba.usp_process_alerts), not from raw history.
--   2. Open findings by severity  — the latest WARNING/CRITICAL check evaluations,
--                                    joined to adba.check_meta for canon_ref/name/
--                                    domain/severity/escalation_tier, ordered worst
--                                    first (same severity ranking as the score).
--   3. Remediations last 24h      — adba.remediation_audit rows started in the last
--                                    24h with their outcome, newest first.
--   4. Pending approvals / RFCs   — open adba.approval rows (status='pending') joined
--                                    to their adba.incident, oldest-first (longest
--                                    waiting human decision first). Every change, decided
--                                    or not, is in adba.change_request.
--   5. Baseline maturity %        — per ADR-012 adaptive metrics: how many of the
--                                    instance's configured (metric_key, database_name)
--                                    baseline grains have a computed adba.metric_baseline
--                                    row with enough samples to be considered "mature"
--                                    (sample_count >= @MatureSampleThreshold), as a
--                                    straight percentage. Cold-start honesty: a fresh
--                                    install reports a low % here, not a false score.
--   6. Notification / queue health — pending backlog + failure counts in
--                                    adba.outbound_message (the egress spool) and
--                                    dbo.sqlwatch_meta_action_queue (the engine's
--                                    action/notify ingress queue), so a stalled sender
--                                    or a wedged queue is visible on the same page.
--
-- Every result set carries sql_instance and generated_utc so a caller / renderer can
-- label multi-instance output without re-querying SERVERPROPERTY.
--
-- @ResultSetFilter (1-7, NULL = all): emits only that one numbered result set. The
-- normal caller (a renderer, or a human in SSMS) leaves this NULL and gets all seven in
-- order; it exists so each result set's shape/content is independently assertable by
-- a tSQLt test (T-SQL has no portable way to skip to the Nth result set of a batch).
--
-- READ-ONLY: pure SELECTs over existing tables/views. No writes, no side effects.
-- SECURITY (ADR-010): no secrets are read or surfaced; rendered_payload bodies are not
-- selected (only counts/status), so no channel payload content leaks through this proc.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_health_report]
    @Database               NVARCHAR (128) = NULL, -- optional: restrict domain-scoped result sets to one DB name (informational filter only; instance-level sets are unaffected)
    @MatureSampleThreshold  INT            = 30,    -- sample_count at/above which a baseline grain counts as "mature" (ADR-012 cold-start guidance: ~14 days of hourly-ish samples)
    @RemediationLookbackHours INT          = 24,    -- window for result set 3 ("last 24h" by default; adjustable for ad-hoc reporting)
    @ResultSetFilter         TINYINT        = NULL   -- 1-7 = emit only that result set; NULL = emit all seven (the default, normal-use path)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    IF @MatureSampleThreshold < 0 SET @MatureSampleThreshold = 30;
    IF @RemediationLookbackHours IS NULL OR @RemediationLookbackHours < 1 SET @RemediationLookbackHours = 24;
    IF @ResultSetFilter IS NOT NULL AND (@ResultSetFilter < 1 OR @ResultSetFilter > 7) SET @ResultSetFilter = NULL;

    DECLARE @sql_instance VARCHAR (32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @generated_utc DATETIME2 (3) = SYSUTCDATETIME();

    -- -------------------------------------------------------------------------
    -- Shared: the LATEST evaluation per check_id for this instance, resolved to
    -- aDBA canon semantics (mirrors adba.usp_process_alerts' @latest pattern) so
    -- result sets 1 and 2 always agree on what "currently breaching" means.
    -- -------------------------------------------------------------------------
    DECLARE @latest TABLE
    (
        check_id        BIGINT        NOT NULL PRIMARY KEY,
        canon_ref       VARCHAR (8)   NOT NULL,
        check_name      NVARCHAR (256) NULL,
        domain          CHAR (1)      NOT NULL,
        severity        NVARCHAR (12) NOT NULL,
        escalation_tier NVARCHAR (12) NOT NULL,
        detects         NVARCHAR (512) NULL,
        check_status    VARCHAR (15)  NOT NULL,
        check_value     REAL          NULL,
        baseline_threshold REAL       NULL,
        snapshot_time   DATETIME2 (0) NOT NULL
    );

    -- Only result sets 1 and 2 use it, and it reads the whole check history.
    IF @ResultSetFilter IS NULL OR @ResultSetFilter IN (1, 2)
    WITH ranked AS
    (
        SELECT lc.check_id, lc.check_status, lc.check_value, lc.baseline_threshold, lc.snapshot_time,
               rn = ROW_NUMBER() OVER (PARTITION BY lc.check_id ORDER BY lc.snapshot_time DESC)
        FROM dbo.sqlwatch_logger_check lc
        WHERE lc.sql_instance = @sql_instance
    )
    INSERT INTO @latest (check_id, canon_ref, check_name, domain, severity, escalation_tier, detects,
                          check_status, check_value, baseline_threshold, snapshot_time)
    SELECT r.check_id, m.canon_ref, COALESCE(cc.check_name, ct.check_name), m.domain, m.severity,
           m.escalation_tier, m.detects, r.check_status, r.check_value, r.baseline_threshold, r.snapshot_time
    FROM ranked r
    LEFT JOIN dbo.sqlwatch_config_check cfg
        ON cfg.check_id = r.check_id
    LEFT JOIN dbo.sqlwatch_config_check cc
        ON cc.check_id = r.check_id
    LEFT JOIN dbo.sqlwatch_config_check_template ct
        ON ct.check_template_id = cfg.check_template_id
    -- Resolve canon semantics by direct check_id match (instance-scoped negative-id
    -- checks) OR, for an expanded positive-id per-DB check, via the bridged canon row
    -- (same resolution rule as adba.usp_process_alerts / adba.usp_process_remediations).
    CROSS APPLY (
        SELECT TOP (1) cm.canon_ref, cm.domain, cm.severity, cm.escalation_tier, cm.detects
        FROM adba.check_meta cm
        WHERE cm.enabled = 1
          AND ( cm.check_id = r.check_id
                OR ( cfg.check_template_id IS NOT NULL
                     AND cm.check_template_id = cfg.check_template_id ) )
        ORDER BY CASE WHEN cm.check_id = r.check_id THEN 0 ELSE 1 END
    ) AS m
    WHERE r.rn = 1
      AND cfg.check_enabled = 1    -- a disabled check contributes neither a finding nor a score deduction
      -- nor does an accepted risk; result set 7 lists those
      AND NOT EXISTS (SELECT 1 FROM adba.vw_accepted_risk ar WHERE ar.check_id = r.check_id);

    -- =========================================================================
    -- RESULT SET 1 — health score (same deterministic heuristic/shape as
    -- Invoke-aDBAAudit's Get-AuditScore: 100 minus capped per-severity deductions,
    -- floor 0, letter-grade bands).
    -- =========================================================================
    DECLARE @emergency_n INT = (SELECT COUNT(*) FROM @latest WHERE severity = N'Emergency' AND check_status IN ('WARNING', 'CRITICAL'));
    DECLARE @critical_n  INT = (SELECT COUNT(*) FROM @latest WHERE severity = N'Critical'  AND check_status IN ('WARNING', 'CRITICAL'));
    DECLARE @warning_n   INT = (SELECT COUNT(*) FROM @latest WHERE severity = N'Warning'   AND check_status IN ('WARNING', 'CRITICAL'));
    DECLARE @info_n      INT = (SELECT COUNT(*) FROM @latest WHERE severity = N'Info'      AND check_status IN ('WARNING', 'CRITICAL'));

    DECLARE @deduct INT =
        (CASE WHEN @emergency_n * 30 > 30 THEN 30 ELSE @emergency_n * 30 END) +
        (CASE WHEN @critical_n  * 12 > 40 THEN 40 ELSE @critical_n  * 12 END) +
        (CASE WHEN @warning_n   * 4  > 25 THEN 25 ELSE @warning_n   * 4  END) +
        (CASE WHEN @info_n      * 1  > 5  THEN 5  ELSE @info_n      * 1  END);
    DECLARE @score INT = 100 - @deduct;
    IF @score < 0 SET @score = 0;

    DECLARE @grade CHAR (1) =
        CASE
            WHEN @score >= 90 THEN 'A'
            WHEN @score >= 75 THEN 'B'
            WHEN @score >= 60 THEN 'C'
            WHEN @score >= 40 THEN 'D'
            ELSE 'F'
        END;

    IF @ResultSetFilter IS NULL OR @ResultSetFilter = 1
    SELECT
        sql_instance      = @sql_instance,
        generated_utc     = @generated_utc,
        health_score      = @score,
        health_grade      = @grade,
        emergency_count   = @emergency_n,
        critical_count    = @critical_n,
        warning_count     = @warning_n,
        info_count        = @info_n,
        checks_evaluated  = (SELECT COUNT(*) FROM @latest);

    -- =========================================================================
    -- RESULT SET 2 — open findings by severity (latest breaching checks), worst
    -- severity first, then by escalation tier ordinal, then canon_ref.
    -- =========================================================================
    IF @ResultSetFilter IS NULL OR @ResultSetFilter = 2
    SELECT
        sql_instance      = @sql_instance,
        canon_ref         = l.canon_ref,
        check_name        = l.check_name,
        domain            = l.domain,
        severity          = l.severity,
        escalation_tier   = l.escalation_tier,
        check_status      = l.check_status,
        check_value       = l.check_value,
        baseline_threshold = l.baseline_threshold,
        detects           = l.detects,
        last_evaluated_utc = l.snapshot_time,
        severity_rank     = CASE l.severity WHEN N'Emergency' THEN 1 WHEN N'Critical' THEN 2 WHEN N'Warning' THEN 3 ELSE 4 END,
        l.check_id
    FROM @latest l
    WHERE l.check_status IN ('WARNING', 'CRITICAL')
    ORDER BY severity_rank ASC, l.canon_ref ASC;

    -- =========================================================================
    -- RESULT SET 3 — remediations in the lookback window with their outcomes.
    -- =========================================================================
    IF @ResultSetFilter IS NULL OR @ResultSetFilter = 3
    SELECT
        sql_instance    = ra.sql_instance,
        audit_id        = ra.audit_id,
        action_code     = ra.action_code,
        tier            = ra.tier,
        trigger_ref     = ra.trigger_ref,
        outcome         = ra.outcome,
        actor           = ra.actor,
        started_utc     = ra.started_utc,
        completed_utc   = ra.completed_utc,
        duration_ms     = DATEDIFF(MILLISECOND, ra.started_utc, ISNULL(ra.completed_utc, @generated_utc)),
        error_text      = ra.error_text
    FROM adba.remediation_audit ra
    WHERE ra.sql_instance = @sql_instance
      AND ra.started_utc >= DATEADD(HOUR, -@RemediationLookbackHours, @generated_utc)
      -- 'success' without an end time means approved or queued. What happened then has its own row.
      AND NOT (ra.outcome = N'success' AND ra.completed_utc IS NULL AND ra.change_id IS NOT NULL)
    ORDER BY ra.started_utc DESC;

    -- =========================================================================
    -- RESULT SET 4 — pending approvals / RFCs (APPROVAL-tier requests awaiting a
    -- human decision), oldest-waiting first.
    -- =========================================================================
    IF @ResultSetFilter IS NULL OR @ResultSetFilter = 4
    SELECT
        sql_instance    = @sql_instance,
        approval_id     = a.approval_id,
        incident_id     = a.incident_id,
        action_code     = a.action_code,
        incident_summary = i.summary,
        incident_severity = i.severity,
        requested_utc   = a.requested_utc,
        expires_utc     = a.expires_utc,
        waiting_minutes = DATEDIFF(MINUTE, a.requested_utc, @generated_utc)
    FROM adba.approval a
    LEFT JOIN adba.incident i
        ON i.incident_id = a.incident_id
    WHERE a.status = N'pending'
    ORDER BY a.requested_utc ASC;

    -- =========================================================================
    -- RESULT SET 5 — baseline maturity % (ADR-012 adaptive metrics coverage).
    -- Denominator = enabled adaptive metrics x their configured grain (instance-
    -- level = 1 grain; per-database = every currently ONLINE user database).
    -- Numerator = grains with a computed adba.metric_baseline row whose
    -- sample_count has crossed @MatureSampleThreshold. No adaptive metrics
    -- configured is reported as 0 grains / 0%, not divide-by-zero.
    -- =========================================================================
    IF @ResultSetFilter IS NULL OR @ResultSetFilter = 5
    BEGIN
        DECLARE @grain TABLE (metric_key NVARCHAR(128) NOT NULL, database_name NVARCHAR(128) NOT NULL DEFAULT (N''));

        INSERT INTO @grain (metric_key, database_name)
        SELECT bm.metric_key, N''
        FROM adba.baseline_metric bm
        WHERE bm.enabled = 1 AND bm.is_per_database = 0;

        INSERT INTO @grain (metric_key, database_name)
        SELECT bm.metric_key, d.name
        FROM adba.baseline_metric bm
        CROSS JOIN (
            SELECT name FROM adba.vw_user_database
            WHERE state_desc = N'ONLINE' AND is_secondary = 0
              AND (@Database IS NULL OR name = @Database)
        ) AS d
        WHERE bm.enabled = 1 AND bm.is_per_database = 1;

        DECLARE @grain_total INT = (SELECT COUNT(*) FROM @grain);
        DECLARE @grain_mature INT =
            (SELECT COUNT(*)
             FROM @grain g
             WHERE EXISTS (
                 SELECT 1 FROM adba.metric_baseline mb
                 WHERE mb.metric_key = g.metric_key
                   AND mb.sql_instance = @sql_instance
                   AND mb.database_name = g.database_name
                   AND mb.sample_count >= @MatureSampleThreshold
             ));

        SELECT
            sql_instance         = @sql_instance,
            adaptive_metrics_configured = (SELECT COUNT(*) FROM adba.baseline_metric WHERE enabled = 1),
            baseline_grains_total   = @grain_total,
            baseline_grains_mature  = @grain_mature,
            baseline_maturity_pct   = CASE WHEN @grain_total = 0 THEN CONVERT(DECIMAL(5,1), 0.0)
                                            ELSE CONVERT(DECIMAL(5,1), 100.0 * @grain_mature / @grain_total) END,
            mature_sample_threshold = @MatureSampleThreshold;
    END;

    -- =========================================================================
    -- RESULT SET 6 — notification / queue health.
    --   * outbound_message: pending backlog age + failed/skipped counts (egress). Summaries for
    --     the central server are not alerts and are not counted.
    --   * sqlwatch_meta_action_queue: pending/stuck ingress items + oldest age.
    -- "Stuck" ingress = queued more than @RemediationLookbackHours ago and still
    -- not OK/FAILED/ERROR (i.e. never picked up) — same lookback knob, no new param.
    -- =========================================================================
    IF @ResultSetFilter IS NULL OR @ResultSetFilter = 6
    SELECT
        sql_instance                 = @sql_instance,
        outbound_pending_count       = (SELECT COUNT(*) FROM adba.outbound_message WHERE sql_instance = @sql_instance AND channel <> N'ROLLUP' AND exec_status = N'pending'),
        outbound_oldest_pending_age_min =
            (SELECT DATEDIFF(MINUTE, MIN(created_utc), @generated_utc)
             FROM adba.outbound_message WHERE sql_instance = @sql_instance AND channel <> N'ROLLUP' AND exec_status = N'pending'),
        outbound_failed_count        = (SELECT COUNT(*) FROM adba.outbound_message WHERE sql_instance = @sql_instance AND channel <> N'ROLLUP' AND exec_status = N'failed'),
        outbound_skipped_count       = (SELECT COUNT(*) FROM adba.outbound_message WHERE sql_instance = @sql_instance AND channel <> N'ROLLUP' AND exec_status = N'skipped'),
        queue_pending_count          = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE sql_instance = @sql_instance AND (exec_status IS NULL OR exec_status = N'PROCESSING' OR exec_status = N'RETRYING')),
        queue_stuck_count            = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue
                                         WHERE sql_instance = @sql_instance
                                           AND (exec_status IS NULL OR exec_status = N'PROCESSING' OR exec_status = N'RETRYING')
                                           AND time_queued < DATEADD(HOUR, -@RemediationLookbackHours, @generated_utc)
                                           -- a fix waiting for its maintenance window is not stuck
                                           AND NOT EXISTS (SELECT 1 FROM adba.ufn_approved_action_wait(action_exec, sql_instance, CONVERT(DATETIME2(0), SYSDATETIME())) w
                                                           WHERE w.must_wait = 1 AND w.next_open_utc IS NOT NULL)),
        queue_failed_count           = (SELECT COUNT(*) FROM dbo.sqlwatch_meta_action_queue WHERE sql_instance = @sql_instance AND (exec_status = N'FAILED' OR exec_status = N'ERROR'));

    -- =========================================================================
    -- RESULT SET 7 — gaps in aDBA's own monitoring; empty when all is well.
    --   * baseline: an enabled metric with no sample in the last two days
    --   * delivery: alerts are waiting and nothing is sending them, or sending fails
    --   * central: this server should report to a central server and has not for 30 minutes
    --   * quiet: a quiet period is open, so alerts are held back
    --   * accepted: a finding someone accepted, so it is not in the score or the findings
    --   * restore: a database is too big for the test restores that are switched on
    -- =========================================================================
    IF @ResultSetFilter IS NULL OR @ResultSetFilter = 7
    BEGIN
        DECLARE @sender_utc DATETIME2 (3) =
            TRY_CONVERT(DATETIME2 (3), (SELECT config_value FROM adba.config WHERE config_key = N'notify_sender_last_run_utc'), 126);

        SELECT sql_instance = @sql_instance, gap = CONVERT(NVARCHAR (32), g.gap), detail = CONVERT(NVARCHAR (400), g.detail)
        FROM
        (
            SELECT gap = N'baseline', detail = CONCAT(N'No data for baseline ', bm.metric_key, N' in the last two days.')
            FROM adba.baseline_metric bm
            WHERE bm.enabled = 1 AND bm.source_object = N'adba.metric_sample'
              AND NOT EXISTS (SELECT 1 FROM adba.metric_sample s
                              WHERE s.metric_key = bm.metric_key AND s.sql_instance = @sql_instance
                                AND s.sample_value IS NOT NULL AND s.snapshot_time > DATEADD(DAY, -2, @generated_utc))
            UNION ALL
            SELECT N'delivery', CASE WHEN @sender_utc IS NULL THEN N'Alerts are waiting, and the notification sender has never run.'
                                     ELSE CONCAT(N'Alerts are waiting, and the notification sender last ran at ',
                                                 CONVERT(NVARCHAR (16), @sender_utc, 120), N' UTC.') END
            WHERE (@sender_utc IS NULL OR @sender_utc < DATEADD(MINUTE, -30, @generated_utc))
              AND EXISTS (SELECT 1 FROM adba.outbound_message
                          WHERE exec_status = N'pending' AND digest_batch IS NULL AND channel <> N'ROLLUP'
                            AND created_utc < DATEADD(MINUTE, -30, @generated_utc))
            UNION ALL
            SELECT N'delivery', CONCAT(channel, N': ', COUNT(*), N' message(s) failing. Last error: ', LEFT(MAX(last_error), 250))
            FROM adba.outbound_message
            WHERE exec_status IN (N'pending', N'failed') AND retry_count > 0 AND created_utc > DATEADD(DAY, -1, @generated_utc)
              AND channel <> N'ROLLUP'
            GROUP BY channel
            UNION ALL
            SELECT N'central', CONCAT(N'The central server is not receiving this server''s summaries. ',
                                      CASE WHEN r.last_error IS NOT NULL THEN CONCAT(N'Last error: ', LEFT(r.last_error, 250))
                                           ELSE N'Check that the sender is running and set up for the central server.' END)
            FROM (SELECT last_sent = MAX(CASE WHEN exec_status = N'sent' THEN sent_utc END),
                         last_error = MAX(CASE WHEN exec_status <> N'sent' THEN last_error END)
                  FROM adba.outbound_message
                  WHERE sql_instance = @sql_instance AND channel = N'ROLLUP') r
            WHERE (SELECT config_value FROM adba.config WHERE config_key = N'node_role') = N'agent'
              AND ISNULL(r.last_sent, '19000101') < DATEADD(MINUTE, -30, @generated_utc)
            UNION ALL
            SELECT N'quiet', CONCAT(N'A quiet period is open, so only Emergency alerts are sent: ', w.name)
            FROM adba.ufn_window_resolve(CONVERT(DATETIME2 (0), SYSDATETIME()), NULL, N'instance') r
            JOIN adba.maintenance_window w ON w.window_id = r.quiet_window_id
            UNION ALL
            SELECT N'restore', CONCAT(N'Test restores skip ', name, N': ', size_mb / 1024, N' GB is over the limit in adba.config restore_test_max_gb.')
            FROM adba.vw_restore_test_status WHERE is_too_big = 1
            UNION ALL
            SELECT N'accepted', CONCAT(N'Accepted until ', CONVERT(NVARCHAR (10), ar.expires_utc, 120), N' by ', ar.accepted_by, N': ',
                                       ISNULL(ar.check_name, ar.canon_ref), N'. Reason: ', LEFT(ar.reason, 200))
            FROM adba.vw_accepted_risk ar
            JOIN dbo.sqlwatch_meta_check mc ON mc.sql_instance = @sql_instance AND mc.check_id = ar.check_id
        ) AS g
        ORDER BY g.gap DESC, g.detail;
    END;
END;
GO
