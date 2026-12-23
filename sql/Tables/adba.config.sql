-- adba.config — config-as-data for the aDBA layer (ARCHITECTURE §4 "Config-as-data").
-- Key/value store; all aDBA behaviour (node_role, windows, guards, thresholds, routing,
-- templates) is data here rather than hardcoded. Seeded idempotently by the
-- post-deploy MERGE (sql/Scripts/PostDeploy/Seed.Config.sql).
--
-- SECURITY (ADR-010): secrets are NEVER stored here. Webhook URLs, SMTP creds, HMAC keys,
-- and tokens live in the sender's OS credential store / DPAPI / Agent proxy credential,
-- injected at deploy time. adba.config holds only non-secret behaviour settings and
-- *references* (e.g. an hmac_key_id) — never the secret itself.
--
-- The seed holds a small set of safe, non-secret defaults reconciled from the legacy
-- aDBA-Configuration/aDBAConfig.json keys (instance-specific values such as servers, mail
-- servers and email addresses are deliberately NOT seeded — they are environment data set
-- at install time, not committed defaults).
CREATE TABLE [adba].[config]
(
    [config_key]   NVARCHAR (128)  NOT NULL,
    [config_value] NVARCHAR (4000) NULL,
    [data_type]    NVARCHAR (20)   NOT NULL CONSTRAINT [DF_adba_config_data_type] DEFAULT (N'string'),
    [description]  NVARCHAR (1000) NULL,
    [is_secret_ref] BIT            NOT NULL CONSTRAINT [DF_adba_config_is_secret_ref] DEFAULT ((0)),
    [modified_utc] DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_config_modified_utc] DEFAULT (SYSUTCDATETIME()),
    [modified_by]  SYSNAME         NOT NULL CONSTRAINT [DF_adba_config_modified_by]  DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_config] PRIMARY KEY CLUSTERED ([config_key] ASC),
    -- Written as explicit ORs (matching SQL Server's normalized stored form) so a
    -- re-publish is a true no-op delta and does not re-script the constraint (AC7).
    CONSTRAINT [CK_adba_config_data_type] CHECK ([data_type]=N'json' OR [data_type]=N'bool' OR [data_type]=N'int' OR [data_type]=N'string')
);
GO
