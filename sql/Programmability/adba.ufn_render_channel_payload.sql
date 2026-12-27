-- =============================================================================
-- adba.ufn_render_channel_payload — channel-specific rendering of the neutral core.
-- =============================================================================
-- ADR-007 adapters: turn the channel-NEUTRAL core (subject + body_md + a few facts +
-- magic-link placeholders) into the per-channel JSON the sender posts VERBATIM. One
-- inline TVF, one row out (rendered_payload), branching on @channel:
--   EMAIL   -> a JSON envelope { "format":"html", "subject":..., "html":... }
--              (the sender builds the MIME mail; HTML body is escaped product voice).
--   TEAMS   -> Adaptive Card 1.4 inside a Power Automate "Workflows" attachments
--              envelope (NOT a legacy O365 MessageCard — those retire May 2026, ADR-007).
--              An Action.OpenUrl button per magic-link.
--   SLACK   -> Block Kit blocks[] with section + actions (url buttons — v1, ADR-007).
--   DISCORD -> a single rich embed; magic-links inline in the embed description (webhooks
--              can't carry interactive components, ADR-007).
--   PAGER   -> a compact { "summary","severity","dedup_key","links" } object suitable for
--              a PagerDuty/Opsgenie Events API "trigger".
--   ROLLUP  -> the neutral core verbatim as JSON (central re-renders per its own channels).
--
-- INPUTS are already-safe DATA. We JSON-encode every interpolated value with STRING_ESCAPE
-- so a quote/backslash/control char in a subject or body can NEVER break the JSON envelope
-- (the rendered payload is the sender's literal POST body). The *_URL params are the magic-
-- link PLACEHOLDERS the sender substitutes after minting a token — passed through as-is.
--
-- SECURITY (ADR-010): no secrets. Webhook URLs / SMTP creds / HMAC keys are the sender's
-- concern; this only shapes the body and embeds placeholder links.
--
-- Inline TVF (no scalar-UDF penalty; composes into the consumer's INSERT...SELECT).
-- =============================================================================
CREATE FUNCTION [adba].[ufn_render_channel_payload]
(
    @channel      NVARCHAR (16),
    @severity     NVARCHAR (16),
    @subject      NVARCHAR (400),
    @body_md      NVARCHAR (MAX),
    @approve_url  NVARCHAR (400),   -- magic-link placeholder, e.g. N'{{APPROVE_URL}}'
    @deny_url     NVARCHAR (400),
    @ack_url      NVARCHAR (400),
    @dedup_key    NVARCHAR (256)
)
RETURNS TABLE
AS
RETURN
(
    -- Subject and body carry names that anyone with a login can choose (program, database, job).
    -- The sender replaces {{APPROVE_URL}} and its like in the whole message, and Teams and Discord
    -- turn [text](address) into a link, so neither may arrive from a name.
    WITH v AS
    (
        SELECT subject = REPLACE(REPLACE(ISNULL(@subject, N''), N'_URL}}', N'_URL} }'), N'](', N'] ('),
               body    = REPLACE(REPLACE(ISNULL(@body_md, N''), N'_URL}}', N'_URL} }'), N'](', N'] (')
    ),
    e AS
    (
        -- JSON-safe encodings of every interpolated value (STRING_ESCAPE => valid JSON
        -- string contents). NULLs collapse to empty strings so the envelope stays valid.
        SELECT
            j_subject  = STRING_ESCAPE(v.subject, 'json'),
            j_body     = STRING_ESCAPE(v.body, 'json'),
            j_sev      = STRING_ESCAPE(ISNULL(@severity, N''), 'json'),
            -- The same values HTML-encoded first, for the EMAIL body, or a name could add its own
            -- link to an approval email. Slack uses the same encoding for its <address|text> links.
            h_subject  = STRING_ESCAPE(REPLACE(REPLACE(REPLACE(REPLACE(v.subject, N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'), N'"', N'&quot;'), 'json'),
            h_body     = STRING_ESCAPE(REPLACE(REPLACE(REPLACE(REPLACE(v.body, N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'), N'"', N'&quot;'), 'json'),
            h_sev      = STRING_ESCAPE(REPLACE(REPLACE(REPLACE(REPLACE(ISNULL(@severity, N''), N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'), N'"', N'&quot;'), 'json'),
            j_dedup    = STRING_ESCAPE(ISNULL(@dedup_key,N''), 'json'),
            -- Theme colour by severity (used by Teams/Discord). Hex without '#'.
            colour     = CASE @severity
                            WHEN N'Emergency' THEN N'A80000'
                            WHEN N'Critical'  THEN N'D13438'
                            WHEN N'Warning'   THEN N'F7630C'
                            ELSE N'0078D4' END,
            has_appr   = CASE WHEN @approve_url IS NOT NULL THEN 1 ELSE 0 END,
            has_deny   = CASE WHEN @deny_url    IS NOT NULL THEN 1 ELSE 0 END,
            has_ack    = CASE WHEN @ack_url     IS NOT NULL THEN 1 ELSE 0 END,
            u_appr     = STRING_ESCAPE(ISNULL(@approve_url, N''), 'json'),
            u_deny     = STRING_ESCAPE(ISNULL(@deny_url,    N''), 'json'),
            u_ack      = STRING_ESCAPE(ISNULL(@ack_url,     N''), 'json'),
            s_body     = STRING_ESCAPE(REPLACE(REPLACE(REPLACE(v.body, N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'), 'json')
        FROM v
    )
    SELECT rendered_payload =
        CASE @channel

        -- ---------------------------------------------------------------- EMAIL
        WHEN N'EMAIL' THEN
            CONCAT(
              N'{"format":"html","subject":"', e.j_subject,
              N'","html":"<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"></head><body style=\"margin:0;padding:0;background:#f5f7f9\">',
              N'<table role=\"presentation\" width=\"100%\" cellpadding=\"0\" cellspacing=\"0\"><tr><td align=\"center\" style=\"padding:20px 10px\">',
              N'<table role=\"presentation\" width=\"100%\" cellpadding=\"0\" cellspacing=\"0\" style=\"max-width:640px;background:#ffffff;border:1px solid #dfe5ea;font-family:Segoe UI,Arial,sans-serif\">',
              N'<tr><td style=\"background:#0b1220;padding:12px 24px;font-size:14px;color:#c5d0dd\"><b style=\"color:#ffffff\">aDBA</b>&nbsp; ', e.h_sev, N'</td></tr>',
              N'<tr><td style=\"padding:20px 24px 0;border-top:4px solid #', e.colour, N';font-size:20px;line-height:27px;font-weight:bold;color:#111a24\">', e.h_subject, N'</td></tr>',
              N'<tr><td style=\"padding:12px 24px 18px;font-size:15px;line-height:22px;color:#111a24;white-space:pre-line\">', REPLACE(e.h_body, N'\n', N'<br>'), N'</td></tr>',
              N'<tr><td style=\"padding:0 24px 14px\">',
              CASE WHEN e.has_appr = 1 THEN CONCAT(N'<a href=\"', e.u_appr, N'\" style=\"display:inline-block;margin:0 10px 10px 0;padding:10px 20px;background:#0b7a38;color:#ffffff;font-size:15px;font-weight:bold;text-decoration:none\">Approve</a>') ELSE N'' END,
              CASE WHEN e.has_deny = 1 THEN CONCAT(N'<a href=\"', e.u_deny, N'\" style=\"display:inline-block;margin:0 10px 10px 0;padding:10px 20px;background:#c42b2c;color:#ffffff;font-size:15px;font-weight:bold;text-decoration:none\">Deny</a>') ELSE N'' END,
              CASE WHEN e.has_ack = 1 THEN CONCAT(N'<a href=\"', e.u_ack, N'\" style=\"display:inline-block;margin:0 10px 10px 0;padding:10px 20px;background:#33414f;color:#ffffff;font-size:15px;font-weight:bold;text-decoration:none\">Acknowledge</a>') ELSE N'' END,
              N'</td></tr></table></td></tr></table></body></html>"}')

        -- ---------------------------------------------------------------- TEAMS (Workflows + Adaptive Card 1.4)
        WHEN N'TEAMS' THEN
            CONCAT(
              N'{"type":"message","attachments":[{"contentType":"application/vnd.microsoft.card.adaptive",',
              N'"content":{"$schema":"http://adaptivecards.io/schemas/adaptive-card.json","type":"AdaptiveCard","version":"1.4",',
              N'"body":[',
              N'{"type":"TextBlock","size":"Large","weight":"Bolder","wrap":true,"text":"', e.j_subject, N'"},',
              N'{"type":"TextBlock","spacing":"None","isSubtle":true,"text":"Severity: ', e.j_sev, N'"},',
              N'{"type":"TextBlock","wrap":true,"text":"', e.j_body, N'"}],',
              N'"actions":[',
              CONCAT_WS(N',',
                CASE WHEN e.has_appr = 1 THEN CONCAT(N'{"type":"Action.OpenUrl","title":"Approve","url":"', e.u_appr, N'"}') END,
                CASE WHEN e.has_deny = 1 THEN CONCAT(N'{"type":"Action.OpenUrl","title":"Deny","url":"',    e.u_deny, N'"}') END,
                CASE WHEN e.has_ack  = 1 THEN CONCAT(N'{"type":"Action.OpenUrl","title":"Acknowledge","url":"', e.u_ack, N'"}') END),
              N']}}]}')

        -- ---------------------------------------------------------------- SLACK (Block Kit)
        WHEN N'SLACK' THEN
            CONCAT(
              N'{"blocks":[',
              N'{"type":"header","text":{"type":"plain_text","text":"', e.j_subject, N'"}},',
              N'{"type":"section","text":{"type":"mrkdwn","verbatim":true,"text":"*Severity:* ', e.j_sev, N'\n', e.s_body, N'"}}',
              CASE WHEN (e.has_appr + e.has_deny + e.has_ack) > 0 THEN
                CONCAT(N',{"type":"actions","elements":[',
                  CONCAT_WS(N',',
                    CASE WHEN e.has_appr = 1 THEN CONCAT(N'{"type":"button","text":{"type":"plain_text","text":"Approve"},"style":"primary","url":"', e.u_appr, N'"}') END,
                    CASE WHEN e.has_deny = 1 THEN CONCAT(N'{"type":"button","text":{"type":"plain_text","text":"Deny"},"style":"danger","url":"',     e.u_deny, N'"}') END,
                    CASE WHEN e.has_ack  = 1 THEN CONCAT(N'{"type":"button","text":{"type":"plain_text","text":"Acknowledge"},"url":"',                e.u_ack,  N'"}') END),
                  N']}')
              ELSE N'' END,
              N']}')

        -- ---------------------------------------------------------------- DISCORD (embed)
        WHEN N'DISCORD' THEN
            CONCAT(
              N'{"embeds":[{"title":"', e.j_subject, N'","color":', CONVERT(NVARCHAR(12), CONVERT(INT, CONVERT(VARBINARY(4), CONCAT(N'0x', e.colour), 1))), N',',
              N'"description":"**Severity:** ', e.j_sev, N'\n', e.j_body,
              CASE WHEN e.has_appr = 1 THEN CONCAT(N'\n[Approve](', e.u_appr, N')') ELSE N'' END,
              CASE WHEN e.has_deny = 1 THEN CONCAT(N'\n[Deny](',    e.u_deny, N')') ELSE N'' END,
              CASE WHEN e.has_ack  = 1 THEN CONCAT(N'\n[Acknowledge](', e.u_ack, N')') ELSE N'' END,
              N'"}]}')

        -- ---------------------------------------------------------------- PAGER (PD/Opsgenie events)
        WHEN N'PAGER' THEN
            CONCAT(
              N'{"summary":"', e.j_subject, N'","severity":"', e.j_sev,
              N'","dedup_key":"', e.j_dedup,
              N'","links":[',
              CONCAT_WS(N',',
                CASE WHEN e.has_ack  = 1 THEN CONCAT(N'{"href":"', e.u_ack,  N'","text":"Acknowledge"}') END,
                CASE WHEN e.has_appr = 1 THEN CONCAT(N'{"href":"', e.u_appr, N'","text":"Approve"}') END),
              N']}')

        -- ---------------------------------------------------------------- ROLLUP (neutral core verbatim)
        ELSE
            CONCAT(
              N'{"subject":"', e.j_subject, N'","severity":"', e.j_sev,
              N'","dedup_key":"', e.j_dedup, N'","body":"', e.j_body, N'"}')
        END
    FROM e
);
GO
