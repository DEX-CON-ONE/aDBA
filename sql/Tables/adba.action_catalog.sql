-- adba.action_catalog — the remediation action catalog (ADR-005 "Action catalog").
--
-- Every remediation is ONE config-as-data row here: its safety tier, whether it needs a
-- maintenance window, the named guard set to evaluate before it runs, reversibility +
-- how the undo is captured, the parameterised script the worker executes, default
-- thresholds, per-platform availability (ADR-011), and an enabled flag.
--
-- CONTENT: the FULL canon §2 action catalog is seeded in Seed.RemediationEngine.sql — every
-- action_code the check catalog (adba.check_meta) references, each with a real parameterised
-- script_template, guards, reversibility and per-platform flags. See docs/action-catalog-impl.md.
--
-- SECURITY: script_template is a *parameterised* T-SQL template owned by aDBA (committed,
-- code-reviewed), NEVER free-text from a check. The worker binds every value via sp_executesql
-- against a fixed typed contract and QUOTENAMEs identifiers; it never string-concats untrusted
-- input into the template (ADR-010). No secrets here.
--
-- DESIGN: tier resolution and the dispatch envelope read this table; see
-- adba.usp_remediation_dispatch (ADR-005 "Dispatch") and adba.usp_remediation_worker.
--
-- CHANGE-MANAGEMENT EXTENSION (ADR-013 / CHANGE_MANAGEMENT.md §2.1-§2.2, D9d, CM-2):
--   * service_impact         : NON_IMPACTING | PERFORMANCE_IMPACTING | SERVICE_AFFECTING |
--                              CONDITIONAL. v1 resolves CONDITIONAL to its documented
--                              worst-case class STATICALLY at seed time (guard-probe
--                              resolution at dispatch is a v1.1 refinement — no schema
--                              impact, CM-2 v1 scope note). Conservative default
--                              SERVICE_AFFECTING for any action this table doesn't know.
--   * validation_requirement : required | advisory | not_applicable (D9b, v1.1 consumer;
--                              the column is seeded now so the value is right when the
--                              validation flow lands — no re-seed migration later).
--   * change_class           : standard | normal | emergency (ITIL mapping). Escalation
--                              wins: a resolved 'normal'/'emergency' forces the non-auto
--                              path regardless of tier, mirroring a guard-failure downgrade.
--   v1 CONSUMPTION (deliberately narrow, CM-2/CM-3a): usp_remediation_dispatch stamps
--   resolved_impact + change_class onto the remediation_audit row (and, when the target is
--   change-managed, the change_request row) for AUDIT ONLY. It does NOT drive scheduling
--   in v1 — the impact-class scheduler (§2.3) activates in v1.1. On an unmanaged target
--   (zero adba.application rows) or any posture below change_managed, dispatch and
--   approved-execution behave EXACTLY as today: requires_window remains the only window
--   gate (SAFE_AUTO branch only), and approved APPROVAL-tier actions execute immediately
--   on decision (ADR-013 §2.3/§9 compatibility rule — CM-2 AC6).
CREATE TABLE [adba].[action_catalog]
(
    [action_code]           NVARCHAR (64)   NOT NULL,
    [display_name]          NVARCHAR (200)  NOT NULL,
    -- Safety tier. SAFE_AUTO may run unattended (behind window + guards); APPROVAL requires
    -- a human magic-link decision (ADR-008). A guard failure on a SAFE_AUTO action downgrades
    -- it to APPROVAL at dispatch time (it is not stored back here).
    [tier]                  NVARCHAR (16)   NOT NULL,
    -- Window-gated actions (e.g. backup, CHECKDB) only fire inside an open maintenance window;
    -- requested outside a window they DEFER (not skip), then escalate if the deadline passes.
    [requires_window]       BIT             NOT NULL CONSTRAINT [DF_adba_action_catalog_requires_window] DEFAULT ((0)),
    -- Comma-separated names of guards (adba.guard_definition.guard_name) to evaluate before run.
    -- NULL / '' = no guards. Resolved by adba.usp_guard_evaluate.
    [guard_set]             NVARCHAR (400)  NULL,
    [is_reversible]         BIT             NOT NULL CONSTRAINT [DF_adba_action_catalog_is_reversible] DEFAULT ((0)),
    -- How the undo is captured before the action runs (free description of the rollback strategy,
    -- e.g. 'capture prior sp_configure value', 'script CREATE INDEX before DROP'). NULL when
    -- the action is non-reversible (kill, backup) — the audit row records why.
    [rollback_capture]      NVARCHAR (1000) NULL,
    -- Parameterised T-SQL the worker runs (placeholders bound via sp_executesql, never concat).
    [script_template]       NVARCHAR (MAX)  NOT NULL,
    -- Default thresholds for this action as JSON (e.g. min blocking duration, victim count).
    -- Per-instance overrides live in adba.config; this is the committed default.
    [default_thresholds]    NVARCHAR (MAX)  NULL,
    -- Platform availability flags (ADR-011): box = on-prem/standalone SQL Server,
    -- ec2 = SQL on EC2, mi = Azure SQL Managed Instance. An action not available on a
    -- platform is never dispatched there.
    [available_box]         BIT             NOT NULL CONSTRAINT [DF_adba_action_catalog_avail_box] DEFAULT ((1)),
    [available_ec2]         BIT             NOT NULL CONSTRAINT [DF_adba_action_catalog_avail_ec2] DEFAULT ((1)),
    [available_mi]          BIT             NOT NULL CONSTRAINT [DF_adba_action_catalog_avail_mi]  DEFAULT ((1)),
    [enabled]               BIT             NOT NULL CONSTRAINT [DF_adba_action_catalog_enabled]   DEFAULT ((1)),
    -- CM-2 (ADR-013 §2.1, D9d): conservative default SERVICE_AFFECTING for any action this
    -- table doesn't explicitly seed a mapping for (§2.2 "unseeded/unknown actions default
    -- SERVICE_AFFECTING + advisory").
    [service_impact]         NVARCHAR (24)  NOT NULL
        CONSTRAINT [DF_adba_action_catalog_impact] DEFAULT (N'SERVICE_AFFECTING'),
    [validation_requirement] NVARCHAR (16)  NOT NULL
        CONSTRAINT [DF_adba_action_catalog_valreq] DEFAULT (N'advisory'),
    [change_class]           NVARCHAR (16)  NOT NULL
        CONSTRAINT [DF_adba_action_catalog_chgclass] DEFAULT (N'normal'),
    -- May this action ever run without a person (ADR-005 allowlist)? Part of the shipped catalogue:
    -- adba.usp_set_action and adba.usp_set_remediation_mode refuse SAFE_AUTO where it is 0.
    [auto_allowed]          BIT             NOT NULL CONSTRAINT [DF_adba_action_catalog_auto_allowed] DEFAULT ((0)),
    [modified_utc]          DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_action_catalog_modified_utc] DEFAULT (SYSUTCDATETIME()),
    [modified_by]           SYSNAME         NOT NULL CONSTRAINT [DF_adba_action_catalog_modified_by]  DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_action_catalog] PRIMARY KEY CLUSTERED ([action_code] ASC),
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_action_catalog_tier] CHECK ([tier]=N'APPROVAL' OR [tier]=N'SAFE_AUTO'),
    CONSTRAINT [CK_adba_action_catalog_impact]
        CHECK ([service_impact]=N'CONDITIONAL' OR [service_impact]=N'NON_IMPACTING'
            OR [service_impact]=N'PERFORMANCE_IMPACTING' OR [service_impact]=N'SERVICE_AFFECTING'),
    CONSTRAINT [CK_adba_action_catalog_valreq]
        CHECK ([validation_requirement]=N'advisory' OR [validation_requirement]=N'not_applicable'
            OR [validation_requirement]=N'required'),
    CONSTRAINT [CK_adba_action_catalog_chgclass]
        CHECK ([change_class]=N'emergency' OR [change_class]=N'normal' OR [change_class]=N'standard')
);
GO
