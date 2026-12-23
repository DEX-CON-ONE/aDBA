-- =============================================================================
-- adba.ufn_window_is_open — is ANY instance-wide maintenance window open?
-- =============================================================================
-- COMPATIBILITY WRAPPER (CM-0, ADR-013 §3.2). The matching rules now live in ONE
-- evaluator — adba.ufn_window_resolve — and this function simply delegates to it at
-- instance scope (@application_id NULL), preserving the original boolean contract for
-- existing callers (demo tooling, tests, operator queries).
--
-- Semantics vs the pre-CM-0 version:
--   * identical for every pre-existing row (application_id NULL, window_type
--     'maintenance', no date bounds — instance-wide defaults by construction);
--   * a matching enabled BLACKOUT window now forces 0 (blackouts did not exist before
--     the ADR-013 schema; honouring them here is the correct behaviour, not a change
--     to any existing install's rows);
--   * app-scoped windows are NEVER visible at this scope.
--
-- The dispatcher itself calls adba.ufn_window_resolve directly (it needs the MATCHED
-- window id — the CM-0 mis-audit fix). Inline TVF, NOT schemabound (tSQLt.FakeTable
-- on adba.maintenance_window must keep working).
-- =============================================================================
CREATE FUNCTION [adba].[ufn_window_is_open]
(
    @at_local DATETIME2 (0)
)
RETURNS TABLE
AS
RETURN
(
    SELECT is_open
    FROM adba.ufn_window_resolve(@at_local, NULL, N'instance')
);
GO
