-- =============================================================================
-- adba.usp_remediation_worker — the queue consumer (ADR-005 "remediation worker").
-- =============================================================================
-- The async executor. Dequeues ADBA_REMEDIATE items from the vendored
-- dbo.sqlwatch_meta_action_queue (the dispatch seam, ARCHITECTURE §2), resolves the
-- parameterised script_template from adba.action_catalog, executes it UNDER a try/catch
-- with before/after capture, and records the terminal outcome in adba.remediation_audit.
--
-- RUNNABLE two ways (ADR-005): async via the vendored Service Broker service
-- (dbo.sqlwatch_exec) activating this proc, OR a poll fallback (a SQL Agent job calls
-- it on a cadence). Both call the SAME body; this proc is the poll fallback and the
-- Broker activation target.
--
-- INPUT:
--   @max_items  cap on items processed per invocation (poll batch size). Default 10.
--   @debug      print the resolved script + queue item instead of executing (dry-run aid).
--   @at_local   evaluation instant for the window gate (server-local); defaults to SYSDATETIME().
--
-- WINDOW GATE: an action that needs a maintenance window stays on the queue until
-- one opens (adba.ufn_approved_action_wait). If none opens within
-- adba.config 'approved_action_max_wait_days' (default 8) it is closed as failed and audited,
-- so an old request cannot run long after the reason for it has passed.
--
-- SAFETY / STRUCTURE:
--   * Idempotent + re-entrant: claims each item by flipping exec_status NULL->'PROCESSING'
--     in a single atomic UPDATE (so two workers never grab the same row).
--   * Each item runs in its OWN try/catch; one failure never aborts the batch.
--   * The dispatcher already wrote a 'success' (dispatched) audit row; the worker writes
--     a SECOND audit row for the EXECUTION result (success|failed) with before/after.
--   * script_template is executed via sp_executesql with a FIXED, TYPED parameter
--     contract — the template is committed, code-reviewed catalog content, never free
--     text from a check. The worker NEVER string-concatenates any value into the template;
--     every per-action target (database, object, plan handle, blocker spid, file, size,
--     job) is bound as a strongly-typed sp_executesql parameter, sourced from the small
--     JSON descriptor the dispatcher enqueued ($.params). Identifiers inside a template
--     are QUOTENAME()'d before use, so even a bound identifier cannot break out (ADR-010).
--   * Honours catalog.enabled and platform availability defensively.
--
-- NB: the actual SAFE-AUTO action bodies (UPDATE STATISTICS etc.) are template content,
-- seeded by Seed.RemediationEngine.sql.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_remediation_worker]
    @max_items INT = 10,
    @debug     BIT = 0,
    @at_local  DATETIME2 (0) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @this_instance VARCHAR (32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @processed INT = 0, @start_trancount INT = @@TRANCOUNT;
    DECLARE @now_local DATETIME2 (0);

    -- Fixes that have waited too long are closed, not run.
    DECLARE @max_wait_days INT =
        TRY_CONVERT(INT, (SELECT config_value FROM adba.config WHERE config_key = N'approved_action_max_wait_days'));
    SET @max_wait_days = CASE WHEN @max_wait_days > 0 THEN @max_wait_days ELSE 8 END;

    DECLARE @lapsed TABLE (sql_instance VARCHAR (32), action_exec NVARCHAR (MAX));
    UPDATE q
        SET exec_status = 'FAILED', exec_time_end = SYSDATETIME()
    OUTPUT inserted.sql_instance, CONVERT(NVARCHAR(MAX), inserted.action_exec) INTO @lapsed (sql_instance, action_exec)
    FROM dbo.sqlwatch_meta_action_queue q
    WHERE q.action_exec_type = 'ADBA_REMEDIATE'
      AND q.exec_status IS NULL
      AND q.time_queued < DATEADD(DAY, -@max_wait_days, SYSDATETIME())
      AND ISJSON(q.action_exec) = 1;

    INSERT INTO adba.remediation_audit
        (sql_instance, action_code, tier, trigger_ref, approval_id, outcome, error_text, actor, completed_utc, change_id)
    SELECT l.sql_instance, JSON_VALUE(l.action_exec, N'$.action_code'),
           CASE WHEN JSON_VALUE(l.action_exec, N'$.approval_id') IS NULL THEN N'SAFE_AUTO' ELSE N'APPROVAL' END,
           JSON_VALUE(l.action_exec, N'$.trigger_ref'), TRY_CONVERT(BIGINT, JSON_VALUE(l.action_exec, N'$.approval_id')),
           N'failed', CONCAT(N'queued, but not run within ', @max_wait_days, N' days; if it is still needed it will be raised again'),
           N'system', SYSUTCDATETIME(), TRY_CONVERT(BIGINT, JSON_VALUE(l.action_exec, N'$.change_id'))
    FROM @lapsed l;

    UPDATE cr
    SET state = N'cancelled', closed_outcome = N'cancelled', closed_by = N'system', closed_utc = SYSUTCDATETIME(),
        closed_note = CONCAT(N'Not run within ', @max_wait_days, N' days, so it was dropped.'), modified_utc = SYSUTCDATETIME()
    FROM adba.change_request cr
    JOIN @lapsed l ON TRY_CONVERT(BIGINT, JSON_VALUE(l.action_exec, N'$.change_id')) = cr.change_id
    WHERE cr.state = N'scheduled';

    -- A run that was cut short (SQL Server restarted, the job was stopped) leaves its item marked
    -- PROCESSING. Every worker holds this lock shared while it runs, so whoever gets it exclusively
    -- knows that no other worker is running and that such an item is dead.
    DECLARE @lock INT;
    DECLARE @dead TABLE (sql_instance VARCHAR (32), action_exec NVARCHAR (MAX));
    EXEC @lock = sys.sp_getapplock @Resource = N'adba.usp_remediation_worker', @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 0;
    IF @lock >= 0
    BEGIN
        UPDATE q
        SET exec_status = 'FAILED', exec_time_end = SYSDATETIME()
        OUTPUT inserted.sql_instance, CONVERT(NVARCHAR(MAX), inserted.action_exec) INTO @dead (sql_instance, action_exec)
        FROM dbo.sqlwatch_meta_action_queue q
        WHERE q.action_exec_type = 'ADBA_REMEDIATE' AND q.exec_status = 'PROCESSING' AND ISJSON(q.action_exec) = 1;

        INSERT INTO adba.remediation_audit
            (sql_instance, action_code, tier, trigger_ref, approval_id, outcome, error_text, actor, completed_utc, change_id)
        SELECT d.sql_instance, JSON_VALUE(d.action_exec, N'$.action_code'),
               CASE WHEN JSON_VALUE(d.action_exec, N'$.approval_id') IS NULL THEN N'SAFE_AUTO' ELSE N'APPROVAL' END,
               JSON_VALUE(d.action_exec, N'$.trigger_ref'), TRY_CONVERT(BIGINT, JSON_VALUE(d.action_exec, N'$.approval_id')),
               N'failed', N'cut short: SQL Server or the worker job stopped while it ran', N'system', SYSUTCDATETIME(),
               TRY_CONVERT(BIGINT, JSON_VALUE(d.action_exec, N'$.change_id'))
        FROM @dead d WHERE JSON_VALUE(d.action_exec, N'$.action_code') IS NOT NULL;

        -- The same for a change whose queue item is gone. New ones are left alone for a few minutes.
        UPDATE cr
        SET state = N'failed', closed_outcome = N'failed', closed_by = N'system', closed_utc = SYSUTCDATETIME(),
            closed_note = CASE cr.state WHEN N'implementing' THEN N'Cut short: SQL Server or the worker job stopped while it ran. Check the target before you ask for it again.'
                                        ELSE N'Its place in the queue was lost, so it did not run.' END,
            modified_utc = SYSUTCDATETIME()
        FROM adba.change_request cr
        WHERE cr.state IN (N'scheduled', N'implementing')
          AND (EXISTS (SELECT 1 FROM @dead d WHERE TRY_CONVERT(BIGINT, JSON_VALUE(d.action_exec, N'$.change_id')) = cr.change_id)
               OR (cr.modified_utc < DATEADD(MINUTE, -10, SYSUTCDATETIME())
                   AND NOT EXISTS (SELECT 1 FROM dbo.sqlwatch_meta_action_queue q
                                   WHERE q.action_exec_type = 'ADBA_REMEDIATE' AND (q.exec_status IS NULL OR q.exec_status IN ('PROCESSING', 'RETRYING'))
                                     AND TRY_CONVERT(BIGINT, CASE WHEN ISJSON(q.action_exec) = 1 THEN JSON_VALUE(q.action_exec, N'$.change_id') END) = cr.change_id)));
        EXEC sys.sp_releaseapplock @Resource = N'adba.usp_remediation_worker', @LockOwner = N'Session';
    END;
    EXEC @lock = sys.sp_getapplock @Resource = N'adba.usp_remediation_worker', @LockMode = N'Shared', @LockOwner = N'Session', @LockTimeout = 60000;

    -- Whatever expired the approval, its change ends here.
    UPDATE cr
    SET state = N'cancelled', closed_outcome = N'cancelled', closed_by = N'system', closed_utc = SYSUTCDATETIME(),
        closed_note = N'The request expired before anyone decided.', modified_utc = SYSUTCDATETIME()
    FROM adba.change_request cr
    JOIN adba.approval ap ON ap.approval_id = cr.approval_id AND ap.status = N'expired'
    WHERE cr.state = N'awaiting_approval';

    WHILE @processed < @max_items
    BEGIN
        ---------------------------------------------------------------------
        -- Atomically claim the next queued ADBA_REMEDIATE item for this instance.
        -- The UPDATE..OUTPUT with the NULL exec_status predicate is the claim: only
        -- one worker can transition a given row NULL -> 'PROCESSING'.
        ---------------------------------------------------------------------
        DECLARE @claimed TABLE
        (
            queue_item_id BIGINT,
            sql_instance  VARCHAR (32),
            action_exec   NVARCHAR (MAX)
        );
        DELETE FROM @claimed;

        -- Re-read the clock for every item: a long fix can outlast the window it started in.
        SET @now_local = ISNULL(@at_local, CONVERT(DATETIME2(0), SYSDATETIME()));

        ;WITH nxt AS
        (
            SELECT TOP (1) q.*
            FROM dbo.sqlwatch_meta_action_queue q WITH (READPAST, UPDLOCK, ROWLOCK)
            WHERE q.action_exec_type = N'ADBA_REMEDIATE'
              AND q.exec_status IS NULL
              AND NOT EXISTS
              (
                  SELECT 1
                  FROM adba.ufn_approved_action_wait(CONVERT(NVARCHAR(MAX), q.action_exec), q.sql_instance, @now_local) w
                  WHERE w.must_wait = 1
              )
            ORDER BY q.queue_item_id ASC
        )
        UPDATE nxt
            SET exec_status = N'PROCESSING',
                exec_time_start = SYSDATETIME()
        OUTPUT inserted.queue_item_id, inserted.sql_instance,
               CONVERT(NVARCHAR(MAX), inserted.action_exec)
          INTO @claimed (queue_item_id, sql_instance, action_exec);

        IF NOT EXISTS (SELECT 1 FROM @claimed) BREAK;   -- queue drained

        DECLARE @queue_item_id BIGINT, @q_instance VARCHAR (32), @exec NVARCHAR (MAX);
        SELECT @queue_item_id = queue_item_id, @q_instance = sql_instance, @exec = action_exec
        FROM @claimed;

        -- Parse the descriptor the dispatcher enqueued (action_code + audit/trigger ids).
        DECLARE @action_code NVARCHAR (64) = JSON_VALUE(@exec, N'$.action_code');
        DECLARE @dispatch_audit_id BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@exec, N'$.audit_id'));
        DECLARE @trigger_ref NVARCHAR (256) = JSON_VALUE(@exec, N'$.trigger_ref');
        DECLARE @window_id INT = TRY_CONVERT(INT, JSON_VALUE(@exec, N'$.window_id'));
        DECLARE @approval_id BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@exec, N'$.approval_id'));
        DECLARE @change_id BIGINT = TRY_CONVERT(BIGINT, JSON_VALUE(@exec, N'$.change_id'));
        DECLARE @started_utc DATETIME2 (3) = SYSUTCDATETIME();
        UPDATE adba.change_request SET state = N'implementing', modified_utc = @started_utc
        WHERE change_id = @change_id AND state = N'scheduled';

        -- Per-action targets. The dispatcher places these in the descriptor's $.params
        -- object (sourced from the trigger context). They are read here as TYPED values and
        -- bound to the template via sp_executesql — NEVER concatenated. A template that does
        -- not use a given parameter simply ignores it; the binding contract is fixed so the
        -- catalog content can rely on it. All identifier-shaped params (@database_name,
        -- @object_name, @schema_name, @file_name, @job_name) are QUOTENAME()'d INSIDE the
        -- template before use.
        DECLARE @database_name SYSNAME       = JSON_VALUE(@exec, N'$.params.database_name');
        DECLARE @schema_name   SYSNAME       = JSON_VALUE(@exec, N'$.params.schema_name');
        DECLARE @object_name   SYSNAME       = JSON_VALUE(@exec, N'$.params.object_name');
        DECLARE @index_name    SYSNAME       = JSON_VALUE(@exec, N'$.params.index_name');
        DECLARE @file_name     SYSNAME       = JSON_VALUE(@exec, N'$.params.file_name');
        DECLARE @job_name      SYSNAME       = JSON_VALUE(@exec, N'$.params.job_name');
        DECLARE @backup_type   NVARCHAR(4)   = JSON_VALUE(@exec, N'$.params.backup_type');
        DECLARE @new_size_mb   INT           = TRY_CONVERT(INT, JSON_VALUE(@exec, N'$.params.new_size_mb'));
        DECLARE @blocker_spid  INT           = TRY_CONVERT(INT, JSON_VALUE(@exec, N'$.params.blocker_spid'));
        DECLARE @blocker_login_time DATETIME = TRY_CONVERT(DATETIME, JSON_VALUE(@exec, N'$.params.blocker_login_time'), 126);
        -- plan_handle arrives as a hex string ('0x06000...'); CONVERT(VARBINARY, .., 1)
        -- parses the hex literal safely (no concatenation into SQL).
        DECLARE @plan_handle   VARBINARY(64) =
            TRY_CONVERT(VARBINARY(64), JSON_VALUE(@exec, N'$.params.plan_handle'), 1);

        DECLARE @template NVARCHAR (MAX), @tier NVARCHAR (16), @enabled BIT, @is_reversible BIT, @skipped NVARCHAR (1000);
        SELECT @template = NULL, @tier = NULL, @enabled = NULL, @is_reversible = NULL, @skipped = NULL;
        SELECT @template = script_template, @tier = tier, @enabled = enabled, @is_reversible = is_reversible
        FROM adba.action_catalog
        WHERE action_code = @action_code;
        -- "Only watch" switches off what aDBA does by itself. What a person asked for, and a person
        -- approved, still runs. adba.usp_change_raise applies the same rule.
        IF @enabled = 0
           AND EXISTS (SELECT 1 FROM adba.config WHERE config_key = N'remediation_mode' AND config_value = N'detect_only')
           AND EXISTS (SELECT 1 FROM adba.change_request cr JOIN adba.action_catalog a ON a.action_code = cr.action_code AND a.auto_allowed = 1
                       WHERE cr.change_id = @change_id AND cr.action_code = @action_code AND cr.requested_by <> N'system')
            SET @enabled = 1;

        DECLARE @before NVARCHAR (MAX) = NULL, @after NVARCHAR (MAX) = NULL;
        DECLARE @exec_outcome NVARCHAR (16), @err NVARCHAR (MAX) = NULL, @final_status VARCHAR (50);

        BEGIN TRY
            IF @template IS NULL OR @enabled = 0
            BEGIN
                SET XACT_ABORT OFF;   -- so that a caller's transaction survives the refusal; the CATCH restores it
                THROW 50000, 'action_code missing/disabled in catalog at execution time', 1;
            END;

            -- Before snapshot hook. Seed a baseline linkage record; a REVERSIBLE action's
            -- template OVERWRITES @before_snapshot (OUTPUT) with the captured undo (e.g. the
            -- prior index definition, the prior file size, the prior sp_configure value) so the
            -- audit row carries the rollback payload. The seed is the fallback for non-reversible
            -- actions / templates that capture nothing.
            SET @before = CONCAT(N'{"dispatch_audit_id":', ISNULL(CONVERT(NVARCHAR(20), @dispatch_audit_id), N'null'),
                                 N',"is_reversible":', CASE WHEN @is_reversible = 1 THEN N'true' ELSE N'false' END,
                                 N',"captured_utc":"', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 127), N'"}');

            IF @debug = 1
            BEGIN
                PRINT CONCAT(N'[worker] would run action_code=', @action_code,
                             N' on ', @q_instance, N' template:');
                PRINT @template;
            END
            ELSE
            BEGIN
                -- Execute the committed, parameterised template against the FIXED typed
                -- parameter contract. Every per-action target is a bound sp_executesql
                -- parameter — the worker NEVER concatenates a value into @template. A template
                -- ignores params it does not need; the contract is stable so catalog content
                -- can rely on it.
                --
                -- XACT_ABORT is turned OFF *only* around the template exec so a runtime error
                -- inside the action is CATCHable and does NOT doom the surrounding transaction
                -- (the worker must isolate one item's failure and still write its audit row +
                -- close the queue item). Restored to ON immediately after.
                SET XACT_ABORT OFF;
                EXEC sys.sp_executesql @template,
                    N'@sql_instance varchar(32),
                      @database_name sysname, @schema_name sysname, @object_name sysname,
                      @index_name sysname, @file_name sysname, @job_name sysname,
                      @new_size_mb int, @blocker_spid int, @blocker_login_time datetime, @plan_handle varbinary(64),
                      @backup_type nvarchar(4),
                      @before_snapshot nvarchar(max) OUTPUT, @after_snapshot nvarchar(max) OUTPUT',
                    @sql_instance  = @q_instance,
                    @database_name = @database_name,
                    @schema_name   = @schema_name,
                    @object_name   = @object_name,
                    @index_name    = @index_name,
                    @file_name     = @file_name,
                    @job_name      = @job_name,
                    @new_size_mb   = @new_size_mb,
                    @blocker_spid  = @blocker_spid,
                    @blocker_login_time = @blocker_login_time,
                    @plan_handle   = @plan_handle,
                    @backup_type   = @backup_type,
                    @before_snapshot = @before OUTPUT,
                    @after_snapshot  = @after OUTPUT;
                SET XACT_ABORT ON;
            END;

            -- Default the after-snapshot only if the template captured nothing (templates
            -- that record post-state OUTPUT into @after_snapshot themselves).
            IF @after IS NULL
                SET @after = CONCAT(N'{"completed_utc":"', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 127), N'"}');
            -- An action that finds its work already done says so, and is not reported as done.
            SET @skipped = CASE WHEN ISJSON(@after) = 1 THEN JSON_VALUE(@after, N'$.skipped') END;
            SET @exec_outcome = N'success';
            SET @final_status = 'OK';
        END TRY
        BEGIN CATCH
            SET XACT_ABORT ON;   -- ensure restored even if the error fired mid-template
            SET @err = ERROR_MESSAGE();
            -- A failed DDL trigger in the target database can leave its transaction open, which
            -- would undo the audit row and put this item back on the queue.
            IF @start_trancount = 0 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
            SET @exec_outcome = N'failed';
            SET @final_status = 'FAILED';
        END CATCH;

        -- Write the EXECUTION audit row (second row; dispatcher wrote the dispatch row).
        INSERT INTO adba.remediation_audit
            (sql_instance, action_code, tier, trigger_ref, before_snapshot, after_snapshot,
             window_id, approval_id, outcome, error_text, actor, started_utc, completed_utc, change_id)
        VALUES
            (@q_instance, @action_code, ISNULL(@tier, N'SAFE_AUTO'), @trigger_ref, @before, @after,
             @window_id, @approval_id, @exec_outcome, @err, N'system', @started_utc, SYSUTCDATETIME(), @change_id);

        UPDATE adba.change_request
        SET state = CASE WHEN @skipped IS NOT NULL THEN N'cancelled' WHEN @exec_outcome = N'success' THEN N'implemented' ELSE N'failed' END,
            closed_outcome = CASE WHEN @skipped IS NOT NULL THEN N'cancelled' WHEN @exec_outcome = N'success' THEN N'implemented' ELSE N'failed' END,
            implementation_audit_id = SCOPE_IDENTITY(), closed_by = N'system',
            closed_note = LEFT(COALESCE(@err, N'Not needed: ' + @skipped + N'.'), 1000),
            closed_utc = SYSUTCDATETIME(), modified_utc = SYSUTCDATETIME()
        WHERE change_id = @change_id AND state = N'implementing';

        -- Close out the queue item.
        UPDATE dbo.sqlwatch_meta_action_queue
            SET exec_status = @final_status,
                exec_time_end = SYSDATETIME()
        WHERE sql_instance = @q_instance AND queue_item_id = @queue_item_id;

        SET @processed = @processed + 1;
    END;

    IF @processed > 0 EXEC adba.usp_recheck_fixed;
    IF @lock >= 0 EXEC sys.sp_releaseapplock @Resource = N'adba.usp_remediation_worker', @LockOwner = N'Session';
    RETURN @processed;
END;
GO
