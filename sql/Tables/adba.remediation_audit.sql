-- adba.remediation_audit — append-only "what did the robot do, and why" ledger (ADR-005 "Audit").
--
-- Every remediation ATTEMPT writes a row here — dispatched, deferred, blocked, executed,
-- failed. This is the compliance record and the source for the detailed notification (ADR-007).
-- Append-only by convention: the engine only ever INSERTs; it never UPDATEs/DELETEs a row.
--
-- Columns:
--   * trigger_ref       : the check / perf-finding id that triggered the action (free text id).
--   * before_snapshot / after_snapshot : captured state around execution (text/JSON).
--   * window_id         : the maintenance window in force (NULL if not window-gated / none open).
--   * guard_results     : JSON/text of every guard evaluated and its pass/fail (audit of the gate).
--   * approval_id       : the approval row if this went the APPROVAL path (NULL for SAFE_AUTO).
--   * outcome           : success | failed | deferred | blocked  (the attempt's terminal state).
--   * actor             : 'system' for unattended SAFE_AUTO; the approver login for approved runs.
--
-- CHANGE-MANAGEMENT EXTENSION (ADR-013 §2.1/§2.3/§4/§9, D9, CM-2/CM-3a):
--   * resolved_impact / resolved_change_class : the CM-2 impact-classification stamp,
--     computed by usp_remediation_dispatch on EVERY dispatch (managed or not) and recorded
--     here for audit. In v1 this is AUDIT-ONLY — it drives no scheduling decision; the
--     existing requires_window/guard/approval branches are unchanged (ADR-013 §2.3/§9
--     compatibility rule, CM-2 AC6). Nullable because pre-CM-2 rows (and any dispatch that
--     somehow bypasses the classification, defensively) have none.
--   * change_id : logical ref -> adba.change_request (CM-3a). INSERT-time only, append-only
--     contract intact. NULL in v1 for every row (no code path writes change_request yet,
--     CM-3a AC2) and NULL for any unmanaged dispatch even after the v1.1 lifecycle engine
--     lands. A non-NULL audit row with a NULL change_id in change_managed mode is, by
--     definition, an unauthorised change — the detective control (adba.vw_change_metrics,
--     CM-7a) targets exactly this column.
CREATE TABLE [adba].[remediation_audit]
(
    [audit_id]        BIGINT          IDENTITY (1, 1) NOT NULL,
    [sql_instance]    VARCHAR  (32)   NOT NULL,
    [action_code]     NVARCHAR (64)   NOT NULL,
    [tier]            NVARCHAR (16)   NOT NULL,
    [trigger_ref]     NVARCHAR (256)  NULL,
    [before_snapshot] NVARCHAR (MAX)  NULL,
    [after_snapshot]  NVARCHAR (MAX)  NULL,
    [window_id]       INT             NULL,
    [guard_results]   NVARCHAR (MAX)  NULL,
    [approval_id]     BIGINT          NULL,
    [outcome]         NVARCHAR (16)   NOT NULL,
    [error_text]      NVARCHAR (MAX)  NULL,
    [actor]           SYSNAME         NOT NULL CONSTRAINT [DF_adba_remediation_audit_actor] DEFAULT (N'system'),
    -- CM-2 audit-only impact stamp (nullable; drives no v1 behaviour — see header note).
    [resolved_impact]      NVARCHAR (24) NULL,
    [resolved_change_class] NVARCHAR (16) NULL,
    -- CM-3a logical ref -> adba.change_request (nullable, INSERT-time only; zero writers in v1).
    [change_id]       BIGINT          NULL,
    [started_utc]     DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_remediation_audit_started_utc] DEFAULT (SYSUTCDATETIME()),
    [completed_utc]   DATETIME2 (3)   NULL,
    -- The SQL login that wrote the row. actor is the person it names; the login cannot be made up.
    -- Empty in rows from before this column existed. Last, so that an upgrade adds it without rebuilding the table.
    [login_name]      SYSNAME         NULL CONSTRAINT [DF_adba_remediation_audit_login] DEFAULT (ORIGINAL_LOGIN()),
    CONSTRAINT [PK_adba_remediation_audit] PRIMARY KEY CLUSTERED ([audit_id] ASC),
    -- window_id / approval_id / change_id are kept as LOGICAL references (no enforced FK):
    -- the audit ledger is append-only and must survive maintenance-window / approval /
    -- incident / change_request pruning, and an enforced FK onto maintenance_window would
    -- also block tSQLt.FakeTable (sp_rename) on that table. Referential intent is
    -- documented, not enforced.
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_remediation_audit_tier]
        CHECK ([tier]=N'APPROVAL' OR [tier]=N'SAFE_AUTO'),
    CONSTRAINT [CK_adba_remediation_audit_outcome]
        CHECK ([outcome]=N'blocked' OR [outcome]=N'deferred' OR [outcome]=N'failed' OR [outcome]=N'success'),
    CONSTRAINT [CK_adba_remediation_audit_impact]
        CHECK ([resolved_impact] IS NULL OR [resolved_impact]=N'CONDITIONAL'
            OR [resolved_impact]=N'NON_IMPACTING' OR [resolved_impact]=N'PERFORMANCE_IMPACTING'
            OR [resolved_impact]=N'SERVICE_AFFECTING'),
    CONSTRAINT [CK_adba_remediation_audit_change_class]
        CHECK ([resolved_change_class] IS NULL OR [resolved_change_class]=N'emergency'
            OR [resolved_change_class]=N'normal' OR [resolved_change_class]=N'standard')
);
GO

CREATE NONCLUSTERED INDEX [IX_adba_remediation_audit_instance_action]
    ON [adba].[remediation_audit] ([sql_instance] ASC, [action_code] ASC, [started_utc] DESC)
    INCLUDE ([outcome], [tier]);
GO
