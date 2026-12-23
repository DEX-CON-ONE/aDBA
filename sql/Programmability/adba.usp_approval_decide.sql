-- =============================================================================
-- adba.usp_approval_decide — validate a magic-link token-hash and flip the decision.
-- =============================================================================
-- The DB side of the magic-link round-trip (ADR-008). The tiny external endpoint
-- (scripts/Start-aDBAApprovalEndpoint.ps1) receives a token, recomputes its HASH with
-- the server-side HMAC key from its LOCAL secret store, and calls THIS proc with the
-- HASH ONLY (never the raw token — ADR-010: the secret never reaches the DB). This proc:
--   * matches the hash to a PENDING, single-use, not-expired adba.approval row,
--   * enforces single-use (a second call with the same hash finds it already consumed),
--   * flips status to approved | rejected and records approver + decided_utc,
--   * on APPROVE, marks any related outbound rows acknowledged and re-enqueues an
--     ADBA_REMEDIATE so the remediation worker executes the now-approved allowlisted action
--     (the dispatcher persisted $.params on the original NOTIFY descriptor for exactly this).
--   * on ACK (decision='ack'), records the ack against the incident's outbound rows + the
--     approval row WITHOUT consuming it (ack != decision) so the SLA timer stops paging.
--
-- It does NOTHING ELSE: no token minting, no posting, no secret handling. The endpoint owns
-- HMAC verify + constant-time compare + single-use rejection BEFORE calling; this proc is
-- the durable, transactional flip and is itself idempotent on re-call (already-decided -> no-op
-- result code).
--
-- INPUTS:
--   @token_hash  VARBINARY(32) — SHA2_256(token || server-salt/HMAC), computed by the endpoint.
--   @decision    'approve' | 'deny' | 'ack'.
--   @approver    the decider identity the endpoint captured (login/email/'anonymous-link').
-- OUTPUTS:
--   @result      'approved' | 'rejected' | 'acknowledged' | 'expired' | 'not_found' | 'already_decided'.
--   @approval_id the matched approval row (NULL when not_found).
--   @waits_for_window  1 when the approved action will wait for a maintenance window
--                (adba.ufn_approved_action_wait; the worker enforces it). 0 = runs next tick.
--   @next_window_utc   when that window opens; NULL when none is scheduled.
--
-- SECURITY: parameterised throughout; @token_hash is a binary lookup key, never logged here
-- and never reversible to the token. No dynamic SQL.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_approval_decide]
    @token_hash  VARBINARY (32),
    @decision    NVARCHAR (16),
    @approver    SYSNAME        = N'magic-link',
    @result      NVARCHAR (24)  OUTPUT,
    @approval_id BIGINT         OUTPUT,
    @waits_for_window BIT       = NULL OUTPUT,
    @next_window_utc DATETIME2 (3) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @approval_id = NULL;
    SET @result = N'not_found';
    SET @waits_for_window = 0;
    SET @next_window_utc = NULL;

    IF @token_hash IS NULL OR @decision NOT IN (N'approve', N'deny', N'ack')
    BEGIN
        SET @result = N'not_found';
        RETURN;
    END;

    BEGIN TRANSACTION;

    -- Match the hash to its approval row under an update lock (single claim).
    DECLARE @aid BIGINT, @status NVARCHAR (16), @expires DATETIME2(3),
            @single_use BIT, @incident_id BIGINT, @action_code NVARCHAR (64);

    SELECT TOP (1)
           @aid = ap.approval_id, @status = ap.status, @expires = ap.expires_utc,
           @single_use = ap.single_use, @incident_id = ap.incident_id, @action_code = ap.action_code
    FROM adba.approval ap WITH (UPDLOCK, ROWLOCK)
    WHERE ap.token_hash = @token_hash;

    IF @aid IS NULL
    BEGIN
        COMMIT TRANSACTION;
        SET @result = N'not_found';
        RETURN;
    END;

    SET @approval_id = @aid;

    -- Expiry check (time-boxed).
    IF @expires <= SYSUTCDATETIME() AND @status = N'pending'
    BEGIN
        UPDATE adba.approval SET status = N'expired', decided_utc = SYSUTCDATETIME()
        WHERE approval_id = @aid;
        COMMIT TRANSACTION;
        SET @result = N'expired';
        RETURN;
    END;

    -- ACK path: record acknowledgement, do NOT consume the approval.
    IF @decision = N'ack'
    BEGIN
        UPDATE adba.outbound_message
            SET acknowledged_utc = SYSUTCDATETIME(), acknowledged_by = @approver
        WHERE incident_id = @incident_id AND acknowledged_utc IS NULL;
        UPDATE adba.approval SET approver = @approver
        WHERE approval_id = @aid AND approver IS NULL;
        COMMIT TRANSACTION;
        SET @result = N'acknowledged';
        RETURN;
    END;

    -- Decision path requires a PENDING row (single-use: already-decided -> no-op).
    IF @status <> N'pending'
    BEGIN
        COMMIT TRANSACTION;
        SET @result = N'already_decided';
        RETURN;
    END;

    IF @decision = N'deny'
    BEGIN
        UPDATE adba.approval
            SET status = N'rejected', approver = @approver, decided_utc = SYSUTCDATETIME()
        WHERE approval_id = @aid;

        UPDATE adba.incident SET status = N'closed', closed_utc = SYSUTCDATETIME()
        WHERE incident_id = @incident_id AND status = N'open';

        COMMIT TRANSACTION;
        SET @result = N'rejected';
        RETURN;
    END;

    -- APPROVE: flip to approved (and to consumed on single-use so the link is one-shot),
    -- ack the outbound rows, and re-enqueue the allowlisted action for the worker.
    UPDATE adba.approval
        SET status = CASE WHEN @single_use = 1 THEN N'consumed' ELSE N'approved' END,
            approver = @approver, decided_utc = SYSUTCDATETIME()
    WHERE approval_id = @aid;

    UPDATE adba.outbound_message
        SET acknowledged_utc = SYSUTCDATETIME(), acknowledged_by = @approver
    WHERE incident_id = @incident_id AND acknowledged_utc IS NULL;

    -- Recover the $.params the dispatcher persisted on the ADBA_NOTIFY descriptor so the
    -- approved execution targets EXACTLY what was detected (no re-derivation/concatenation).
    DECLARE @notify_exec NVARCHAR (MAX) =
    (
        SELECT TOP (1) CONVERT(NVARCHAR(MAX), q.action_exec)
        FROM dbo.sqlwatch_meta_action_queue q
        WHERE q.action_exec_type = N'ADBA_NOTIFY'
          AND JSON_VALUE(q.action_exec, N'$.approval_id') = CONVERT(NVARCHAR(20), @aid)
        ORDER BY q.queue_item_id DESC
    );

    DECLARE @sql_instance VARCHAR (32) =
        (SELECT sql_instance FROM adba.incident WHERE incident_id = @incident_id);
    DECLARE @trigger_ref NVARCHAR (256) = JSON_VALUE(@notify_exec, N'$.trigger_ref');
    DECLARE @params_json NVARCHAR (MAX) = JSON_QUERY(@notify_exec, N'$.params');

    -- Audit the approval (actor = approver) before the worker runs.
    INSERT INTO adba.remediation_audit
        (sql_instance, action_code, tier, trigger_ref, approval_id, outcome, error_text, actor)
    VALUES
        (@sql_instance, @action_code, N'APPROVAL', @trigger_ref, @aid, N'success',
         N'approved; re-enqueued for execution', @approver);

    DECLARE @exec_approved NVARCHAR (MAX) =
    (
        SELECT action_code = @action_code,
               audit_id    = SCOPE_IDENTITY(),
               trigger_ref = @trigger_ref,
               approval_id = @aid,
               params      = JSON_QUERY(ISNULL(@params_json, N'{}'))
        FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
    );

    INSERT INTO dbo.sqlwatch_meta_action_queue
        (sql_instance, action_exec_type, action_exec, exec_status)
    VALUES
        (ISNULL(@sql_instance, @@SERVERNAME), N'ADBA_REMEDIATE', @exec_approved, NULL);

    -- Close the incident now that the action is approved + queued.
    UPDATE adba.incident SET status = N'closed', closed_utc = SYSUTCDATETIME()
    WHERE incident_id = @incident_id AND status = N'open';

    COMMIT TRANSACTION;

    SELECT @waits_for_window = w.must_wait, @next_window_utc = w.next_open_utc
    FROM adba.ufn_approved_action_wait(@exec_approved, ISNULL(@sql_instance, @@SERVERNAME),
                                       CONVERT(DATETIME2(0), SYSDATETIME())) w;
    SET @result = N'approved';
END;
GO
