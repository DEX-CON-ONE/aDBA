/*
  Seed.NotificationRouting.sql — idempotent seed of the canon §3 escalation matrix as data
  (adba.notification_route) and the detailed/digest templates (adba.notification_template).
  Included by Script.PostDeployment.sql via :r. Safe to run repeatedly; never overwrites an
  operator's edited template (user_modified guard) and only inserts missing route rows.

  SECURITY (ADR-010): NO SECRETS HERE. Routing decides WHICH channels fire for a tier; the
  webhook URLs / SMTP creds / HMAC key live ONLY in the sender's local secret store. A routed
  channel whose secret is absent is enqueued and SKIPPED at send time (logged), so absent
  Teams/Slack/Discord URLs never break the run. Templates carry only {{TOKEN}} placeholders
  and magic-LINK placeholders — never a live token.

  Canon §3 matrix:
    Info      -> digest only           (no immediate route rows)
    Warning   -> EMAIL + chat          ack 4h (240m), throttle 720m, re-alert 12h (720m)
    Critical  -> EMAIL + chat + PAGER  page on-call, ack 30m, re-page if unacked (refire 30m)
    Emergency -> EMAIL + chat + PAGER + ROLLUP   ack 15m, never throttle first (throttle 0)
*/

-- ---- Routing (adba.notification_route) -------------------------------------
MERGE [adba].[notification_route] AS tgt
USING (VALUES
    -- tier         channel      human ack  sla   throttle refire enabled
    (N'Warning',   N'EMAIL',     0,   0,    240,  720,     720,   1),
    (N'Warning',   N'TEAMS',     0,   0,    240,  720,     720,   1),
    (N'Warning',   N'SLACK',     0,   0,    240,  720,     720,   1),
    (N'Warning',   N'DISCORD',   0,   0,    240,  720,     720,   1),

    (N'Critical',  N'EMAIL',     1,   1,    30,   0,       30,    1),
    (N'Critical',  N'TEAMS',     1,   1,    30,   0,       30,    1),
    (N'Critical',  N'SLACK',     1,   1,    30,   0,       30,    1),
    (N'Critical',  N'DISCORD',   1,   1,    30,   0,       30,    1),
    (N'Critical',  N'PAGER',     1,   1,    30,   0,       30,    1),

    (N'Emergency', N'EMAIL',     1,   1,    15,   0,       10,    1),
    (N'Emergency', N'TEAMS',     1,   1,    15,   0,       10,    1),
    (N'Emergency', N'SLACK',     1,   1,    15,   0,       10,    1),
    (N'Emergency', N'DISCORD',   1,   1,    15,   0,       10,    1),
    (N'Emergency', N'PAGER',     1,   1,    15,   0,       10,    1),
    (N'Emergency', N'ROLLUP',    1,   0,    NULL, 0,       NULL,  1)
   ) AS src ([escalation_tier],[channel],[is_human_priority],[ack_required],
             [ack_sla_minutes],[throttle_minutes],[refire_minutes],[enabled])
    ON tgt.[escalation_tier] = src.[escalation_tier] AND tgt.[channel] = src.[channel]
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([escalation_tier],[channel],[is_human_priority],[ack_required],
            [ack_sla_minutes],[throttle_minutes],[refire_minutes],[enabled])
    VALUES (src.[escalation_tier],src.[channel],src.[is_human_priority],src.[ack_required],
            src.[ack_sla_minutes],src.[throttle_minutes],src.[refire_minutes],src.[enabled]);
GO

-- ---- Templates (adba.notification_template) --------------------------------
-- Channel-neutral default bodies per kind. The per-channel adapter
-- (adba.ufn_render_channel_payload) wraps these in channel JSON; an operator may add a
-- channel-specific override row later. {{...}} tokens are substituted by the consumer;
-- {{APPROVE_URL}}/{{DENY_URL}}/{{ACK_URL}} are filled by the sender after minting a token.
MERGE [adba].[notification_template] AS tgt
USING (VALUES
    (N'alert', NULL, N'markdown',
     N'[{{SEVERITY}}] {{INSTANCE}}: {{TITLE}}',
     N'{{SUMMARY}}

Found {{TIME}} server time. Check {{CHECK}}.'),

    (N'remediation', NULL, N'markdown',
     N'[{{SEVERITY}}] {{INSTANCE}} — auto-remediated: {{WHAT}}',
     N'aDBA performed a safe action on {{INSTANCE}}.

What: {{WHAT}}
Why:  {{WHY}}
Evidence: {{EVIDENCE}}
Before: {{BEFORE}}
After:  {{AFTER}}

Completed at {{TIME_UTC}} UTC.'),

    (N'approval', NULL, N'markdown',
     N'[{{SEVERITY}}] {{INSTANCE}}: your approval is needed: {{WHAT}}',
     N'aDBA will not do this without your approval.

What: {{WHAT}}
Why: {{WHY}}
For: {{TRIGGER}}

The links below work once and expire.'),

    (N'digest', NULL, N'markdown',
     N'[Info] aDBA daily digest — {{INSTANCE}}',
     N'Daily Info-tier digest for {{INSTANCE}}:

{{SUMMARY}}')
   ) AS src ([kind],[channel],[format],[subject_tpl],[template_body])
    ON tgt.[kind] = src.[kind] AND tgt.[channel] IS NULL AND src.[channel] IS NULL
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([kind],[channel],[format],[subject_tpl],[template_body])
    VALUES (src.[kind],src.[channel],src.[format],src.[subject_tpl],src.[template_body]);
GO

-- The wording shipped with 1.0. A row that somebody edited differs from it, or is flagged, and stays.
UPDATE t SET subject_tpl = v.new_subject, template_body = v.new_body, modified_utc = SYSUTCDATETIME()
FROM [adba].[notification_template] t
JOIN (VALUES
    (N'alert', N'%{{CHECK}}: {{SUMMARY}}', N'Check {{CHECK}} on {{INSTANCE}} is {{SEVERITY}}.%Detected at {{TIME_UTC}} UTC.',
     N'[{{SEVERITY}}] {{INSTANCE}}: {{TITLE}}',
     N'{{SUMMARY}}

Found {{TIME}} server time. Check {{CHECK}}.'),
    (N'approval', N'%approval required: {{WHAT}}', N'A risky action needs your approval on {{INSTANCE}}.%The link is single-use and time-boxed.',
     N'[{{SEVERITY}}] {{INSTANCE}}: your approval is needed: {{WHAT}}',
     N'aDBA will not do this without your approval.

What: {{WHAT}}
Why: {{WHY}}
For: {{TRIGGER}}

The links below work once and expire.')
) v (kind, old_subject, old_body, new_subject, new_body)
    ON v.kind = t.kind AND t.channel IS NULL AND t.user_modified = 0 AND t.subject_tpl LIKE v.old_subject AND t.template_body LIKE v.old_body;
GO
