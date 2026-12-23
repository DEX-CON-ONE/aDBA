-- adba.vw_fleet_finding — every open finding on every approved server (ADR-003). For example, who
-- else has an old backup:
--   SELECT * FROM adba.vw_fleet_finding WHERE canon_ref = 'B1';
-- Findings come from each server's latest summary (its 100 worst); check monitoring_status before
-- trusting the findings of a server that has stopped.
CREATE VIEW [adba].[vw_fleet_finding]
AS
SELECT s.sql_instance, v.display_name, v.monitoring_status, f.canon_ref, f.check_name, f.domain, f.severity, f.check_status,
       -- TRY_CONVERT: one server's odd value must not break the view for all of them.
       check_value = TRY_CONVERT(REAL, f.check_value), baseline_threshold = TRY_CONVERT(REAL, f.baseline_threshold), f.detects,
       last_evaluated_utc = TRY_CONVERT(DATETIME2 (0), f.last_evaluated_utc, 126), last_ok_utc = TRY_CONVERT(DATETIME2 (0), f.last_ok_utc, 126)
FROM adba.fleet_instance_state s
JOIN adba.vw_fleet_status v ON v.sql_instance = s.sql_instance
CROSS APPLY OPENJSON(s.summary_json, N'$.findings')
WITH
(
    canon_ref          VARCHAR  (8),
    check_name         NVARCHAR (256),
    domain             CHAR     (1),
    severity           NVARCHAR (12),
    check_status       VARCHAR  (15),
    check_value        NVARCHAR (50),
    baseline_threshold NVARCHAR (50),
    detects            NVARCHAR (512),
    last_evaluated_utc NVARCHAR (40),
    last_ok_utc        NVARCHAR (40)
) f;
GO
