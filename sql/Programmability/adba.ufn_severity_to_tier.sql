-- =============================================================================
-- adba.ufn_severity_to_tier — canon §3 escalation-tier mapping (single source).
-- =============================================================================
-- The v1 canon §3 escalation matrix maps a check's severity 1:1 onto an escalation
-- tier (Info->Info digest, Warning->chat+email, Critical->page on-call, Emergency->
-- all channels + dual page). aDBA stores the tier explicitly on adba.check_meta so an
-- operator can re-tier without code, but the SHIPPED default tier must equal the
-- severity's canonical tier. This inline TVF is that one canonical mapping, consumed by
-- the catalog seed (to set the default escalation_tier) and by the tSQLt contract test
-- (to assert every shipped row's tier matches its severity) so the two can never drift.
--
-- Inline TVF (no scalar-UDF penalty, composes into the seed VALUES/JOINs).
-- =============================================================================
CREATE FUNCTION [adba].[ufn_severity_to_tier] (@severity NVARCHAR (12))
RETURNS TABLE
AS
RETURN
(
    SELECT escalation_tier =
        CASE @severity
            WHEN N'Info'      THEN N'Info'
            WHEN N'Warning'   THEN N'Warning'
            WHEN N'Critical'  THEN N'Critical'
            WHEN N'Emergency' THEN N'Emergency'
            ELSE NULL   -- unknown severity -> NULL so a bad seed row is caught, not silently mis-tiered.
        END
);
GO
