-- adba.change_request — the RFC (ADR-013 §4, CHANGE_MANAGEMENT.md §4, D9c, CM-3a).
--
-- Extends — does NOT replace — adba.incident/adba.approval. One row per change, at every
-- tier, in any managed posture. Landed DARK in v1 (CM-3a): the table, its CHECK-enforced
-- state machine, and every column are shipped now (cheap under the DACPAC/append-only
-- discipline — D-10) but NO code path writes a row yet. The lifecycle engine that mints,
-- advances, schedules and closes these rows is CM-3b (v1.1).
--
-- v1 CONSUMPTION: none. adba.usp_remediation_dispatch computes resolved_impact/change_class
-- and stamps them onto adba.remediation_audit for every dispatch (CM-2, audit-only); it does
-- NOT open a change_request row. `adba.vw_change_metrics` (CM-7a) reads this table and will
-- correctly report zero volume until CM-3b starts writing it.
--
-- STATE MACHINE (CHANGE_MANAGEMENT.md §4.1): draft -> validating -> validated |
-- validation_waived -> awaiting_approval -> approved -> scheduled -> implementing ->
-- implemented -> verified -> closed, with exits rejected | failed | rolled_back | cancelled.
-- Shortcut paths (CM-3b, documented here for the schema's sake): STANDARD (SAFE_AUTO,
-- managed posture) is born directly in 'implementing'; EMERGENCY (kill_blocker,
-- repair_corruption) is born retrospectively in 'implemented'; unmanaged targets never get
-- a row at all in v1.
--
-- application_id / incident_id / approval_id / implementation_audit_id / scheduled_window_id
-- are LOGICAL references (no enforced FK — house rule so tSQLt.FakeTable keeps working on
-- the referenced parent tables, and so this ledger can outlive maintenance_window/incident
-- pruning).
CREATE TABLE [adba].[change_request]
(
    [change_id]             BIGINT          IDENTITY (1, 1) NOT NULL,
    [sql_instance]          VARCHAR  (32)   NOT NULL,
    [application_id]        INT             NULL,             -- NULL = unmanaged/instance-scope
    [action_code]           NVARCHAR (64)   NOT NULL,          -- logical ref -> adba.action_catalog
    [tier]                  NVARCHAR (16)   NOT NULL,          -- SAFE_AUTO|APPROVAL (effective tier at dispatch)
    [change_class]          NVARCHAR (16)   NOT NULL,          -- standard|normal|emergency (resolved)
    [resolved_impact]       NVARCHAR (24)   NOT NULL,          -- NON_IMPACTING|PERFORMANCE_IMPACTING|SERVICE_AFFECTING (post guard-probe, v1.1)
    [state]                 NVARCHAR (24)   NOT NULL CONSTRAINT [DF_adba_change_request_state] DEFAULT (N'draft'),
    [trigger_ref]           NVARCHAR (256)  NULL,              -- same convention as remediation_audit.trigger_ref
    [target_ref]            NVARCHAR (512)  NULL,              -- db/object the change targets (display + reconciliation)
    [params]                NVARCHAR (MAX)  NULL,              -- the SAME typed $.params JSON the queue descriptor carries
    [risk_summary]          NVARCHAR (MAX)  NULL,              -- deterministic: guard set + impact + reversibility rendered as text
    [rollback_plan]         NVARCHAR (1000) NULL,              -- from action_catalog.rollback_capture at creation time
    -- validation (D9b, v1.1 consumer)
    [validation_state]         NVARCHAR (24)   NULL,           -- NULL|pending|passed|failed|waived
    [validation_waiver_reason] NVARCHAR (1000) NULL,
    [validation_waived_by]     SYSNAME         NULL,
    -- links (all logical refs, house style)
    [incident_id]              BIGINT       NULL,              -- when a normal-change incident was opened
    [approval_id]               BIGINT      NULL,              -- native decision of record (adba.approval)
    [implementation_audit_id]   BIGINT      NULL,               -- prod remediation_audit row
    -- scheduling (D9d, v1.1 consumer)
    [scheduled_window_id]   INT             NULL,              -- matched window (adba.ufn_window_resolve)
    [scheduled_for_utc]     DATETIME2 (3)   NULL,               -- computed next-open instant
    [unschedulable]         BIT             NOT NULL CONSTRAINT [DF_adba_change_request_unsched] DEFAULT ((0)),
    -- PIR (generalised ADR-006 verify loop, v1.1 consumer)
    [pir_result]            NVARCHAR (16)   NULL,              -- improved|no_change|regressed|not_measurable
    [pir_utc]               DATETIME2 (3)   NULL,
    -- external mirror (ITSM, v1.2 consumer — CM-6)
    [external_system]       NVARCHAR (16)   NULL,               -- SNOW|JSM|ADO
    [external_ref]          NVARCHAR (128)  NULL,               -- sys_id / issue key / work item id
    [external_state]        NVARCHAR (64)   NULL,               -- raw external state, mapped via state_map
    [requested_utc]         DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_change_request_requested] DEFAULT (SYSUTCDATETIME()),
    [closed_utc]            DATETIME2 (3)   NULL,
    [closed_outcome]        NVARCHAR (16)   NULL,               -- implemented|rejected|cancelled|failed|rolled_back
    [modified_utc]          DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_change_request_modified_utc] DEFAULT (SYSUTCDATETIME()),
    CONSTRAINT [PK_adba_change_request] PRIMARY KEY CLUSTERED ([change_id] ASC),
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_change_request_state] CHECK (
        [state]=N'closed' OR [state]=N'rolled_back' OR [state]=N'failed' OR [state]=N'cancelled'
     OR [state]=N'rejected' OR [state]=N'verified' OR [state]=N'implemented' OR [state]=N'implementing'
     OR [state]=N'scheduled' OR [state]=N'approved' OR [state]=N'awaiting_approval'
     OR [state]=N'validation_waived' OR [state]=N'validated' OR [state]=N'validating' OR [state]=N'draft'),
    CONSTRAINT [CK_adba_change_request_class]
        CHECK ([change_class]=N'emergency' OR [change_class]=N'normal' OR [change_class]=N'standard'),
    CONSTRAINT [CK_adba_change_request_impact]
        CHECK ([resolved_impact]=N'CONDITIONAL' OR [resolved_impact]=N'NON_IMPACTING'
            OR [resolved_impact]=N'PERFORMANCE_IMPACTING' OR [resolved_impact]=N'SERVICE_AFFECTING'),
    CONSTRAINT [CK_adba_change_request_tier]
        CHECK ([tier]=N'APPROVAL' OR [tier]=N'SAFE_AUTO'),
    CONSTRAINT [CK_adba_change_request_validation_state]
        CHECK ([validation_state] IS NULL OR [validation_state]=N'failed' OR [validation_state]=N'passed'
            OR [validation_state]=N'pending' OR [validation_state]=N'waived'),
    CONSTRAINT [CK_adba_change_request_pir_result]
        CHECK ([pir_result] IS NULL OR [pir_result]=N'improved' OR [pir_result]=N'no_change'
            OR [pir_result]=N'not_measurable' OR [pir_result]=N'regressed'),
    CONSTRAINT [CK_adba_change_request_external_system]
        CHECK ([external_system] IS NULL OR [external_system]=N'ADO' OR [external_system]=N'JSM' OR [external_system]=N'SNOW'),
    CONSTRAINT [CK_adba_change_request_closed_outcome]
        CHECK ([closed_outcome] IS NULL OR [closed_outcome]=N'cancelled' OR [closed_outcome]=N'failed'
            OR [closed_outcome]=N'implemented' OR [closed_outcome]=N'rejected' OR [closed_outcome]=N'rolled_back')
);
GO

CREATE NONCLUSTERED INDEX [IX_adba_change_request_open]
    ON [adba].[change_request] ([sql_instance] ASC, [state] ASC)
    INCLUDE ([action_code], [scheduled_for_utc], [application_id]);
GO

CREATE NONCLUSTERED INDEX [IX_adba_change_request_external]
    ON [adba].[change_request] ([external_system] ASC, [external_ref] ASC)
    WHERE [external_ref] IS NOT NULL;
GO
