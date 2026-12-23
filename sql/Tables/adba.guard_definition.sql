-- adba.guard_definition — the guard framework registry (ADR-005 "Guards").
--
-- Guards are pre-execution predicates. A SAFE-AUTO action names a guard_set (comma-separated
-- guard_name list) in adba.action_catalog; adba.usp_guard_evaluate runs each named guard and,
-- if ANY fails, the dispatcher DOWNGRADES the action to APPROVAL (never proceeds unattended).
--
-- This table is config-as-data describing the guards and their thresholds. The kill-blocker
-- guard (ADR-005, SAFE-AUTO #7) decomposes into the sharpest set:
--   * app_allowlist   : the blocker's login/app must be on a safe-app allowlist.
--   * small_rollback  : the blocker must NOT hold a large open transaction (cheap to kill).
--   * victim_count    : blocking duration AND victim count must exceed thresholds (worth it).
--   * not_system      : the blocker must NOT be a system/backup/replication/Agent/HADR session.
--
-- guard_kind classifies HOW the guard is evaluated:
--   * scalar_fn : evaluated by a deterministic adba.ufn_guard_* function returning 0/1
--                 (the worked guard below — adba.ufn_guard_small_rollback).
--   * allowlist : evaluated against an allowlist config value (config_json holds the list).
--   * threshold : evaluated by comparing live context to numeric thresholds in config_json.
--
-- config_json carries the guard's tunables (thresholds / allowlist) as JSON. No secrets.
CREATE TABLE [adba].[guard_definition]
(
    [guard_name]    NVARCHAR (64)   NOT NULL,
    [display_name]  NVARCHAR (200)  NOT NULL,
    [guard_kind]    NVARCHAR (16)   NOT NULL,
    [description]   NVARCHAR (1000) NULL,
    -- Tunables (thresholds / allowlist members) as JSON. e.g.
    --   {"max_rollback_log_bytes": 10485760}  for small_rollback
    --   {"allowed_apps": ["MyAppPool","ETL.Service"]}  for app_allowlist
    [config_json]   NVARCHAR (MAX)  NULL,
    [enabled]       BIT             NOT NULL CONSTRAINT [DF_adba_guard_definition_enabled]     DEFAULT ((1)),
    [modified_utc]  DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_guard_definition_modified_utc] DEFAULT (SYSUTCDATETIME()),
    [modified_by]   SYSNAME         NOT NULL CONSTRAINT [DF_adba_guard_definition_modified_by]  DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_guard_definition] PRIMARY KEY CLUSTERED ([guard_name] ASC),
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_guard_definition_kind]
        CHECK ([guard_kind]=N'threshold' OR [guard_kind]=N'allowlist' OR [guard_kind]=N'scalar_fn')
);
GO
