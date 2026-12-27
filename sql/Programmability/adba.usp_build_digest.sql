-- =============================================================================
-- adba.usp_build_digest — the morning report: one email a day that says where the server stands.
-- =============================================================================
-- In this order, because the reader may stop at any point:
--   1. what waits for a decision       pending approvals, with a link to each
--   2. open problems                   adba.usp_health_report, worst first, at most 15
--   3. what aDBA did                   changes that ended in the last 24 hours, failures one by one
--   4. what is planned                 changes that wait for their maintenance window
--   5. other servers                   on a central server: any that stopped or have problems
--   6. notices                         the Info notices since the last report (canon §3: digest only)
--   7. what aDBA does not cover        adba.usp_health_report, result set 7
-- It is sent on a quiet day too: "nothing is wrong" is news, and a missing email is a warning.
--
-- The Info notices are waiting as EMAIL rows with a digest_batch date. The report lists them and
-- marks them 'suppressed', so the sender never posts them one by one.
--
-- adba.usp_send_due_reports runs this at the hour in adba.config morning_email_hour. Run it by
-- hand to get the report now. One report per @batch_date: a second run does nothing.
--
--   @batch_date  the day of the report (default: today, server time)
--   @debug       1 = print the report's lines as JSON and write nothing
--
-- SECURITY (ADR-010): no secrets. adba.change_request.context stays out: it can hold query text.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_build_digest]
    @batch_date DATE = NULL,
    @debug      BIT  = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @now DATETIME2 (3) = SYSUTCDATETIME(),
            @offset INT = DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME()),
            @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName'));
    SET @batch_date = ISNULL(@batch_date, CONVERT(DATE, SYSDATETIME()));

    DECLARE @dedup_key NVARCHAR (256) = CONCAT(@inst, N'|DIGEST|', CONVERT(NVARCHAR (10), @batch_date, 23));
    IF @debug = 0 AND EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance = @inst AND dedup_key = @dedup_key)
        RETURN;

    -- INSERT ... EXEC needs the exact columns of each result set.
    CREATE TABLE #adba_digest_score
    (
        sql_instance     VARCHAR (32), generated_utc DATETIME2 (3), health_score INT, health_grade CHAR (1),
        emergency_count  INT, critical_count INT, warning_count INT, info_count INT, checks_evaluated INT
    );
    INSERT INTO #adba_digest_score
    EXEC adba.usp_health_report @ResultSetFilter = 1;

    CREATE TABLE #adba_digest_findings
    (
        sql_instance VARCHAR (32), canon_ref VARCHAR (8), check_name NVARCHAR (256), domain CHAR (1),
        severity NVARCHAR (12), escalation_tier NVARCHAR (12), check_status VARCHAR (15),
        check_value REAL, baseline_threshold REAL, detects NVARCHAR (512),
        last_evaluated_utc DATETIME2 (0), severity_rank INT, check_id BIGINT
    );
    INSERT INTO #adba_digest_findings
    EXEC adba.usp_health_report @ResultSetFilter = 2;

    CREATE TABLE #adba_digest_gaps (sql_instance VARCHAR (32), gap NVARCHAR (32), detail NVARCHAR (400));
    INSERT INTO #adba_digest_gaps
    EXEC adba.usp_health_report @ResultSetFilter = 7;

    DECLARE @line TABLE (n INT IDENTITY (1, 1) PRIMARY KEY, section NVARCHAR (200), tone NVARCHAR (16), title NVARCHAR (600), detail NVARCHAR (2000), link NVARCHAR (400));

    -- 1. Decisions.
    DECLARE @waiting INT;
    INSERT INTO @line (section, tone, title, detail, link)
    SELECT N'Waiting for your decision', CASE WHEN i.severity IN (N'Emergency', N'Critical') THEN N'critical' ELSE N'warning' END,
           CONCAT(t.title, N': ' + cr.target_ref),
           CONCAT(N'Asked ', CONVERT(NVARCHAR (16), DATEADD(MINUTE, @offset, a.requested_utc), 120),
                  N', expires ', CONVERT(NVARCHAR (16), DATEADD(MINUTE, @offset, a.expires_utc), 120), N'. ', cr.risk_summary),
           ISNULL(N'/changes/view?id=' + CONVERT(NVARCHAR (20), cr.change_id), N'/changes')
    FROM adba.approval a
    LEFT JOIN adba.incident i ON i.incident_id = a.incident_id
    OUTER APPLY (SELECT TOP (1) c.change_id, c.target_ref, c.risk_summary FROM adba.change_request c WHERE c.approval_id = a.approval_id ORDER BY c.change_id DESC) cr
    CROSS APPLY adba.ufn_action_title(a.action_code) t
    WHERE a.status = N'pending' AND a.expires_utc > @now
    ORDER BY a.requested_utc;
    SET @waiting = @@ROWCOUNT;

    -- 2. Problems.
    DECLARE @problems INT = (SELECT COUNT(*) FROM #adba_digest_findings);
    INSERT INTO @line (section, tone, title, detail)
    SELECT TOP (15) N'Open problems',
           CASE f.severity WHEN N'Emergency' THEN N'critical' WHEN N'Critical' THEN N'critical' WHEN N'Warning' THEN N'warning' ELSE N'none' END,
           ISNULL(t.title, f.canon_ref), COALESCE(NULLIF(r.reading, N''), f.detects)
    FROM #adba_digest_findings f
    CROSS APPLY adba.ufn_plain_title(f.check_name) t
    CROSS APPLY adba.ufn_check_reading(f.canon_ref, f.check_value) r
    ORDER BY f.severity_rank, f.canon_ref, f.check_name;
    IF @problems = 0
        INSERT INTO @line (section, tone, title) VALUES (N'Open problems', N'none', N'None found');
    IF @problems > 15
        INSERT INTO @line (section, tone, title, link) VALUES (N'Open problems', N'none', CONCAT(@problems - 15, N' more in aDBA'), N'/');

    -- 3. Work done. Routine work is counted per kind; a failure always gets its own line.
    DECLARE @ended TABLE (change_id BIGINT PRIMARY KEY, title NVARCHAR (300), outcome NVARCHAR (16), target NVARCHAR (512), note NVARCHAR (1000), closed_utc DATETIME2 (3));
    INSERT INTO @ended (change_id, title, outcome, target, note, closed_utc)
    SELECT cr.change_id, t.title, cr.closed_outcome, NULLIF(cr.target_ref, N''), cr.closed_note, cr.closed_utc
    FROM adba.change_request cr
    CROSS APPLY adba.ufn_action_title(cr.action_code) t
    WHERE cr.sql_instance = @inst AND cr.closed_utc > DATEADD(DAY, -1, @now);

    INSERT INTO @line (section, tone, title, detail, link)
    SELECT TOP (10) N'What aDBA did in the last 24 hours', N'warning', CONCAT(N'Failed: ', title, N': ' + target), LEFT(note, 400),
           CONCAT(N'/changes/view?id=', change_id)
    FROM @ended WHERE outcome = N'failed' ORDER BY closed_utc DESC;
    INSERT INTO @line (section, tone, title, detail, link)
    SELECT N'What aDBA did in the last 24 hours', CASE g.outcome WHEN N'implemented' THEN N'ok' ELSE N'none' END,
           CONCAT(CASE g.outcome WHEN N'implemented' THEN N'' WHEN N'rejected' THEN N'Denied: ' WHEN N'cancelled' THEN N'Cancelled or expired: ' ELSE g.outcome + N': ' END,
                  g.title, CASE WHEN g.n > 1 THEN CONCAT(N' (', g.n, N' times)') END),
           CASE WHEN g.targets > 5 THEN CONCAT(g.names, N' and ', g.targets - 5, N' more') ELSE g.names END, N'/activity'
    FROM (SELECT d.title, d.outcome, n = SUM(d.n), targets = COUNT(d.target),
                 names = STRING_AGG(CONVERT(NVARCHAR (MAX), CASE WHEN d.rn <= 5 THEN d.target END), N', ') WITHIN GROUP (ORDER BY d.rn)
          FROM (SELECT title, outcome, target, n = COUNT(*),
                       rn = ROW_NUMBER() OVER (PARTITION BY title, outcome ORDER BY CASE WHEN target IS NULL THEN 1 ELSE 0 END, target)
                FROM @ended WHERE outcome <> N'failed' GROUP BY title, outcome, target) d
          GROUP BY d.title, d.outcome) g
    ORDER BY CASE g.outcome WHEN N'implemented' THEN 1 ELSE 2 END, g.title;
    IF NOT EXISTS (SELECT 1 FROM @ended)
        INSERT INTO @line (section, tone, title) VALUES (N'What aDBA did in the last 24 hours', N'none', N'No changes were needed');

    -- 4. Work planned.
    INSERT INTO @line (section, tone, title, detail, link)
    SELECT TOP (10) N'Planned', N'none', CONCAT(t.title, N': ' + NULLIF(cr.target_ref, N'')),
           CASE WHEN cr.approval_id IS NOT NULL THEN N'Approved. Runs in the next maintenance window.' ELSE N'Runs in the next maintenance window.' END,
           CONCAT(N'/changes/view?id=', cr.change_id)
    FROM adba.change_request cr
    CROSS APPLY adba.ufn_action_title(cr.action_code) t
    WHERE cr.sql_instance = @inst AND cr.state = N'scheduled'
    ORDER BY cr.change_id;

    -- 5. The other servers, on a central server.
    INSERT INTO @line (section, tone, title, detail)
    SELECT TOP (20) N'Other servers',
           CASE WHEN f.monitoring_status IN (N'stopped', N'checks_stopped') OR f.worst_severity IN (N'Emergency', N'Critical') THEN N'critical'
                WHEN f.worst_severity = N'Warning' THEN N'warning' ELSE N'none' END,
           f.display_name,
           CASE f.monitoring_status WHEN N'stopped' THEN CONCAT(N'Has not reported since ', ISNULL(CONVERT(NVARCHAR (16), DATEADD(MINUTE, @offset, f.last_heartbeat_utc), 120), N'it was added'), N'.')
                                    WHEN N'checks_stopped' THEN N'Reports, but its checks have stopped.'
                                    WHEN N'pending_approval' THEN N'Waits to be added.'
                                    ELSE CONCAT(N'Score ', f.health_score, N'/100. ', f.critical_count + f.emergency_count, N' critical, ', f.warning_count, N' warning. ',
                                                f.pending_approvals, N' waiting for a decision.') END
    FROM adba.vw_fleet_status f
    WHERE (SELECT config_value FROM adba.config WHERE config_key = N'node_role') = N'central' AND f.sql_instance <> @inst
    ORDER BY f.status_rank, f.health_score, f.display_name;

    -- 6. Notices, including those about another server that this one watches.
    DECLARE @notice TABLE (outbound_id BIGINT PRIMARY KEY, sql_instance VARCHAR (32), subject NVARCHAR (400), created_utc DATETIME2 (3));
    INSERT INTO @notice (outbound_id, sql_instance, subject, created_utc)
    SELECT outbound_id, sql_instance, subject, created_utc
    FROM adba.outbound_message
    WHERE digest_batch <= @batch_date AND escalation_tier = N'Info' AND exec_status = N'pending';
    DECLARE @notices INT = @@ROWCOUNT;
    INSERT INTO @line (section, tone, title)
    SELECT N'Notices', N'none', x.subject
    FROM (SELECT TOP (20) subject = REPLACE(subject, N'[Info] ', N''), created_utc, outbound_id FROM @notice ORDER BY created_utc DESC, outbound_id DESC) x
    ORDER BY x.created_utc, x.outbound_id;
    IF @notices > 20
        INSERT INTO @line (section, tone, title) VALUES (N'Notices', N'none', CONCAT(@notices - 20, N' older'));

    -- 7. Gaps. A new server has a dozen metrics with no data yet, so those get three lines at most. Every other gap gets its own line.
    INSERT INTO @line (section, tone, title)
    SELECT CASE g.gap WHEN N'accepted' THEN N'Accepted risks' ELSE N'Not covered right now' END, CASE g.gap WHEN N'accepted' THEN N'none' ELSE N'warning' END,
           CASE WHEN g.gap = N'baseline' AND g.rn = 3 AND g.n > 3 THEN CONCAT(N'No data for ', g.n - 2, N' more baselines in the last two days.') ELSE g.detail END
    FROM (SELECT gap, detail, rn = ROW_NUMBER() OVER (PARTITION BY gap ORDER BY detail), n = COUNT(*) OVER (PARTITION BY gap) FROM #adba_digest_gaps) g
    WHERE g.gap <> N'baseline' OR g.rn <= 3
    ORDER BY CASE g.gap WHEN N'accepted' THEN 2 ELSE 1 END, g.gap, g.rn;

    DECLARE @items NVARCHAR (MAX) = (SELECT section, tone, title, detail, link FROM @line ORDER BY n FOR JSON PATH);
    IF @debug = 1 BEGIN PRINT @items; RETURN; END;

    DECLARE @score NVARCHAR (40), @critical INT, @subject NVARCHAR (400), @intro NVARCHAR (1000);
    SELECT @score = CONCAT(health_score, N'/100 (', health_grade, N')'), @critical = critical_count + emergency_count,
           @intro = CONCAT(N'Health score: ', health_score, N'/100 (', health_grade, N'). ', critical_count + emergency_count, N' critical, ', warning_count, N' warning. ',
                           checks_evaluated, N' checks looked at. Times are server time.')
    FROM #adba_digest_score;
    SET @subject = CONCAT((SELECT label FROM adba.ufn_server_label(@inst)), N' morning report: ', @score, N', ' + CONVERT(NVARCHAR (10), NULLIF(@critical, 0)) + N' critical',
                          N', ' + CONVERT(NVARCHAR (10), NULLIF(@waiting, 0)) + N' waiting for you');
    DECLARE @heading NVARCHAR (400) = CONCAT(N'Morning report, ', CONVERT(NVARCHAR (11), @batch_date, 106));

    BEGIN TRANSACTION;
    EXEC adba.usp_queue_report_email @dedup_key = @dedup_key, @subject = @subject, @heading = @heading, @intro = @intro, @items = @items,
         @footer = N'Change when this arrives, or turn it off, under Settings, Alerts.';
    UPDATE o SET exec_status = N'suppressed'
    FROM adba.outbound_message o JOIN @notice n ON n.outbound_id = o.outbound_id;
    COMMIT TRANSACTION;
END;
GO
