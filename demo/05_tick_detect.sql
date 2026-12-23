-- demo/05_tick_detect.sql
-- =============================================================================
-- aDBA demo step 05 - one manual cadence tick with maintenance windows CLOSED.
--
-- Proves WINDOW DISCIPLINE: with every window disabled (08_window_close run first),
--   * J1 update_statistics (SAFE_AUTO, requires_window=1) -> audited 'deferred'
--     (it does NOT auto-run while windows are closed);
--   * J2 index_rebuild (APPROVAL) -> opens adba.incident + adba.approval(pending) and
--     enqueues an ADBA_NOTIFY 'approval_request' (gated by HUMAN approval, not a window).
--   * process_alerts then emits the Warning EMAIL+DISCORD rows.
--
-- Order MATTERS (mirrors the 'aDBA - ProcessChecks' job): checks -> remediations ->
-- alerts, so alerts read THIS cycle's remediation_audit.
--
-- Run INSIDE aDBA_demo:
--   sqlcmd -S <inst> -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo\05_tick_detect.sql
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

:setvar TargetDb "aDBA_demo"
DECLARE @TargetDb sysname = N'$(TargetDb)';
:r demo\_guard.sql

PRINT '';
PRINT '== 05_tick_detect: one detect+remediate+alert tick (windows CLOSED) ==';
GO

-- SAFETY LAYER 1 (re-assert): hard-scope the engine to aDBA_demo before this detect
-- tick so no production DB can be detected/dispatched. Cheap + idempotent; runs in its
-- own batch (re-declares @TargetDb / re-includes the guard).
:r demo\_scope_engine.sql
GO

EXEC dbo.usp_sqlwatch_internal_process_checks;
PRINT '[05] process_checks done (J1/J2 per-DB checks evaluated for aDBA_demo).';

EXEC adba.usp_process_remediations;
PRINT '[05] process_remediations done (J1 -> DEFERS no window; J2 -> APPROVAL incident).';

EXEC adba.usp_process_alerts;
PRINT '[05] process_alerts done (J1 deferred -> Warning EMAIL+DISCORD; J2 -> approval NOTIFY).';

-- Walkthrough snapshot of what this tick produced.
PRINT '--- remediation_audit (most recent, aDBA_demo) ---';
SELECT TOP (20) audit_id, action_code, trigger_ref, outcome, approval_id, started_utc
FROM   adba.remediation_audit
ORDER BY audit_id DESC;

PRINT '--- open incidents ---';
SELECT TOP (20) incident_id, severity, summary, status, opened_utc
FROM   adba.incident
WHERE  status = N'open'
ORDER BY incident_id DESC;

PRINT '== 05_tick_detect: done. J1 deferred, J2 awaiting approval. ==';
GO
