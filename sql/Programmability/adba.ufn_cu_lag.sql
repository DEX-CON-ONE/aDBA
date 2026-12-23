-- adba.ufn_cu_lag — how many Cumulative Updates behind the shipped reference this
-- instance is (check M1, CU currency). Inline TVF so the logic is unit-testable with
-- a faked adba.cu_reference (breach / current / unknown-version paths in tSQLt).
--
-- Contract (honest, fail-quiet):
--   * @product_update_level is SERVERPROPERTY('ProductUpdateLevel'): 'CU<n>' when CU-serviced,
--     'RTM'/NULL otherwise → parsed CU level 0 (an unpatched RTM instance of a CU-serviced
--     major genuinely IS latest_cu CUs behind).
--   * A major version with no adba.cu_reference row returns 0 — aDBA makes NO claim about
--     versions it has not catalogued (future majors between aDBA releases, exotic builds).
--   * Instance ahead of the shipped reference (newer CU than our seed knows) returns 0.
CREATE FUNCTION [adba].[ufn_cu_lag]
(
    @product_major        INT,
    @product_update_level NVARCHAR (128)
)
RETURNS TABLE
AS
RETURN
    SELECT cus_behind = CONVERT(DECIMAL(9, 5),
        CASE
            WHEN r.product_major IS NULL        THEN 0  -- unknown major: no claim.
            WHEN r.latest_cu <= cur.cu_level    THEN 0  -- current, or ahead of the seed.
            ELSE r.latest_cu - cur.cu_level
        END)
    FROM (
        SELECT cu_level =
            CASE WHEN UPPER(LTRIM(RTRIM(ISNULL(@product_update_level, N'')))) LIKE N'CU%'
                 THEN ISNULL(TRY_CONVERT(INT,
                        SUBSTRING(UPPER(LTRIM(RTRIM(@product_update_level))), 3, 10)), 0)
                 ELSE 0
            END
    ) AS cur
    LEFT JOIN [adba].[cu_reference] AS r
        ON r.product_major = @product_major;
GO
