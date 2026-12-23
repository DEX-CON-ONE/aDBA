-- adba.ufn_cert_expiry_score — normalized breach score for certificate expiry (check K1,
-- security defaults). Inline TVF so the windowing logic is unit-testable in tSQLt
-- (breach / warn / OK / already-expired paths) without needing a real certificate.
--
-- Score contract (matches the engine comparator convention warning '>=0.5' / critical '>=1'):
--   1.0  expired, or expires within 30 days  → critical
--   0.5  expires within 90 days              → warning
--   0.0  more than 90 days of life left      → OK
--   NULL days-to-expiry (no expiry recorded) → 0.0 (fail-quiet: no false page on odd metadata).
CREATE FUNCTION [adba].[ufn_cert_expiry_score]
(
    @days_to_expiry INT
)
RETURNS TABLE
AS
RETURN
    SELECT score = CONVERT(DECIMAL(9, 5),
        CASE
            WHEN @days_to_expiry IS NULL  THEN 0.0
            WHEN @days_to_expiry <= 30    THEN 1.0
            WHEN @days_to_expiry <= 90    THEN 0.5
            ELSE 0.0
        END);
GO
