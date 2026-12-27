-- adba.vw_accepted_risk — the acceptances in force now (adba.risk_acceptance), one per check.
-- One made while the check was at WARNING does not cover it at CRITICAL.
CREATE VIEW [adba].[vw_accepted_risk]
AS
SELECT check_id, acceptance_id, canon_ref, check_name, reason, accepted_by, accepted_utc, expires_utc
FROM (SELECT r.*, rn = ROW_NUMBER() OVER (PARTITION BY r.check_id ORDER BY r.expires_utc DESC, r.acceptance_id DESC)
      FROM adba.risk_acceptance r
      WHERE r.revoked_utc IS NULL AND r.expires_utc > SYSUTCDATETIME()) x
WHERE x.rn = 1
  AND NOT (ISNULL(x.accepted_status, 'WARNING') <> 'CRITICAL'
           AND EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_check mc
                       WHERE mc.check_id = x.check_id AND mc.last_check_status = 'CRITICAL'
                         AND mc.sql_instance = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName'))));
GO
