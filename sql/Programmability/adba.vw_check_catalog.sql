-- =============================================================================
-- adba.vw_check_catalog — the unified v1 health-check catalog read surface.
-- =============================================================================
-- Joins the vendored check engine config (dbo.sqlwatch_config_check — query, thresholds,
-- enabled, frequency) to aDBA's per-check semantics (adba.check_meta — canon ref/domain,
-- severity, escalation tier, adaptive flag + metric, linked remediation action). This is
-- the single surface the console, the daily digest, the proactive loop (ADR-006) and the
-- catalog-completeness tests read, so they never have to re-join the sidecar by hand.
--
-- For an adaptive (✅) check it also surfaces the CURRENT per-instance dynamic warn/crit
-- resolved through adba.vw_metric_threshold (ADR-012) for THIS instance, so an operator can
-- see the effective dynamic threshold next to the canon static guard-rail. Static (⛳) checks
-- show NULL dynamic thresholds and rely on the vendored static threshold columns.
-- =============================================================================
CREATE VIEW [adba].[vw_check_catalog]
AS
    SELECT
        cm.check_id,
        cm.canon_ref,
        cm.domain,
        -- A fanned-out canon row (D1/J1/J2) has no negative-id sqlwatch_config_check row, so its
        -- engine columns come from the expand_by='Database' template instead. COALESCE keeps every
        -- canon_ref exposed exactly once regardless of whether expansion has run on this instance.
        COALESCE(cc.check_name, ct.check_name) AS check_name,
        cm.detects,
        cm.signal_source,
        cm.severity,
        cm.escalation_tier,
        cm.is_adaptive,
        cm.adaptive_metric_key,
        cm.action_code,
        -- vendored static guard-rail thresholds (canon defaults for ⛳ checks; the floor/
        -- ceiling guard for ✅ checks). Templated canon rows fall back to the template's guards.
        COALESCE(cc.check_threshold_warning,  ct.check_threshold_warning)  AS static_threshold_warning,
        COALESCE(cc.check_threshold_critical, ct.check_threshold_critical) AS static_threshold_critical,
        COALESCE(cc.check_frequency_minutes,  ct.check_frequency_minutes)  AS check_frequency_minutes,
        COALESCE(cc.check_enabled,            ct.template_enabled)         AS check_enabled,
        -- current dynamic thresholds for adaptive checks on THIS instance (NULL for static
        -- checks or before a baseline exists -> the static guard governs).
        dyn.warn_threshold  AS dynamic_warn_threshold,
        dyn.crit_threshold  AS dynamic_crit_threshold,
        dyn.threshold_source AS dynamic_threshold_source,
        cm.enabled          AS meta_enabled
    FROM adba.check_meta AS cm
    -- LEFT JOIN (not INNER): the three fanned-out canon rows have no negative-id config row.
    LEFT JOIN dbo.sqlwatch_config_check AS cc
        ON cc.check_id = cm.check_id
    -- Bridge to the expand_by='Database' template for fanned-out canon rows.
    LEFT JOIN dbo.sqlwatch_config_check_template AS ct
        ON ct.check_template_id = cm.check_template_id
    OUTER APPLY (
        SELECT TOP (1) vt.warn_threshold, vt.crit_threshold, vt.threshold_source
        FROM adba.vw_metric_threshold AS vt
        WHERE cm.is_adaptive = 1
          AND vt.metric_key = cm.adaptive_metric_key
          AND vt.sql_instance = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'))
        ORDER BY vt.computed_utc DESC
    ) AS dyn;
GO
