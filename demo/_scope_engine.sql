-- demo/_scope_engine.sql
-- =============================================================================
-- aDBA demo SAFETY LAYER 1 - HARD-SCOPE the engine to @TargetDb (aDBA_demo).
-- =============================================================================
-- WHY THIS EXISTS (the gap it closes):
--   The aDBA engine collects INSTANCE-WIDE. The per-DB checks (B1/B2/C1/D1/J1/J2,
--   expand_by='Database') are materialised by dbo.usp_sqlwatch_internal_expand_checks
--   as ONE positive-id dbo.sqlwatch_config_check row PER dbo.sqlwatch_meta_database
--   row WHERE is_current = 1 -- i.e. for EVERY online user DB on the instance, not
--   just aDBA_demo. On a SHARED instance (one that also hosts a
--   live aDBA and other PRODUCTION DBs) that means a breaching PRODUCTION DB (missing
--   backups, overdue CHECKDB, stale stats, fragmentation, near-full files) would be
--   detected and -- with a maintenance window open during the demo -- could be
--   AUTO-REMEDIATED against production. The engine has no per-DB window scope, so an
--   open window is instance-time-wide.
--
-- WHAT THIS STEP GUARANTEES (Layer 1 of two independent layers):
--   After this step runs, the ONLY per-DB checks left enabled are the ones for
--   @TargetDb, and every instance-scoped check that carries a remediation action is
--   disabled. So a production DB cannot even be DETECTED-and-dispatched, let alone
--   remediated. Layer 2 (demo/_worker_guard.sql) is the final failsafe at the worker.
--
-- HOW (run AFTER 02's add_database + expand_checks, BEFORE any detect/remediate tick):
--   1. UPDATE dbo.sqlwatch_meta_database SET is_current = 0 for every DB on this
--      instance EXCEPT @TargetDb. Leaves ONLY aDBA_demo current.
--   2. Re-run dbo.usp_sqlwatch_internal_expand_checks. Its MERGE's
--      "when not matched by source ... then delete" prunes every expanded per-DB
--      check for the now-non-current DBs, leaving per-DB checks ONLY for aDBA_demo.
--   3. DISABLE instance-scoped (non-per-DB) checks that carry an action so they
--      cannot dispatch during the demo (the negative-id checks like G1 retry_job).
--      check_template_id IS NULL = instance-scoped; the per-DB aDBA_demo checks
--      (check_template_id IS NOT NULL) stay enabled.
--   4. ASSERT the scope held: ZERO expanded per-DB checks (check_template_id NOT NULL)
--      whose base_object_name <> @TargetDb. THROW (demo guard) if any remain.
--
-- RE-RUNNABLE: idempotent. NO demo detect step re-populates meta_database / resets
--   is_current -- dbo.usp_sqlwatch_internal_add_database (the only proc that flips
--   is_current back to 1 for online DBs) is called ONLY by 02_engine_baseline.sql and
--   by the SQLWATCH Service Broker activation / Agent jobs, which the demo never
--   enables (every proc is called explicitly). So one scope after 02 persists; we
--   nevertheless re-assert it cheaply before each detect tick (05, 06) for defence in
--   depth and to stay safe if 02 is ever re-run mid-session.
--
--   sqlcmd -S <inst> -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo\_scope_engine.sql
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

:setvar TargetDb "aDBA_demo"
DECLARE @TargetDb sysname = N'$(TargetDb)';
:r demo\_guard.sql

DECLARE @this_instance VARCHAR (32) = dbo.ufn_sqlwatch_get_servername();

PRINT '';
PRINT CONCAT(N'== _scope_engine: HARD-SCOPING the engine to TargetDb=', @TargetDb,
             N' on instance ', @this_instance, N' (Layer 1) ==');

-- ---------------------------------------------------------------------------
-- 1) Leave ONLY @TargetDb current. Every other DB on THIS instance -> is_current=0
--    so the per-DB fan-out re-expansion (step 2) drops their expanded checks.
-- ---------------------------------------------------------------------------
DECLARE @demoted INT;
UPDATE dbo.sqlwatch_meta_database
   SET is_current = 0
 WHERE sql_instance = @this_instance
   AND database_name <> @TargetDb
   AND ISNULL(is_current, 0) = 1;
SET @demoted = @@ROWCOUNT;
PRINT CONCAT(N'[scope] 1/4 demoted is_current=0 for ', @demoted,
             N' non-target DB(s) (only ', @TargetDb, N' stays current).');

-- Belt-and-braces: make sure @TargetDb itself IS current (02 registered it, but a
-- re-run after a manual edit must not leave the target demoted).
UPDATE dbo.sqlwatch_meta_database
   SET is_current = 1
 WHERE sql_instance = @this_instance
   AND database_name = @TargetDb
   AND ISNULL(is_current, 0) = 0;

-- ---------------------------------------------------------------------------
-- 2) Re-expand. The MERGE in dbo.usp_sqlwatch_internal_expand_checks sources the
--    per-DB checks from dbo.sqlwatch_meta_database WHERE is_current = 1, so the
--    now-non-current DBs are "not matched by source" and their expanded checks
--    (matched on check_template_id) are DELETEd. Per-DB checks survive only for
--    @TargetDb.
-- ---------------------------------------------------------------------------
EXEC dbo.usp_sqlwatch_internal_expand_checks;
PRINT N'[scope] 2/4 re-expanded checks.';

-- ---------------------------------------------------------------------------
-- 2b) DIRECTLY disable every per-DB check whose base_object_name <> @TargetDb.
--     IMPORTANT: re-expand alone does NOT reliably prune them. The vendored MERGE in
--     usp_sqlwatch_internal_expand_checks deletes "not matched by source" rows only
--     where target.check_template_id = @check_template_id, and @check_template_id holds
--     just the LAST template id the cursor processed -- so on a multi-Database-template
--     engine (B1/B2/C1/D1/J1/J2) only ONE template's orphaned per-DB checks get deleted;
--     the rest survive. We therefore disable non-target per-DB checks DIRECTLY (this is
--     unconditionally correct: a no-op if re-expand already pruned them). A disabled
--     check is skipped by usp_sqlwatch_internal_process_checks, so it cannot detect or
--     dispatch. Teardown (11) re-expands from a clean state.
-- ---------------------------------------------------------------------------
DECLARE @pruned INT;
UPDATE dbo.sqlwatch_config_check
   SET check_enabled = 0
 WHERE check_template_id IS NOT NULL
   AND base_object_type = 'Database'
   AND ISNULL(base_object_name, N'') <> @TargetDb
   AND check_enabled = 1;
SET @pruned = @@ROWCOUNT;
PRINT CONCAT(N'[scope] 2b/4 disabled ', @pruned,
             N' non-target per-DB check(s) directly (re-expand prunes only the last template).');

-- ---------------------------------------------------------------------------
-- 2c) Re-apply demo cadence AFTER re-expand. The expand MERGE's matched-row UPDATE
--     resets check_frequency_minutes to the TEMPLATE value (60/1440) on every run,
--     silently re-throttling the target checks after their first evaluation - the
--     demo then shows STALE statuses (found live 2026-07-05: J1/J2 stuck WARNING on
--     hours-old evals while raw values were long healthy). Every scope pass restores
--     freq=0 so each demo tick re-evaluates.
-- ---------------------------------------------------------------------------
UPDATE dbo.sqlwatch_config_check
   SET check_frequency_minutes = 0
 WHERE check_template_id IS NOT NULL
   AND base_object_type = 'Database'
   AND base_object_name = @TargetDb
   AND ISNULL(check_frequency_minutes, 1) <> 0;
PRINT CONCAT(N'[scope] 2c/4 re-pinned check_frequency_minutes=0 for ', @@ROWCOUNT,
             N' target per-DB check(s) (re-expand resets them to template values).');

-- ---------------------------------------------------------------------------
-- 3) Disable instance-scoped (non-per-DB) checks that carry a remediation action so
--    they cannot dispatch during the demo. These are the negative-id checks whose
--    sqlwatch_config_check.check_template_id IS NULL and whose adba.check_meta row
--    has a non-NULL action_code (e.g. G1 retry_job, F1 kill_blocker, B1/B2 run_backup,
--    C1 run_checkdb at instance scope). The per-DB @TargetDb checks
--    (check_template_id IS NOT NULL) are NOT touched and stay enabled.
--    Join cc.check_id = m.check_id (the 1:1 negative-id mapping; check_meta.sql).
-- ---------------------------------------------------------------------------
DECLARE @disabled INT;
UPDATE cc
   SET cc.check_enabled = 0
  FROM dbo.sqlwatch_config_check cc
  JOIN adba.check_meta m
    ON m.check_id = cc.check_id
 WHERE cc.check_template_id IS NULL
   AND m.action_code IS NOT NULL
   AND cc.check_enabled = 1;
SET @disabled = @@ROWCOUNT;
PRINT CONCAT(N'[scope] 3/4 disabled ', @disabled,
             N' instance-scoped action-carrying check(s) (e.g. G1 retry_job).');

-- ---------------------------------------------------------------------------
-- 4) ASSERT the scope held. There must be ZERO ENABLED expanded per-DB checks
--    (check_template_id IS NOT NULL) whose base_object_name <> @TargetDb. A disabled
--    leftover row is harmless (process_checks skips it); only an ENABLED non-target
--    per-DB check could detect/dispatch, so that is what we forbid. THROW + STOP if any.
-- ---------------------------------------------------------------------------
DECLARE @leak INT;
SELECT @leak = COUNT(*)
  FROM dbo.sqlwatch_config_check cc
 WHERE cc.check_template_id IS NOT NULL
   AND cc.base_object_type  = 'Database'
   AND cc.check_enabled     = 1
   AND ISNULL(cc.base_object_name, N'') <> @TargetDb;

IF @leak > 0
BEGIN
    DECLARE @leak_list NVARCHAR (MAX) =
        STUFF((SELECT N', ' + ISNULL(cc.base_object_name, N'<null>')
                 FROM dbo.sqlwatch_config_check cc
                WHERE cc.check_template_id IS NOT NULL
                  AND cc.base_object_type  = 'Database'
                  AND cc.check_enabled     = 1
                  AND ISNULL(cc.base_object_name, N'') <> @TargetDb
                FOR XML PATH(''), TYPE).value(N'.', N'nvarchar(max)'), 1, 2, N'');
    RAISERROR(
        N'aDBA DEMO SAFETY GUARD (Layer 1): %d per-DB check(s) still target NON-demo DB(s) after scoping: %s. Refusing to proceed.',
        16, 1, @leak, @leak_list) WITH NOWAIT;
    ;THROW 51002, N'aDBA demo scope guard tripped: per-DB checks leaked to a non-aDBA_demo database.', 1;
END;

-- ---------------------------------------------------------------------------
-- Summary: enabled per-DB checks for the target, and the empty leak count.
-- ---------------------------------------------------------------------------
DECLARE @demo_perdb INT;
SELECT @demo_perdb = COUNT(*)
  FROM dbo.sqlwatch_config_check cc
 WHERE cc.check_template_id IS NOT NULL
   AND cc.base_object_type  = 'Database'
   AND cc.base_object_name  = @TargetDb
   AND cc.check_enabled     = 1;

PRINT CONCAT(N'[scope] 4/4 ASSERT OK - 0 per-DB checks for non-target DBs; ',
             @demo_perdb, N' enabled per-DB check(s) for ', @TargetDb, N'.');
PRINT CONCAT(N'== _scope_engine: done. Engine hard-scoped to ', @TargetDb,
             N' (', @demoted, N' DB(s) demoted, ', @disabled,
             N' instance action-check(s) disabled). ==');
GO
