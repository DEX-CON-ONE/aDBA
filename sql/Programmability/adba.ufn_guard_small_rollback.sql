-- =============================================================================
-- adba.ufn_guard_small_rollback — worked kill-blocker guard (ADR-005 "Guards").
-- =============================================================================
-- Returns 1 (PASS) when the candidate blocker session's open-transaction log
-- footprint is SMALL ENOUGH that killing it would NOT trigger an expensive
-- rollback; returns 0 (FAIL) otherwise. A FAIL downgrades the auto-kill action
-- to APPROVAL (the dispatcher never proceeds unattended on a fail).
--
-- This is the deterministic, unit-testable core of the small-rollback guard.
-- The caller (adba.usp_guard_evaluate) supplies:
--   @log_bytes      : the session's open-transaction log bytes used (caller reads
--                     this live from sys.dm_tran_database_transactions /
--                     dm_exec_sessions for the lead blocker; passing it in keeps
--                     this function pure + testable, no DMV dependency).
--   @max_log_bytes  : the threshold from the guard's config_json
--                     (guard_definition.config_json -> max_rollback_log_bytes).
--
-- Semantics:
--   * @log_bytes <= @max_log_bytes  -> PASS (1)   small / cheap to kill
--   * @log_bytes  > @max_log_bytes  -> FAIL (0)   large open tran, expensive rollback
--   * NULL @log_bytes               -> FAIL (0)   unknown footprint = fail safe
--   * NULL @max_log_bytes           -> FAIL (0)   unconfigured threshold = fail safe
--
-- FAIL-SAFE BY DESIGN: any uncertainty resolves to 0 so the action is gated, never
-- auto-run. Deterministic (schemabinding) so it is safe in checks and easy to test.
-- =============================================================================
CREATE FUNCTION [adba].[ufn_guard_small_rollback]
(
    @log_bytes     BIGINT,
    @max_log_bytes BIGINT
)
RETURNS BIT
WITH SCHEMABINDING
AS
BEGIN
    -- Fail safe on any missing input.
    IF @log_bytes IS NULL OR @max_log_bytes IS NULL
        RETURN 0;

    -- Negative / nonsensical threshold = fail safe.
    IF @max_log_bytes < 0
        RETURN 0;

    RETURN CASE WHEN @log_bytes <= @max_log_bytes THEN 1 ELSE 0 END;
END;
GO
