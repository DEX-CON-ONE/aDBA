-- =============================================================================
-- adba.vw_unauthorised_change — the "structurally zero" detective control (ADR-013 §11,
-- CHANGE_MANAGEMENT.md §11, D9, CM-7a).
-- =============================================================================
-- Every EXECUTED remediation_audit row (outcome = 'success') that carries a NULL change_id
-- is, by the design's own definition, an unauthorised change IN A CHANGE-MANAGED CONTEXT:
-- an auditable mutation with no corresponding change_request. The target
-- is zero, and this view makes it checkable.
--
-- v1 HONESTY NOTE: change_id is NULL for every row in v1 (CM-3a: the change_request
-- lifecycle engine that populates it is CM-3b, v1.1) — INCLUDING unmanaged installs where a
-- NULL change_id is the CORRECT, expected state forever (ADR-013 invariant 1: no
-- adba.application rows means no change_request should exist at all). This view therefore
-- deliberately scopes to targets that ARE change-managed (resolved via adba.application /
-- adba.app_environment), so it reports true "gaps" rather than flagging every unmanaged
-- install as a false positive. On a v1 install (no CM-3b yet) this naturally returns zero
-- rows for everyone: an unmanaged instance is correctly excluded, and a managed instance
-- has not yet had the chance to leave a gap because nothing writes change_request yet.
-- =============================================================================
CREATE VIEW [adba].[vw_unauthorised_change]
AS
    SELECT
        ra.audit_id,
        ra.sql_instance,
        ra.action_code,
        ra.tier,
        ra.resolved_impact,
        ra.resolved_change_class,
        ra.started_utc,
        ra.completed_utc,
        app.application_id
    FROM adba.remediation_audit ra
    JOIN adba.app_environment ae
        ON ae.sql_instance = ra.sql_instance
       AND ae.enabled = 1
    JOIN adba.application app
        ON app.application_id = ae.application_id
       AND app.enabled = 1
    WHERE ra.outcome = N'success'
      AND ra.change_id IS NULL;
GO
