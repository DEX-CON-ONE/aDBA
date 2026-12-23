-- =============================================================================
-- adba.notification_template — the detailed/digest templates (ADR-007 §Templating).
-- =============================================================================
-- Config-as-data templates rendered by the consumer at enqueue time. Two FAMILIES
-- (ADR-007): a DETAILED notification (the product's voice — what detected / why /
-- evidence / what done-or-proposed / before-after / reversibility) and a DIGEST
-- (Info-tier daily roll-up). Each family has a KIND (alert | remediation | approval |
-- digest) and, optionally, a per-CHANNEL body so a channel can override the default.
--
-- template_body is a parameterised string with {{TOKEN}} placeholders the consumer
-- substitutes from the live finding (e.g. {{INSTANCE}}, {{CHECK}}, {{SEVERITY}},
-- {{MEASURED}}, {{THRESHOLD}}, {{WHAT}}, {{WHY}}, {{EVIDENCE}}, {{BEFORE}}, {{AFTER}},
-- {{APPROVE_URL}}). It is DATA, never executed — the consumer does textual replace only.
--
-- SECURITY (ADR-010): templates carry NO secrets. The *_URL placeholders resolve to
-- magic-LINKS whose live token is minted by the sender at send time; the template only
-- holds the placeholder, never a token.
--
-- channel NULL = the channel-neutral default body for the (kind); a specific channel row
-- overrides it. format names the rendering shape (markdown|html|adaptivecard|blockkit|embed)
-- so the consumer/sender know how to wrap it.
CREATE TABLE [adba].[notification_template]
(
    [template_id]   INT             IDENTITY (1, 1) NOT NULL,
    -- alert | remediation | approval | digest  (the template family/kind).
    [kind]          NVARCHAR (24)   NOT NULL,
    -- NULL = channel-neutral default; else EMAIL|TEAMS|SLACK|DISCORD|PAGER|ROLLUP override.
    [channel]       NVARCHAR (16)   NULL,
    -- Rendering shape hint for the consumer/sender.
    [format]        NVARCHAR (24)   NOT NULL CONSTRAINT [DF_adba_tpl_format] DEFAULT (N'markdown'),
    [subject_tpl]   NVARCHAR (400)  NULL,
    [template_body] NVARCHAR (MAX)  NOT NULL,
    [enabled]       BIT             NOT NULL CONSTRAINT [DF_adba_tpl_enabled] DEFAULT ((1)),
    [user_modified] BIT             NOT NULL CONSTRAINT [DF_adba_tpl_user_modified] DEFAULT ((0)),
    [modified_utc]  DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_tpl_modified_utc] DEFAULT (SYSUTCDATETIME()),
    CONSTRAINT [PK_adba_notification_template] PRIMARY KEY CLUSTERED ([template_id] ASC),
    -- One default body + one override per channel, per kind.
    CONSTRAINT [UQ_adba_tpl_kind_channel] UNIQUE ([kind], [channel]),
    CONSTRAINT [CK_adba_tpl_kind]
        CHECK ([kind]=N'alert' OR [kind]=N'remediation' OR [kind]=N'approval' OR [kind]=N'digest'),
    CONSTRAINT [CK_adba_tpl_channel]
        CHECK ([channel] IS NULL OR [channel]=N'EMAIL' OR [channel]=N'TEAMS' OR [channel]=N'SLACK'
            OR [channel]=N'DISCORD' OR [channel]=N'ROLLUP' OR [channel]=N'PAGER'),
    CONSTRAINT [CK_adba_tpl_format]
        CHECK ([format]=N'markdown' OR [format]=N'html' OR [format]=N'adaptivecard'
            OR [format]=N'blockkit' OR [format]=N'embed' OR [format]=N'text')
);
GO
