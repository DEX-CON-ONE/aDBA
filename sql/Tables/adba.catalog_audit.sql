-- adba.catalog_audit — append-only record of every change to how aDBA is set up (ADR-013 §7).
--
-- Triggers on the governed tables write it, so a change is recorded whether it came from the
-- app, a script or plain T-SQL: adba.config, adba.action_catalog, adba.maintenance_window,
-- adba.guard_definition, adba.notification_route, adba.baseline_metric and adba.risk_acceptance.
-- adba.usp_set_check records switching a check on or off itself.
--   actor       the person, where the app or a script named one ('app:<name>'), else the login
--   login_name  the SQL login that made the change
-- Times the engine writes about itself are not settings and are left out, and the value of a
-- key marked is_secret_ref is never copied here.
--
-- Rows are only ever inserted. action_code holds the name of the thing that changed (an action,
-- a config key, a window). It and approval_id are LOGICAL references (no enforced FK).
CREATE TABLE [adba].[catalog_audit]
(
    [catalog_audit_id] BIGINT         IDENTITY (1, 1) NOT NULL,
    [action_code]      NVARCHAR (128) NOT NULL,        -- what changed: see object_kind
    [object_kind]      NVARCHAR (24)  NOT NULL CONSTRAINT [DF_adba_catalog_audit_object_kind] DEFAULT (N'action_catalog'),
    [column_name]      NVARCHAR (128) NOT NULL,
    [old_value]        NVARCHAR (MAX) NULL,
    [new_value]        NVARCHAR (MAX) NULL,
    [approval_id]      BIGINT         NULL,            -- logical ref -> adba.approval; NULL = a direct (ungoverned) T-SQL edit
    [actor]            SYSNAME        NOT NULL CONSTRAINT [DF_adba_catalog_audit_actor] DEFAULT (SUSER_SNAME()),
    [changed_utc]      DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_catalog_audit_changed_utc] DEFAULT (SYSUTCDATETIME()),
    [login_name]       SYSNAME        NOT NULL CONSTRAINT [DF_adba_catalog_audit_login_name] DEFAULT (ORIGINAL_LOGIN()),
    CONSTRAINT [PK_adba_catalog_audit] PRIMARY KEY CLUSTERED ([catalog_audit_id] ASC),
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_catalog_audit_object_kind]
        CHECK ([object_kind]=N'action_catalog' OR [object_kind]=N'application' OR [object_kind]=N'change_connector'
            OR [object_kind]=N'config' OR [object_kind]=N'maintenance_window' OR [object_kind]=N'notification_route'
            OR [object_kind]=N'baseline_metric' OR [object_kind]=N'risk_acceptance'
            OR [object_kind]=N'check' OR [object_kind]=N'guard_definition')
);
GO

CREATE NONCLUSTERED INDEX [IX_adba_catalog_audit_lookup]
    ON [adba].[catalog_audit] ([object_kind] ASC, [action_code] ASC, [changed_utc] DESC)
    INCLUDE ([column_name], [approval_id]);
GO

CREATE NONCLUSTERED INDEX [IX_adba_catalog_audit_changed]
    ON [adba].[catalog_audit] ([changed_utc] DESC);
GO
