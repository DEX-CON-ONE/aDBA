-- demo/_worker_guard.sql
-- =============================================================================
-- aDBA demo SAFETY LAYER 2 - WORKER FAILSAFE (final guarantee, every worker run).
-- =============================================================================
-- Runs IMMEDIATELY BEFORE every EXEC adba.usp_remediation_worker (06 + 09). Even if
-- Layer 1 (demo/_scope_engine.sql) somehow let a non-demo remediation enqueue, this
-- step PARKS every claimable ADBA_REMEDIATE item that is NOT the exact intended
-- @TargetDb action, so the worker can only ever execute the demo action.
--
-- HOW THE WORKER CLAIMS (confirmed from adba.usp_remediation_worker):
--   It claims the next item WITH (READPAST, UPDLOCK, ROWLOCK)
--     WHERE action_exec_type = N'ADBA_REMEDIATE' AND exec_status IS NULL
--   and atomically flips exec_status NULL -> 'PROCESSING'. So ANY non-NULL exec_status
--   on a row EXCLUDES it from being claimed. (adba.usp_process_remediations' idempotency
--   gate likewise treats only NULL/PROCESSING/RETRYING as "still open".)
--
-- HOW THE DISPATCHER WRITES THE QUEUE (confirmed from adba.usp_remediation_dispatch):
--   action_exec is a small JSON descriptor, NOT free SQL:
--     { "action_code":..., "audit_id":..., "trigger_ref":..., "window_id":...,
--       "params": { "database_name":..., "schema_name":..., "object_name":...,
--                   "index_name":..., "file_name":..., "job_name":...,
--                   "new_size_mb":..., "blocker_spid":..., "plan_handle":... } }
--   An instance-scoped action (e.g. G1 retry_job) has params.database_name = null.
--   The worker reads $.params.database_name and binds it; so parking every row whose
--   $.params.database_name <> @TargetDb (NULL included) leaves the worker only the
--   exact aDBA_demo action.
--
-- PARK MECHANISM (constraint-aware): dbo.sqlwatch_meta_action_queue has
--   chk_sqlwatch_meta_action_queue_status allowing only
--   {NULL, FAILED, ERROR, PROCESSING, OK, RETRYING}. We CANNOT introduce a custom
--   'DEMO_SKIPPED' status without violating it, so we park to 'FAILED' (a terminal,
--   never-reclaimed status that the worker's NULL-only claim excludes) and record the
--   real reason loudly: a PRINT here + an append-only adba.remediation_audit row
--   (outcome 'failed', a clear DEMO_PARKED note) so the ledger shows exactly what was
--   prevented and why.
--
-- ASSERT: after parking, the ONLY remaining claimable ADBA_REMEDIATE item(s) must
--   carry the EXPECTED trigger_ref (@ExpectedTriggerRef) for @TargetDb. If a claimable
--   item with any other trigger_ref survives, THROW the demo guard.
--
-- PARAMS (scripting variables): TargetDb (default aDBA_demo), ExpectedTriggerRef
--   (the only trigger_ref the worker is allowed to run this call):
--     06 (J1 stale stats)  -> chk:J1:aDBA_demo
--     09 (J2 index_rebuild) -> chk:J2:aDBA_demo
--   ExpectedTriggerRef may be left blank to PARK-everything-non-target without the
--   single-item assertion (still safe: nothing non-target can run).
--
--   sqlcmd -S <inst> -d aDBA_demo -E -b -v TargetDb=aDBA_demo \
--          -v ExpectedTriggerRef=chk:J1:aDBA_demo -i demo\_worker_guard.sql
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

:setvar TargetDb "aDBA_demo"
:setvar ExpectedTriggerRef ""
DECLARE @TargetDb sysname = N'$(TargetDb)';
DECLARE @ExpectedTriggerRef NVARCHAR (256) = NULLIF(N'$(ExpectedTriggerRef)', N'');
:r demo\_guard.sql

DECLARE @this_instance VARCHAR (32) = dbo.ufn_sqlwatch_get_servername();

PRINT '';
PRINT CONCAT(N'== _worker_guard: parking non-', @TargetDb,
             N' remediations before the worker (Layer 2). Expected ref=',
             ISNULL(@ExpectedTriggerRef, N'(any target item)'), N' ==');

-- ---------------------------------------------------------------------------
-- 1) Audit each row we are about to park (append-only ledger), BEFORE we change it,
--    so the evidence shows precisely which production-ish item was prevented.
-- ---------------------------------------------------------------------------
INSERT INTO adba.remediation_audit
    (sql_instance, action_code, tier, trigger_ref, outcome, error_text, actor, completed_utc)
SELECT q.sql_instance,
       ISNULL(JSON_VALUE(q.action_exec, N'$.action_code'), N'(unknown)'),
       N'SAFE_AUTO',
       JSON_VALUE(q.action_exec, N'$.trigger_ref'),
       N'failed',
       CONCAT(N'DEMO_PARKED (Layer 2): non-', @TargetDb,
              N' remediation parked before worker. database_name=',
              ISNULL(JSON_VALUE(q.action_exec, N'$.params.database_name'), N'<null>'),
              N', trigger_ref=', ISNULL(JSON_VALUE(q.action_exec, N'$.trigger_ref'), N'<null>')),
       N'demo-guard',
       SYSUTCDATETIME()
  FROM dbo.sqlwatch_meta_action_queue q
 WHERE q.action_exec_type = N'ADBA_REMEDIATE'
   AND q.exec_status IS NULL
   AND ISNULL(JSON_VALUE(q.action_exec, N'$.params.database_name'), N'') <> @TargetDb;

-- ---------------------------------------------------------------------------
-- 2) PARK them: flip exec_status NULL -> 'FAILED' so the worker's NULL-only claim
--    can never pick them up. Only claimable (exec_status IS NULL) rows are touched.
-- ---------------------------------------------------------------------------
DECLARE @parked INT;
UPDATE dbo.sqlwatch_meta_action_queue
   SET exec_status   = N'FAILED',
       exec_time_end = SYSDATETIME()
 WHERE action_exec_type = N'ADBA_REMEDIATE'
   AND exec_status IS NULL
   AND ISNULL(JSON_VALUE(action_exec, N'$.params.database_name'), N'') <> @TargetDb;
SET @parked = @@ROWCOUNT;
PRINT CONCAT(N'[worker-guard] 1/2 parked ', @parked,
             N' non-', @TargetDb, N' remediation(s) (exec_status -> FAILED, worker cannot claim).');

-- ---------------------------------------------------------------------------
-- 3) ASSERT: the ONLY remaining claimable ADBA_REMEDIATE item(s) must be for the
--    target. If an ExpectedTriggerRef was supplied, every remaining claimable item
--    must match it exactly; otherwise every remaining claimable item must at least
--    target @TargetDb (params.database_name = @TargetDb). THROW on any leak.
-- ---------------------------------------------------------------------------
DECLARE @bad_remaining INT;
SELECT @bad_remaining = COUNT(*)
  FROM dbo.sqlwatch_meta_action_queue q
 WHERE q.action_exec_type = N'ADBA_REMEDIATE'
   AND q.exec_status IS NULL
   AND (
         -- never the wrong DB (defence in depth; step 2 already parked these)
         ISNULL(JSON_VALUE(q.action_exec, N'$.params.database_name'), N'') <> @TargetDb
         -- and, when an expected ref is given, never a different ref
         OR (@ExpectedTriggerRef IS NOT NULL
             AND ISNULL(JSON_VALUE(q.action_exec, N'$.trigger_ref'), N'') <> @ExpectedTriggerRef)
       );

IF @bad_remaining > 0
BEGIN
    RAISERROR(
        N'aDBA DEMO SAFETY GUARD (Layer 2): %d claimable remediation(s) remain that are not the expected %s action for %s. Refusing to run the worker.',
        16, 1, @bad_remaining, @ExpectedTriggerRef, @TargetDb) WITH NOWAIT;
    ;THROW 51003, N'aDBA demo worker guard tripped: a non-target remediation would be claimable by the worker.', 1;
END;

DECLARE @ok_remaining INT;
SELECT @ok_remaining = COUNT(*)
  FROM dbo.sqlwatch_meta_action_queue q
 WHERE q.action_exec_type = N'ADBA_REMEDIATE'
   AND q.exec_status IS NULL;

PRINT CONCAT(N'[worker-guard] 2/2 ASSERT OK - ', @ok_remaining,
             N' claimable item(s) remain, all targeting ', @TargetDb,
             ISNULL(CONCAT(N' / ref ', @ExpectedTriggerRef), N''), N'.');
PRINT N'== _worker_guard: done. The worker can only execute the aDBA_demo action. ==';
GO
