-- adba.app_action_override — per-application variance of impact/tier (ADR-013 §1.3, D9d).
--
-- E.g. app X tested ONLINE rebuilds on Enterprise and downgrades index_rebuild to
-- PERFORMANCE_IMPACTING for ITS databases only; app Y forbids auto anything by escalating
-- tier to APPROVAL.
--
-- v1 CONSUMPTION (deliberately narrow):
--   * service_impact override participates in the resolved-impact AUDIT STAMP in
--     adba.usp_remediation_dispatch (resolved_impact = override ?? catalog default) —
--     it does NOT drive scheduling in v1 (impact-class scheduler activates in v1.1).
--   * tier_override / validation_override land DARK: per the backlog cut, only
--     ESCALATION to APPROVAL will ever be honoured (a downgrade to SAFE_AUTO is ignored
--     with a warning) — and that enforcement itself ships with the CM-2/CM-3b behaviour
--     increments, not v1. Schema is committed now because late columns under the DACPAC
--     discipline are migration pain (D-10).
--
-- application_id / action_code are LOGICAL references (no enforced FK — house rule so
-- tSQLt.FakeTable keeps working on the parent tables).
CREATE TABLE [adba].[app_action_override]
(
    [application_id]      INT            NOT NULL,   -- logical ref -> adba.application
    [action_code]         NVARCHAR (64)  NOT NULL,   -- logical ref -> adba.action_catalog
    [service_impact]      NVARCHAR (24)  NULL,       -- overrides catalog default when NOT NULL
    [tier_override]       NVARCHAR (16)  NULL,       -- SAFE_AUTO|APPROVAL (only ESCALATION to APPROVAL honoured, v1.1)
    [validation_override] NVARCHAR (16)  NULL,       -- required|advisory|not_applicable (v1.1)
    [modified_utc]        DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_app_action_override_modutc] DEFAULT (SYSUTCDATETIME()),
    [modified_by]         SYSNAME        NOT NULL CONSTRAINT [DF_adba_app_action_override_modby]  DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_app_action_override] PRIMARY KEY CLUSTERED ([application_id] ASC, [action_code] ASC),
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_app_action_override_impact]
        CHECK ([service_impact] IS NULL OR [service_impact]=N'NON_IMPACTING'
            OR [service_impact]=N'PERFORMANCE_IMPACTING' OR [service_impact]=N'SERVICE_AFFECTING'),
    CONSTRAINT [CK_adba_app_action_override_tier]
        CHECK ([tier_override] IS NULL OR [tier_override]=N'APPROVAL' OR [tier_override]=N'SAFE_AUTO'),
    CONSTRAINT [CK_adba_app_action_override_validation]
        CHECK ([validation_override] IS NULL OR [validation_override]=N'not_applicable'
            OR [validation_override]=N'advisory' OR [validation_override]=N'required')
);
GO
