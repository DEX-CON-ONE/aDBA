-- adba.check_meta — aDBA's per-check metadata sidecar for the v1 health-check catalog
-- (domains A–J, docs/OPERATIONAL_CANON_v1.md §1).
--
-- WHY a sidecar: the detection brain reuses the vendored SQLWATCH check engine
-- (dbo.sqlwatch_config_check + dbo.usp_sqlwatch_internal_process_checks) so we do NOT
-- reinvent scheduling, threshold comparison, flapping or action dispatch. But the vendored
-- schema has no concept of aDBA's product semantics — canon domain, severity, the §3
-- escalation tier, whether a check is adaptive (ADR-012) and which baseline metric it reads,
-- and the canon §2 remediation action it links to. Those extras live HERE, keyed 1:1 to the
-- vendored check by check_id (the shipped checks use the reserved NEGATIVE check_id range so
-- a future SQLWATCH re-vendor never collides with operator-authored positive-id checks).
--
-- This table is config-as-data: the post-deploy MERGE (Seed.CheckCatalog.sql) seeds the v1
-- catalog idempotently and never overwrites an operator-edited row (user_modified guard),
-- mirroring the vendored dbo.sqlwatch_config_check shipped-check convention.
--
-- ADAPTIVE WIRING (ADR-012): for an adaptive (✅) check, is_adaptive=1 and adaptive_metric_key
-- names a row in adba.baseline_metric. The check's detection query reads its dynamic warn/crit
-- from adba.vw_metric_threshold / adba.ufn_dynamic_threshold (per-instance baseline, clamped to
-- the canon static floor/ceiling). Static (⛳) checks leave is_adaptive=0 and rely on the
-- vendored check_threshold_warning/critical guard-rails seeded from the canon defaults.
--
-- We intentionally do NOT add a FK to dbo.sqlwatch_config_check: that config table is not
-- imported into the central repo (same reasoning as dbo.sqlwatch_meta_check), and the seed
-- maintains referential integrity by MERGE-ing both sides together.
--
-- CHECK constraints are written as explicit ORs (SQL Server's normalized stored form) so a
-- re-publish is a TRUE no-op delta and DacFx does not re-script them (the DacFx churn lesson,
-- mirrors adba.config / adba.baseline_metric).
CREATE TABLE [adba].[check_meta]
(
    -- 1:1 with dbo.sqlwatch_config_check.check_id (negative = shipped aDBA check).
    [check_id]              BIGINT          NOT NULL,
    -- Canon §1 stable reference, e.g. N'A1','B2','J3' — the contract key tests assert against.
    [canon_ref]             VARCHAR (8)     NOT NULL,
    -- Canon domain letter A–J (derived from canon_ref but stored for cheap grouping/digests),
    -- plus the 2026-07 catalog-extension domains K (security defaults), L (modern-features
    -- posture), M (CU currency) and N (Arc/Fabric change-feed mirroring).
    [domain]                CHAR (1)        NOT NULL,
    -- aDBA severity (canon §1 Sev column). Escalation tier (canon §3) is derived from this
    -- but stored explicitly so an operator can re-tier without code.
    [severity]              NVARCHAR (12)   NOT NULL,
    [escalation_tier]       NVARCHAR (12)   NOT NULL,
    -- Adaptive (✅, ADR-012) vs static (⛳). When adaptive, adaptive_metric_key must name an
    -- adba.baseline_metric row whose dynamic threshold this check consumes.
    [is_adaptive]           BIT             NOT NULL CONSTRAINT [DF_adba_check_meta_is_adaptive] DEFAULT ((0)),
    [adaptive_metric_key]   NVARCHAR (128)  NULL,
    -- Optional canon §2 remediation linkage (an adba.action_catalog.action_code). NULL =
    -- detection-only in v1 (e.g. H1 config-drift is detection-only).
    [action_code]           NVARCHAR (64)   NULL,
    -- Free description of WHAT the check detects + the canon signal source (operator-facing).
    [detects]               NVARCHAR (512)  NULL,
    [signal_source]         NVARCHAR (256)  NULL,
    -- Bridge for per-DB fan-out (expand_by='Database'): when a canon check is materialised as
    -- one positive-id dbo.sqlwatch_config_check per is_current=1 user DB, those expanded checks
    -- have no 1:1 check_meta row (their ids are runtime IDENTITY values that churn as DBs come
    -- and go). Instead THIS canon row — kept at its reserved negative sentinel check_id — carries
    -- the dbo.sqlwatch_config_check_template id, so adba.usp_process_alerts can resolve canon
    -- semantics for EVERY expanded instance via dbo.sqlwatch_config_check.check_template_id.
    -- NULL = an instance-scoped check with a direct 1:1 negative-id sqlwatch_config_check row
    -- (the default for all non-fanned-out checks). Trailing nullable add -> DacFx ALTER ADD,
    -- no table rebuild.
    [check_template_id]     SMALLINT        NULL,
    -- Operator-edited guard: the seed never overwrites a row flagged user_modified=1.
    [user_modified]         BIT             NOT NULL CONSTRAINT [DF_adba_check_meta_user_modified] DEFAULT ((0)),
    [enabled]               BIT             NOT NULL CONSTRAINT [DF_adba_check_meta_enabled]       DEFAULT ((1)),
    [modified_utc]          DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_check_meta_modified_utc]  DEFAULT (SYSUTCDATETIME()),
    [modified_by]           SYSNAME         NOT NULL CONSTRAINT [DF_adba_check_meta_modified_by]   DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_check_meta] PRIMARY KEY CLUSTERED ([check_id] ASC),
    CONSTRAINT [UQ_adba_check_meta_canon_ref] UNIQUE ([canon_ref]),
    -- explicit-OR normalized constraints (re-publish no-op).
    CONSTRAINT [CK_adba_check_meta_severity]
        CHECK ([severity]=N'Info' OR [severity]=N'Warning' OR [severity]=N'Critical' OR [severity]=N'Emergency'),
    CONSTRAINT [CK_adba_check_meta_tier]
        CHECK ([escalation_tier]=N'Info' OR [escalation_tier]=N'Warning' OR [escalation_tier]=N'Critical' OR [escalation_tier]=N'Emergency'),
    CONSTRAINT [CK_adba_check_meta_domain]
        CHECK ([domain]=N'A' OR [domain]=N'B' OR [domain]=N'C' OR [domain]=N'D' OR [domain]=N'E'
            OR [domain]=N'F' OR [domain]=N'G' OR [domain]=N'H' OR [domain]=N'I' OR [domain]=N'J'
            OR [domain]=N'K' OR [domain]=N'L' OR [domain]=N'M' OR [domain]=N'N'),
    -- adaptive checks must name a metric key; static checks must not.
    CONSTRAINT [CK_adba_check_meta_adaptive_metric]
        CHECK (([is_adaptive]=(1) AND [adaptive_metric_key] IS NOT NULL)
            OR ([is_adaptive]=(0) AND [adaptive_metric_key] IS NULL))
);
GO
