-- adba.app_environment — application × environment × database map (ADR-013 §1.2, D9a).
--
-- One row per application × environment × database. This is the D9(a) mapping and the
-- prerequisite for validation targeting (D9b, v1.1) and per-app windows (D9d).
--
-- Resolution rule at dispatch: (sql_instance, database_name) -> 0..N application_ids.
--   0   = unmanaged (today's path — the compatibility invariant).
--   N>1 = multi-app database (window intersection — CM-3b/v1.1; v1 dispatch stamps the
--         first mapped app deterministically and documents the limitation).
--
-- application_id / validates_app_env_id are LOGICAL references (no enforced FK — the
-- house rule so tSQLt.FakeTable keeps working on parent tables).
--
-- comparability is refreshed by collection or the importer and is DISCLOSED on validation
-- evidence (v1.1): {size_gb, edition, rowcount_ratio, last_refreshed_utc} — honesty required.
CREATE TABLE [adba].[app_environment]
(
    [app_env_id]            INT             IDENTITY (1, 1) NOT NULL,
    [application_id]        INT             NOT NULL,          -- logical ref -> adba.application
    [env_type]              NVARCHAR (16)   NOT NULL,          -- prod|preprod|uat|test|dev
    [sql_instance]          VARCHAR  (32)   NOT NULL,          -- matches remediation_audit.sql_instance convention
    [database_name]         SYSNAME         NOT NULL,
    -- This env is the designated validation target for changes aimed at the env it validates.
    [is_validation_target]  BIT             NOT NULL CONSTRAINT [DF_adba_app_environment_valtarget] DEFAULT ((0)),
    -- Self-link: WHICH prod app_env this non-prod env validates (NULL for prod rows).
    [validates_app_env_id]  INT             NULL,
    -- Comparability metadata, refreshed by collection or the importer; disclosed on evidence.
    [comparability]         NVARCHAR (MAX)  NULL,              -- JSON: {size_gb, edition, rowcount_ratio, last_refreshed_utc}
    [enabled]               BIT             NOT NULL CONSTRAINT [DF_adba_app_environment_enabled] DEFAULT ((1)),
    [modified_utc]          DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_app_environment_modified_utc] DEFAULT (SYSUTCDATETIME()),
    [modified_by]           SYSNAME         NOT NULL CONSTRAINT [DF_adba_app_environment_modified_by]  DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_app_environment] PRIMARY KEY CLUSTERED ([app_env_id] ASC),
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_app_environment_env]
        CHECK ([env_type]=N'dev' OR [env_type]=N'test' OR [env_type]=N'uat'
            OR [env_type]=N'preprod' OR [env_type]=N'prod')
);
GO

CREATE UNIQUE NONCLUSTERED INDEX [UX_adba_app_environment_map]
    ON [adba].[app_environment] ([application_id] ASC, [env_type] ASC, [sql_instance] ASC, [database_name] ASC);
GO

-- Dispatch-time lookup: (sql_instance, database_name) -> owning application(s).
CREATE NONCLUSTERED INDEX [IX_adba_app_environment_lookup]
    ON [adba].[app_environment] ([sql_instance] ASC, [database_name] ASC)
    INCLUDE ([application_id], [env_type]);
GO
