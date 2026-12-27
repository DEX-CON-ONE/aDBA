-- =============================================================================
-- adba.vw_unauthorised_change — the "structurally zero" detective control (ADR-013 §11,
-- CHANGE_MANAGEMENT.md §11, D9, CM-7a).
-- =============================================================================
-- An executed fix (outcome 'success') on a registered application with no adba.change_request
-- behind it. The dispatcher links every fix to one, so this should stay empty: a row means that
-- something ran outside it, or ran before change records were introduced.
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
