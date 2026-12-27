-- =============================================================================
-- adba.vw_change_metrics — CAB/DORA change metrics, free over existing tables (ADR-013 §11,
-- CHANGE_MANAGEMENT.md §11, D9, CM-7a).
-- =============================================================================
-- One row per (sql_instance, application_id, change_class, resolved_impact) bucket:
--   * change volume in the bucket (adba.change_request row count).
--   * change-fail rate: the proportion of that bucket's linked implementation audit rows
--     whose outcome = 'failed' (adba.remediation_audit via change_request.implementation_audit_id).
--   * lead time: average requested_utc -> closed_utc, in minutes (NULL until any close).
--
-- Every change counts, automatic or approved, on every server.
-- =============================================================================
CREATE VIEW [adba].[vw_change_metrics]
AS
    SELECT
        cr.sql_instance,
        cr.application_id,
        cr.change_class,
        cr.resolved_impact,
        change_count        = COUNT(*),
        failed_count         = SUM(CASE WHEN ra.outcome = N'failed' THEN 1 ELSE 0 END),
        change_fail_rate     = CAST(SUM(CASE WHEN ra.outcome = N'failed' THEN 1 ELSE 0 END) AS FLOAT)
                                    / NULLIF(SUM(CASE WHEN ra.outcome IS NOT NULL THEN 1 ELSE 0 END), 0),
        avg_lead_time_minutes = AVG(CASE WHEN cr.closed_utc IS NOT NULL
                                          THEN CAST(DATEDIFF(MINUTE, cr.requested_utc, cr.closed_utc) AS FLOAT)
                                          ELSE NULL END),
        open_count            = SUM(CASE WHEN cr.closed_utc IS NULL THEN 1 ELSE 0 END),
        closed_count          = SUM(CASE WHEN cr.closed_utc IS NOT NULL THEN 1 ELSE 0 END)
    FROM adba.change_request cr
    LEFT JOIN adba.remediation_audit ra
        ON ra.audit_id = cr.implementation_audit_id
    GROUP BY cr.sql_instance, cr.application_id, cr.change_class, cr.resolved_impact;
GO
