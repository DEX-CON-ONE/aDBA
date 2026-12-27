-- =============================================================================
-- adba.usp_queue_report_email — turn a list of report lines into one email in the queue.
-- =============================================================================
-- The one place that lays out aDBA's report emails: the morning report and the change report.
-- Internal: it decides nothing about what is reported.
--
--   @items   JSON array, in reading order. Each item:
--              section  heading it belongs under; items of one section follow each other
--              tone     critical | warning | ok | none   (colour of the marker, and a word)
--              title    one line
--              detail   optional second line
--              link     optional path in the aDBA app, such as /changes/view?id=12
--
-- Writes body_md (plain text) and the EMAIL payload from the same items, so they cannot differ.
-- The message carries {{APP_URL}} where the app's address goes. Only the sender knows that
-- address, and fills it in.
--
-- SECURITY (ADR-010): every value is HTML-encoded. A link must start with '/'.
-- Layout is tables with inline styles, because Outlook ignores most of modern CSS.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_queue_report_email]
    @dedup_key NVARCHAR (256),
    @subject   NVARCHAR (400),
    @heading   NVARCHAR (400),
    @intro     NVARCHAR (1000),
    @items     NVARCHAR (MAX),
    @footer    NVARCHAR (1000) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')),
            @label NVARCHAR (128), @text NVARCHAR (MAX), @rows NVARCHAR (MAX), @html NVARCHAR (MAX);

    SELECT @label = label FROM adba.ufn_server_label(@inst);

    DECLARE @i TABLE (n INT PRIMARY KEY, section NVARCHAR (200) NOT NULL, tone NVARCHAR (16) NULL, title NVARCHAR (600) NOT NULL,
                      detail NVARCHAR (2000) NULL, link NVARCHAR (400) NULL, is_first BIT NOT NULL DEFAULT (0));
    INSERT INTO @i (n, section, tone, title, detail, link)
    SELECT CONVERT(INT, j.[key]), ISNULL(v.section, N''), v.tone, ISNULL(v.title, N''), NULLIF(v.detail, N''),
           CASE WHEN v.link LIKE N'/%' THEN v.link END
    FROM OPENJSON(ISNULL(@items, N'[]')) j
    CROSS APPLY OPENJSON(j.[value]) WITH (section NVARCHAR (200), tone NVARCHAR (16), title NVARCHAR (600), detail NVARCHAR (2000), link NVARCHAR (400)) v;
    UPDATE i SET is_first = 1 FROM @i i WHERE NOT EXISTS (SELECT 1 FROM @i p WHERE p.n = i.n - 1 AND p.section = i.section);

    SELECT @text = STRING_AGG(CONVERT(NVARCHAR (MAX), CONCAT(
               CASE WHEN i.is_first = 1 THEN CONCAT(NCHAR(10), i.section, N':', NCHAR(10)) END,
               N'- ', CASE i.tone WHEN N'critical' THEN N'[Critical] ' WHEN N'warning' THEN N'[Warning] ' END,
               i.title, N'. ' + i.detail)), NCHAR(10)) WITHIN GROUP (ORDER BY i.n)
    FROM @i i;
    SET @text = CONCAT(@intro, NCHAR(10), @text, NCHAR(10) + NCHAR(10) + @footer);

    SELECT @rows = STRING_AGG(CONVERT(NVARCHAR (MAX), CONCAT(
               CASE WHEN i.is_first = 1 THEN CONCAT(N'<tr><td colspan="2" style="padding:24px 24px 6px;font-size:17px;font-weight:bold;color:#111a24">', s.html, N'</td></tr>') END,
               N'<tr><td width="76" valign="top" style="padding:9px 0 9px 24px;border-top:1px solid #e4e9ed;font-size:12px;font-weight:bold;color:', c.colour, N'">', c.word,
               N'</td><td valign="top" style="padding:8px 24px 9px 12px;border-top:1px solid #e4e9ed;font-size:15px;line-height:21px;color:#111a24">',
               CASE WHEN i.link IS NULL THEN CONCAT(N'<b>', t.html, N'</b>')
                    ELSE CONCAT(N'<a href="{{APP_URL}}', l.html, N'" style="color:#0b7a38;font-weight:bold">', t.html, N'</a>') END,
               CASE WHEN i.detail IS NOT NULL THEN CONCAT(N'<br><span style="font-size:14px;color:#566474">', d.html, N'</span>') END,
               N'</td></tr>')), N'') WITHIN GROUP (ORDER BY i.n)
    FROM @i i
    CROSS APPLY adba.ufn_html(i.section) s
    CROSS APPLY adba.ufn_html(i.title) t
    CROSS APPLY adba.ufn_html(i.detail) d
    CROSS APPLY adba.ufn_html(i.link) l
    CROSS APPLY (SELECT colour = CASE i.tone WHEN N'critical' THEN N'#c42b2c' WHEN N'warning' THEN N'#8a5a00' WHEN N'ok' THEN N'#0b7a38' ELSE N'#566474' END,
                        word = CASE i.tone WHEN N'critical' THEN N'Critical' WHEN N'warning' THEN N'Warning' WHEN N'ok' THEN N'Done' ELSE N'&bull;' END) c;

    SELECT @html = CONCAT(
        N'<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head>',
        N'<body style="margin:0;padding:0;background:#f5f7f9"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f5f7f9"><tr><td align="center" style="padding:20px 10px">',
        N'<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:640px;background:#ffffff;border:1px solid #dfe5ea;font-family:Segoe UI,Arial,sans-serif">',
        N'<tr><td colspan="2" style="background:#0b1220;padding:12px 24px;font-size:14px;color:#c5d0dd"><b style="color:#ffffff">aDBA</b>&nbsp; ', si.html, N'</td></tr>',
        N'<tr><td colspan="2" style="padding:22px 24px 4px;font-size:24px;line-height:30px;font-weight:bold;color:#111a24">', h.html, N'</td></tr>',
        N'<tr><td colspan="2" style="padding:0 24px 10px;font-size:15px;line-height:22px;color:#566474">', n.html, N'</td></tr>',
        @rows,
        N'<tr><td colspan="2" style="padding:22px 24px;font-size:13px;line-height:19px;color:#566474"><a href="{{APP_URL}}/" style="color:#0b7a38">Open aDBA</a>',
        CASE WHEN @footer IS NOT NULL THEN CONCAT(N'<br>', f.html) END,
        N'</td></tr></table></td></tr></table></body></html>')
    FROM adba.ufn_html(@label) si CROSS JOIN adba.ufn_html(@heading) h CROSS JOIN adba.ufn_html(@intro) n CROSS JOIN adba.ufn_html(@footer) f;

    INSERT INTO adba.outbound_message
        (sql_instance, channel, severity, escalation_tier, dedup_key, subject, body_md, rendered_payload, exec_status, created_utc)
    VALUES (@inst, N'EMAIL', N'Info', N'Info', @dedup_key, @subject, @text,
            (SELECT [format] = N'html', [subject] = @subject, [html] = @html FOR JSON PATH, WITHOUT_ARRAY_WRAPPER), N'pending', SYSUTCDATETIME());
END;
GO
