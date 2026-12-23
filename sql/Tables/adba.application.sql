-- adba.application — the application registry (ADR-013 / CHANGE_MANAGEMENT.md §1.1, D9a).
--
-- One row per business application whose databases aDBA manages under change control.
-- ZERO rows = "unmanaged" (today's behaviour, the compatibility invariant — ADR-013
-- invariant 1): with no application registered, dispatch, windows and approvals behave
-- bit-for-bit as they do today. Registering an application activates per-app windows /
-- overrides / posture for ITS databases only.
--
-- v1 NOTE (CM-1/CM-3a): the registry SCHEMA lands in v1; the RFC lifecycle engine that
-- consumes change_posture/change_authority is v1.1 (CM-3b). In v1 the only live consumers
-- are: window scoping (adba.ufn_window_resolve via app_environment mapping) and the
-- resolved-impact audit stamp in adba.usp_remediation_dispatch.
--
-- SECURITY (ADR-010): no secrets. connector_code is a logical ref to a future
-- adba.change_connector row (CM-6, v1.2); business_owner is display/contact text, not an
-- auth principal. Write access is restricted to adba_admin in the least-privilege matrix;
-- governance-column mutations are detective-audited into adba.catalog_audit (§7).
CREATE TABLE [adba].[application]
(
    [application_id]        INT             IDENTITY (1, 1) NOT NULL,
    [name]                  NVARCHAR (128)  NOT NULL,          -- unique, MERGE key for import
    [business_owner]        NVARCHAR (256)  NULL,              -- display/contact, not an auth principal
    -- Governance posture for THIS app's changes. 'none' = unmanaged (today's behaviour).
    [change_posture]        NVARCHAR (24)   NOT NULL CONSTRAINT [DF_adba_application_posture] DEFAULT (N'none'),
    -- Who decides this app's NORMAL changes. 'native' = magic-link; 'external' = ITSM connector
    -- decision of record; 'dual_mirror' = native decides, connector mirrors. EXCLUSIVE per app
    -- (native XOR external — enforced in the decision proc when CM-3b lands).
    [change_authority]      NVARCHAR (16)   NOT NULL CONSTRAINT [DF_adba_application_authority] DEFAULT (N'native'),
    -- Optional adba.change_connector.connector_code when authority is external/dual_mirror (CM-6).
    [connector_code]        NVARCHAR (16)   NULL,
    -- Optional external CMDB CI/service id (e.g. ServiceNow cmdb_ci sys_id) for RFC correlation.
    [external_service_ref]  NVARCHAR (128)  NULL,
    -- Optional notification route override: RFCs for this app notify this route name instead of
    -- the tier-default route (adba.notification_route).
    [route_override]        NVARCHAR (128)  NULL,
    -- How many distinct approvers a NORMAL change needs (CAB-by-email). Default 1 = today's flow.
    [approvals_required]    TINYINT         NOT NULL CONSTRAINT [DF_adba_application_approvals] DEFAULT ((1)),
    [enabled]               BIT             NOT NULL CONSTRAINT [DF_adba_application_enabled] DEFAULT ((1)),
    [modified_utc]          DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_application_modified_utc] DEFAULT (SYSUTCDATETIME()),
    [modified_by]           SYSNAME         NOT NULL CONSTRAINT [DF_adba_application_modified_by]  DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_application] PRIMARY KEY CLUSTERED ([application_id] ASC),
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_application_posture]
        CHECK ([change_posture]=N'none' OR [change_posture]=N'devops_lightweight' OR [change_posture]=N'itil_normal'),
    CONSTRAINT [CK_adba_application_authority]
        CHECK ([change_authority]=N'dual_mirror' OR [change_authority]=N'external' OR [change_authority]=N'native'),
    CONSTRAINT [CK_adba_application_approvals]
        CHECK ([approvals_required]>=(1))
);
GO

-- Application name unique so config/import can MERGE on it idempotently.
CREATE UNIQUE NONCLUSTERED INDEX [UX_adba_application_name]
    ON [adba].[application] ([name] ASC);
GO
