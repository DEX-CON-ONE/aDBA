-- adba.catalog_audit — append-only ledger of every change to action_catalog governance
-- columns (ADR-013 §7, CHANGE_MANAGEMENT.md §7, D-9, CM-3a landed dark / CM-4 activates it
-- in v1.1).
--
-- Auditor-facing: "who approved putting this action on the auto list, and is it still
-- attested". Scope (CHANGE_MANAGEMENT.md §7): action_catalog governance columns
-- (tier, service_impact, validation_requirement, change_class, enabled, guard_set), PLUS
-- adba.change_connector governance columns (base_url, state_map, field_map, secret_ref,
-- enabled — CM-6, v1.2) and adba.application governance columns (change_posture,
-- change_authority, connector_code, approvals_required — CM-1/CM-3b).
--
-- Landed DARK in v1 (CM-3a): the table + its append-only contract ship now; the
-- catalog_change meta-action, the trigger/writer, and the quarterly attestation digest are
-- CM-4 (v1.1). APPEND-ONLY BY CONVENTION — the engine only ever INSERTs; it never
-- UPDATEs/DELETEs a row (same discipline as adba.remediation_audit).
--
-- action_code / approval_id are LOGICAL references (no enforced FK — house rule so
-- tSQLt.FakeTable keeps working on the parent tables, and the ledger must survive
-- action_catalog row lifecycle / approval pruning).
CREATE TABLE [adba].[catalog_audit]
(
    [catalog_audit_id] BIGINT         IDENTITY (1, 1) NOT NULL,
    [action_code]      NVARCHAR (64)  NOT NULL,        -- logical ref -> adba.action_catalog (or connector_code / application name — see object_kind)
    -- What KIND of governed object this row is about (the ledger's scope spans three tables
    -- per §7 — action_catalog is the primary case; object_kind disambiguates the others so
    -- one append-only ledger serves all three without three near-identical tables).
    [object_kind]      NVARCHAR (16)  NOT NULL CONSTRAINT [DF_adba_catalog_audit_object_kind] DEFAULT (N'action_catalog'),
    [column_name]      NVARCHAR (128) NOT NULL,
    [old_value]        NVARCHAR (MAX) NULL,
    [new_value]        NVARCHAR (MAX) NULL,
    [approval_id]      BIGINT         NULL,            -- logical ref -> adba.approval; NULL = a direct (ungoverned) T-SQL edit
    [actor]            SYSNAME        NOT NULL CONSTRAINT [DF_adba_catalog_audit_actor] DEFAULT (SUSER_SNAME()),
    [changed_utc]      DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_catalog_audit_changed_utc] DEFAULT (SYSUTCDATETIME()),
    CONSTRAINT [PK_adba_catalog_audit] PRIMARY KEY CLUSTERED ([catalog_audit_id] ASC),
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_catalog_audit_object_kind]
        CHECK ([object_kind]=N'action_catalog' OR [object_kind]=N'application' OR [object_kind]=N'change_connector')
);
GO

CREATE NONCLUSTERED INDEX [IX_adba_catalog_audit_lookup]
    ON [adba].[catalog_audit] ([object_kind] ASC, [action_code] ASC, [changed_utc] DESC)
    INCLUDE ([column_name], [approval_id]);
GO
