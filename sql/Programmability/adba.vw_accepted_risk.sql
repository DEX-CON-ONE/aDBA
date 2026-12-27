-- adba.vw_accepted_risk — the acceptances in force now (adba.risk_acceptance), one per check.
CREATE VIEW [adba].[vw_accepted_risk]
AS
SELECT check_id, acceptance_id, canon_ref, check_name, reason, accepted_by, accepted_utc, expires_utc
FROM (SELECT r.*, rn = ROW_NUMBER() OVER (PARTITION BY r.check_id ORDER BY r.expires_utc DESC, r.acceptance_id DESC)
      FROM adba.risk_acceptance r
      WHERE r.revoked_utc IS NULL AND r.expires_utc > SYSUTCDATETIME()) x
WHERE x.rn = 1;
GO
