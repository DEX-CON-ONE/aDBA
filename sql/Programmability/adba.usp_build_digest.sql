-- =============================================================================
-- adba.usp_build_digest — the daily digest email = health header + Info rollup
-- (ADR-007), and the daily report.
-- =============================================================================
-- Info-tier notifications are NOT sent individually (canon §3: "daily digest only").
-- usp_process_notifications spools them as low-priority EMAIL rows tagged with a
-- digest_batch DATE and exec_status='pending'. This proc, run once a day (an Agent job),
-- GROUPS every pending digest_batch row up to that day (an Info notice raised after yesterday's
-- digest belongs in today's) into ONE rendered EMAIL outbound row
-- (the digest) and marks the constituent rows 'suppressed' so the sender does not post
-- them individually. The single digest row is then drained by the sender like any other.
--
-- The digest is the DAILY REPORT, not just an Info rollup. Every
-- digest body is prefixed with a compact health-score header (score/grade + severity
-- counts, sourced from adba.usp_health_report result sets 1 and 2 — the SAME numbers
-- an operator sees running the report by hand) followed by up to 5 top open findings
-- (worst severity first). This means a digest now builds for the LOCAL instance EVERY
-- run, even on a quiet day with zero pending Info items — a quiet day is itself useful
-- information ("still green"), not a reason to skip the email. usp_health_report reads
-- SERVERPROPERTY('ServerName') (it always reports on the instance the proc runs on),
-- so the header can only ever describe the LOCAL instance; the existing per-instance
-- Info-rollup loop is kept as-is for forward compatibility with a future fleet-rollup
-- consumer of this queue (v1 is single-instance per product DB — ADR-003).
--
-- INPUTS:
--   @batch_date  the digest day to build (defaults to today UTC).
--   @debug       1 = PRINT the rollup and do not write the digest row.
--
-- Idempotent: a digest for a (instance, batch_date) already built (its constituents are
-- 'suppressed', or a digest row with this dedup_key already exists) is not rebuilt.
-- SECURITY (ADR-010): no secrets; only shapes a body + leaves it for the sender.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_build_digest]
    @batch_date DATE = NULL,
    @debug      BIT  = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @batch_date IS NULL SET @batch_date = CONVERT(DATE, SYSUTCDATETIME());

    DECLARE @local_inst VARCHAR (32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    -- -------------------------------------------------------------------------
    -- The health-score header + top-5 findings, sourced from usp_health_report's
    -- result sets 1 (score) and 2 (open findings), via its @ResultSetFilter so we
    -- read exactly the two we need without paying for sets 3-6. #adba_digest_score
    -- / #adba_digest_findings match those result sets' exact column shape (INSERT
    -- ... EXEC requires an exact match).
    -- -------------------------------------------------------------------------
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

    DECLARE @score_line NVARCHAR (MAX) = N'';
    IF EXISTS (SELECT 1 FROM #adba_digest_score)
    BEGIN
        SELECT @score_line =
            CONCAT(N'Health score: ', health_score, N'/100 (', health_grade, N') — ',
                   emergency_count, N' emergency, ', critical_count, N' critical, ',
                   warning_count, N' warning, ', info_count, N' info.')
        FROM #adba_digest_score;
    END;

    DECLARE @top_findings NVARCHAR (MAX) =
    (
        SELECT TOP (5) STRING_AGG(CONCAT(N'- [', severity, N'] ', canon_ref, N' ', check_name), CHAR(10))
               WITHIN GROUP (ORDER BY severity_rank ASC, canon_ref ASC)
        FROM (SELECT TOP (5) * FROM #adba_digest_findings ORDER BY severity_rank ASC, canon_ref ASC) f
    );
    IF @top_findings IS NULL SET @top_findings = N'No open Warning/Critical/Emergency findings.';

    DECLARE @header NVARCHAR (MAX) =
        CONCAT(@score_line, CHAR(10), CHAR(10), N'Top findings:', CHAR(10), @top_findings);

    -- What aDBA itself is failing to watch or deliver.
    CREATE TABLE #adba_digest_gaps (sql_instance VARCHAR (32), gap NVARCHAR (32), detail NVARCHAR (400));
    INSERT INTO #adba_digest_gaps
    EXEC adba.usp_health_report @ResultSetFilter = 7;
    IF EXISTS (SELECT 1 FROM #adba_digest_gaps)
        SELECT @header = CONCAT(@header, CHAR(10), CHAR(10), N'Gaps in monitoring:', CHAR(10),
                                STRING_AGG(CONVERT(NVARCHAR (MAX), CONCAT(N'- ', detail)), CHAR(10)))
        FROM #adba_digest_gaps;

    -- Per-instance digests so a fleet stays per-node grouped (see header note above
    -- re: v1 single-instance scope of the health header itself).
    DECLARE @inst VARCHAR (32);
    DECLARE @body NVARCHAR (MAX);
    DECLARE i CURSOR LOCAL FAST_FORWARD FOR
        SELECT sql_instance FROM
        (
            -- Every instance with a pending Info rollup...
            SELECT DISTINCT sql_instance
            FROM adba.outbound_message
            WHERE digest_batch <= @batch_date
              AND escalation_tier = N'Info'
              AND exec_status = N'pending'
            UNION
            -- ...plus the local instance always, so a quiet day still gets its
            -- health-score header (the digest is also the daily report).
            SELECT @local_inst
        ) AS candidates;
    OPEN i; FETCH NEXT FROM i INTO @inst;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        DECLARE @count INT =
            (SELECT COUNT(*) FROM adba.outbound_message
             WHERE sql_instance = @inst AND digest_batch <= @batch_date
               AND escalation_tier = N'Info' AND exec_status = N'pending');

        DECLARE @dedup_key NVARCHAR (256) =
            CONCAT_WS(N'|', @inst, N'DIGEST', CONVERT(NVARCHAR(10), @batch_date, 23));

        -- Idempotent: skip if this instance's digest for this day was already built
        -- (a prior run already inserted a row with this dedup_key).
        IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance = @inst AND dedup_key = @dedup_key)
        BEGIN
            FETCH NEXT FROM i INTO @inst;
            CONTINUE;
        END;

        -- Build the rollup body: one line per constituent subject (empty when @count = 0).
        DECLARE @rollup NVARCHAR (MAX) =
        (
            SELECT STRING_AGG(CONVERT(NVARCHAR (MAX), CONCAT(N'- ', o.subject)), CHAR(10))
                   WITHIN GROUP (ORDER BY o.created_utc)
            FROM (SELECT TOP (50) subject, created_utc FROM adba.outbound_message o
            WHERE o.sql_instance = @inst AND o.digest_batch <= @batch_date
              AND o.escalation_tier = N'Info' AND o.exec_status = N'pending'
            ORDER BY o.created_utc DESC) o
        );
        IF @count > 50 SET @rollup = CONCAT(@rollup, CHAR(10), N'... and ', @count - 50, N' older.');

        -- The health header is a LOCAL-instance fact; a fleet-rollup consumer of a
        -- different instance's Info items gets the rollup section only (no header
        -- it cannot vouch for — see the proc header note on usp_health_report scope).
        IF @inst = @local_inst
        BEGIN
            IF @count > 0
                SET @body = CONCAT(@header, CHAR(10), CHAR(10), N'Info notices since the last report:', CHAR(10), @rollup);
            ELSE
                SET @body = @header;
        END
        ELSE
        BEGIN
            SET @body = @rollup;
        END;

        DECLARE @subject NVARCHAR (400) =
            CONCAT(N'[Info] aDBA daily report — ', @inst, N' — ',
                   CONVERT(NVARCHAR(10), @batch_date, 23),
                   CASE WHEN @inst = @local_inst AND EXISTS (SELECT 1 FROM #adba_digest_score)
                        THEN CONCAT(N' — score ', (SELECT health_score FROM #adba_digest_score), N'/100')
                        ELSE N'' END,
                   N' (', @count, N' info item(s))');

        IF @debug = 1
        BEGIN
            PRINT CONCAT(N'[digest] ', @inst, N' ', @batch_date, N' items=', @count);
            PRINT @body;
        END
        ELSE IF @body IS NOT NULL
        BEGIN
            DECLARE @payload NVARCHAR (MAX) =
                (SELECT rendered_payload FROM adba.ufn_render_channel_payload(
                    N'EMAIL', N'Info', @subject, @body, NULL, NULL, NULL, @dedup_key));

            INSERT INTO adba.outbound_message
                (sql_instance, channel, severity, escalation_tier, dedup_key,
                 subject, body_md, rendered_payload, exec_status, created_utc)
            VALUES
                (@inst, N'EMAIL', N'Info', N'Info', @dedup_key,
                 @subject, @body, @payload, N'pending', SYSUTCDATETIME());

            -- Mark constituents suppressed so they are never sent individually.
            IF @count > 0
                UPDATE adba.outbound_message
                    SET exec_status = N'suppressed'
                WHERE sql_instance = @inst AND digest_batch <= @batch_date
                  AND escalation_tier = N'Info' AND exec_status = N'pending';
        END;

        SET @body = NULL;
        FETCH NEXT FROM i INTO @inst;
    END;
    CLOSE i; DEALLOCATE i;
END;
GO
