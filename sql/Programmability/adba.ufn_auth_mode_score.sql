-- adba.ufn_auth_mode_score — weak-authentication posture score (check K4, security
-- defaults). Inline TVF so the scoring is unit-testable in tSQLt (breach / OK paths)
-- without depending on the test instance's real auth mode.
--
-- Two deterministic catalog-visible signals, one point each (comparator warn '>=1', crit '>=2'):
--   +1  mixed-mode authentication enabled (SERVERPROPERTY IsIntegratedSecurityOnly = 0)
--   +1  the built-in 'sa' principal (principal_id = 1) is ENABLED
-- Deliberately NOT scored: 'sa' merely renamed-but-disabled (CIS cosmetic, would flag every
-- instance forever) and per-login password-policy posture (login-count-dependent noise) —
-- both documented as out of the deterministic v1 cut in docs/check-catalog-impl.md.
CREATE FUNCTION [adba].[ufn_auth_mode_score]
(
    @mixed_mode BIT,
    @sa_enabled BIT
)
RETURNS TABLE
AS
RETURN
    SELECT score = CONVERT(DECIMAL(9, 5),
          CASE WHEN @mixed_mode = 1 THEN 1 ELSE 0 END
        + CASE WHEN @sa_enabled = 1 THEN 1 ELSE 0 END);
GO
