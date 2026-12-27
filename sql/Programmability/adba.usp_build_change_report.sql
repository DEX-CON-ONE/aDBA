-- =============================================================================
-- adba.usp_build_change_report — every change in a period, in one email.
-- =============================================================================
-- For the person who has to answer "what changed on this server, and who agreed to it?".
-- Changes a person decided about are listed one by one, with who and when. Routine automatic
-- work is counted per kind, but its failures are listed. Nothing is sent when nothing changed.
--
-- adba.usp_send_due_reports runs this once a week, on the day in adba.config change_report_day.
-- Run it by hand for any period of up to 92 days:
--   EXEC adba.usp_build_change_report @last_day = '2026-06-30', @days = 30;
--
--   @last_day  last day covered, server time (default: yesterday)
--   @days      number of days covered (default 7)
--
-- SECURITY (ADR-010): adba.change_request.context stays out: it can hold query text.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_build_change_report]
    @last_day DATE = NULL,
    @days     INT  = 7
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @days IS NULL OR @days < 1 OR @days > 92 THROW 50030, 'The period must be 1 to 92 days.', 1;
    DECLARE @offset INT = DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME()),
            @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName'));
    SET @last_day = ISNULL(@last_day, DATEADD(DAY, -1, CONVERT(DATE, SYSDATETIME())));
    DECLARE @first_day DATE = DATEADD(DAY, 1 - @days, @last_day);
    DECLARE @from DATETIME2 (3) = DATEADD(MINUTE, -@offset, CONVERT(DATETIME2 (3), @first_day)),
            @to   DATETIME2 (3) = DATEADD(MINUTE, -@offset, CONVERT(DATETIME2 (3), DATEADD(DAY, 1, @last_day)));

    DECLARE @dedup_key NVARCHAR (256) = CONCAT(@inst, N'|CHANGES|', CONVERT(NVARCHAR (10), @last_day, 23), N'|', @days);
    IF EXISTS (SELECT 1 FROM adba.outbound_message WHERE sql_instance = @inst AND dedup_key = @dedup_key) RETURN;

    DECLARE @c TABLE (change_id BIGINT PRIMARY KEY, title NVARCHAR (300), target NVARCHAR (512), outcome NVARCHAR (16), by_person BIT,
                      asked_by NVARCHAR (128), reason NVARCHAR (1000), decided_by NVARCHAR (128), decided_utc DATETIME2 (3), closed_utc DATETIME2 (3), note NVARCHAR (1000));
    INSERT INTO @c (change_id, title, target, outcome, by_person, asked_by, reason, decided_by, decided_utc, closed_utc, note)
    SELECT cr.change_id, t.title, NULLIF(cr.target_ref, N''), cr.closed_outcome,
           CASE WHEN cr.approval_id IS NOT NULL OR ISNULL(cr.requested_by, N'system') <> N'system' THEN 1 ELSE 0 END,
           NULLIF(REPLACE(cr.requested_by, N'approver:', N''), N'system'), NULLIF(cr.request_reason, N''),
           REPLACE(REPLACE(a.approver, N'approver:', N''), N'magic-link', N'the emailed link'), a.decided_utc, cr.closed_utc, NULLIF(cr.closed_note, N'')
    FROM adba.change_request cr
    LEFT JOIN adba.approval a ON a.approval_id = cr.approval_id AND a.decided_utc IS NOT NULL
    CROSS APPLY adba.ufn_action_title(cr.action_code) t
    WHERE cr.sql_instance = @inst AND cr.closed_utc >= @from AND cr.closed_utc < @to;

    DECLARE @total INT, @done INT, @failed INT, @person INT;
    SELECT @total = COUNT(*), @done = COUNT(CASE WHEN outcome = N'implemented' THEN 1 END), @failed = COUNT(CASE WHEN outcome = N'failed' THEN 1 END),
           @person = COUNT(CASE WHEN by_person = 1 THEN 1 END)
    FROM @c;
    IF @total = 0 RETURN;

    DECLARE @line TABLE (n INT IDENTITY (1, 1) PRIMARY KEY, section NVARCHAR (200), tone NVARCHAR (16), title NVARCHAR (600), detail NVARCHAR (2000), link NVARCHAR (400));

    INSERT INTO @line (section, tone, title, detail, link)
    SELECT TOP (100) N'Changes a person decided about',
           CASE outcome WHEN N'implemented' THEN N'ok' WHEN N'failed' THEN N'warning' ELSE N'none' END,
           CONCAT(CASE outcome WHEN N'implemented' THEN N'' WHEN N'failed' THEN N'Failed: ' WHEN N'rejected' THEN N'Denied: ' WHEN N'cancelled' THEN N'Not done: ' ELSE outcome + N': ' END,
                  title, N': ' + target),
           CONCAT(N'Asked for by ' + asked_by + N'. ', N'Reason: ' + LEFT(reason, 300) + N'. ',
                  CASE WHEN decided_by IS NOT NULL THEN CONCAT(CASE outcome WHEN N'rejected' THEN N'Denied' ELSE N'Approved' END, N' by ', decided_by, N' on ',
                       CONVERT(NVARCHAR (16), DATEADD(MINUTE, @offset, decided_utc), 120), N'. ') END,
                  CASE WHEN outcome IN (N'implemented', N'failed') THEN CONCAT(N'Ran ', CONVERT(NVARCHAR (16), DATEADD(MINUTE, @offset, closed_utc), 120), N'. ') END,
                  LEFT(note, 300)),
           CONCAT(N'/changes/view?id=', change_id)
    FROM @c WHERE by_person = 1 ORDER BY closed_utc;
    IF @person > 100
        INSERT INTO @line (section, tone, title, link) VALUES (N'Changes a person decided about', N'none', CONCAT(@person - 100, N' more in aDBA'), N'/changes');

    INSERT INTO @line (section, tone, title, detail, link)
    SELECT TOP (30) N'Automatic changes that failed', N'warning', CONCAT(title, N': ' + target),
           CONCAT(CONVERT(NVARCHAR (16), DATEADD(MINUTE, @offset, closed_utc), 120), N'. ', LEFT(note, 400)), CONCAT(N'/changes/view?id=', change_id)
    FROM @c WHERE by_person = 0 AND outcome = N'failed' ORDER BY closed_utc DESC;

    INSERT INTO @line (section, tone, title, link)
    SELECT N'Automatic changes', CASE outcome WHEN N'implemented' THEN N'ok' ELSE N'none' END,
           CONCAT(CASE outcome WHEN N'implemented' THEN N'' ELSE N'Not done: ' END, title, N': ', COUNT(*), CASE COUNT(*) WHEN 1 THEN N' time' ELSE N' times' END), N'/activity'
    FROM @c WHERE by_person = 0 AND outcome <> N'failed'
    GROUP BY title, outcome ORDER BY CASE outcome WHEN N'implemented' THEN 1 ELSE 2 END, title;

    DECLARE @period NVARCHAR (60) = CONCAT(CONVERT(NVARCHAR (11), @first_day, 106), N' to ', CONVERT(NVARCHAR (11), @last_day, 106));
    DECLARE @subject NVARCHAR (400) = CONCAT((SELECT label FROM adba.ufn_server_label(@inst)), N' change report: ', @done, N' done, ', @failed, N' failed, ', @period),
            @heading NVARCHAR (400) = CONCAT(N'Changes, ', @period),
            @intro NVARCHAR (1000) = CONCAT(@total, N' ended: ', @done, N' done, ', @failed, N' failed, ', @total - @done - @failed, N' denied, cancelled or expired. Times are server time.'),
            @items NVARCHAR (MAX) = (SELECT section, tone, title, detail, link FROM @line ORDER BY n FOR JSON PATH);
    EXEC adba.usp_queue_report_email @dedup_key = @dedup_key, @subject = @subject, @heading = @heading, @intro = @intro, @items = @items,
         @footer = N'Choose the day, or turn this off, under Settings, Alerts.';
END;
GO
