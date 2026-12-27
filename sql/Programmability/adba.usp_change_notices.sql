-- =============================================================================
-- adba.usp_change_notices — tell people how a change they decided about turned out.
-- =============================================================================
-- Someone who approves a fix at noon that runs at 01:00 should not have to go and look. When a
-- change that a person approved or asked for has run, failed, or was dropped, this queues one
-- message for email and for each chat channel that gets Warning alerts. Automatic work is not
-- announced one by one: it is in the morning report, and its failures raise an alert.
--
-- Called by adba.usp_process_notifications on every run. Off with adba.config
-- change_result_messages = false. A quiet period holds them back until it ends.
-- One message per change and channel: the dedup_key is the memory, and changes that ended more
-- than a day ago are left to the reports.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_change_notices]
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF (SELECT config_value FROM adba.config WHERE config_key = N'change_result_messages') = N'false' RETURN;
    IF EXISTS (SELECT 1 FROM adba.ufn_window_resolve(CONVERT(DATETIME2 (0), SYSDATETIME()), NULL, N'instance') WHERE quiet_window_id IS NOT NULL) RETURN;

    DECLARE @offset INT = DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME());

    INSERT INTO adba.outbound_message
        (sql_instance, channel, severity, escalation_tier, dedup_key, subject, body_md, rendered_payload, exec_status, created_utc)
    SELECT cr.sql_instance, r.channel, w.severity, w.severity, k.dedup_key, m.subject, m.body, p.rendered_payload, N'pending', SYSUTCDATETIME()
    FROM adba.change_request cr
    LEFT JOIN adba.approval a ON a.approval_id = cr.approval_id
    CROSS APPLY adba.ufn_action_title(cr.action_code) t
    CROSS APPLY adba.ufn_server_label(cr.sql_instance) s
    CROSS APPLY (SELECT dedup_key = CONCAT(cr.sql_instance, N'|CHANGE|', cr.change_id)) k
    CROSS APPLY (SELECT severity = CASE cr.closed_outcome WHEN N'implemented' THEN N'Info' ELSE N'Warning' END,
                        word = CASE cr.closed_outcome WHEN N'implemented' THEN N'Done' WHEN N'failed' THEN N'Failed' ELSE N'Not done' END,
                        what = CONCAT(t.title, N': ' + NULLIF(cr.target_ref, N''))) w
    CROSS APPLY (SELECT subject = LEFT(CONCAT(N'[', w.word, N'] ', s.label, N': ', w.what), 400),
                        body = CONCAT(w.what, NCHAR(10), NCHAR(10),
                                      N'Result: ', w.word, N' at ', CONVERT(NVARCHAR (16), DATEADD(MINUTE, @offset, cr.closed_utc), 120), N' server time', NCHAR(10),
                                      N'Approved by: ' + REPLACE(REPLACE(a.approver, N'approver:', N''), N'magic-link', N'the emailed link') + NCHAR(10),
                                      N'Asked for by: ' + NULLIF(REPLACE(cr.requested_by, N'approver:', N''), N'system') + NCHAR(10),
                                      N'Message: ' + NULLIF(cr.closed_note, N'') + NCHAR(10),
                                      N'Change number: ', cr.change_id)) m
    JOIN adba.notification_route r ON r.escalation_tier = N'Warning' AND r.enabled = 1 AND r.channel NOT IN (N'PAGER', N'ROLLUP')
    CROSS APPLY adba.ufn_render_channel_payload(r.channel, w.severity, m.subject, m.body, NULL, NULL, NULL, k.dedup_key) p
    WHERE cr.closed_utc > DATEADD(DAY, -1, SYSUTCDATETIME())
      AND (a.status IN (N'approved', N'consumed') OR (a.approval_id IS NULL AND ISNULL(cr.requested_by, N'system') <> N'system'))
      AND (cr.closed_outcome IN (N'implemented', N'failed') OR (cr.closed_outcome = N'cancelled' AND cr.closed_by = N'system'))
      AND NOT EXISTS (SELECT 1 FROM adba.outbound_message o WHERE o.sql_instance = cr.sql_instance AND o.dedup_key = k.dedup_key AND o.channel = r.channel);
END;
GO
