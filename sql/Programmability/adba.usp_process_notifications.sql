-- =============================================================================
-- adba.usp_process_notifications — the ADBA_NOTIFY consumer (ADR-007 / ADR-008 / canon §3).
-- =============================================================================
-- The enqueue-time brain of the notification fabric. Drains ADBA_NOTIFY items from the
-- vendored dbo.sqlwatch_meta_action_queue (the ingress seam the dispatcher already writes
-- to for approvals/alerts) and, for each, RENDERS one channel-neutral notification and
-- FANS IT OUT to per-channel rows on adba.outbound_message — applying:
--   * canon §3 severity -> channel ROUTING (adba.notification_route),
--   * DEDUP (instance+check+object) + FLAP-protection (suppress repeats inside the tier's
--     throttle window),
--   * Info -> daily DIGEST (no immediate channel rows; rolled up by the digest pass),
--   * the priority HUMAN path for Critical/Emergency (PAGER rows + ack SLA),
--   * Emergency ALWAYS-ALSO-LOCAL and NEVER-throttle-first (ADR-008).
-- The signed PowerShell sender then drains adba.outbound_message and posts. This proc does
-- NOT post anything and holds NO secrets (ADR-010): it only shapes rows + magic-link
-- PLACEHOLDERS; the sender mints the token and substitutes the live URL at send time.
--
-- RUNNABLE: as a SQL Agent job step on a short cadence (alongside ProcessChecks), or via
-- Service Broker activation. Idempotent + re-entrant: claims each ingress item by flipping
-- exec_status NULL->'PROCESSING' atomically (READPAST/UPDLOCK) so two runs never double-fan.
--
-- INPUTS:
--   @max_items  cap on ingress items processed per invocation (poll batch). Default 50.
--   @debug      1 = PRINT the planned fan-out and DO NOT enqueue (dry-run aid for tests/ops).
--
-- DESCRIPTOR contract (what the dispatcher enqueues as action_exec on an ADBA_NOTIFY item):
--   { "kind":"approval_request"|"alert"|"remediation_done",
--     "action_code":..., "incident_id":..., "approval_id":..., "trigger_ref":...,
--     "canon_ref":..., "severity":..., "params":{...} }
-- Older alert items may omit kind/severity; we resolve sensible fallbacks from the incident.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_process_notifications]
    @max_items INT = 50,
    @debug     BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @this_instance VARCHAR (32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));
    DECLARE @processed INT = 0;
    DECLARE @quiet BIT = CASE WHEN EXISTS (SELECT 1 FROM adba.ufn_window_resolve(CONVERT(DATETIME2 (0), SYSDATETIME()), NULL, N'instance')
                                           WHERE quiet_window_id IS NOT NULL) THEN 1 ELSE 0 END;

    -- How approved changes turned out. A fault here must not hold back alerts.
    IF @debug = 0
    BEGIN TRY
        EXEC adba.usp_change_notices;
    END TRY
    BEGIN CATCH
        DECLARE @notice_error NVARCHAR (MAX) = ERROR_MESSAGE();
        IF XACT_STATE() = -1 THROW;
        EXEC dbo.usp_sqlwatch_internal_log @proc_id = @@PROCID, @process_stage = 'ADBA-CHANGE-NOTICES',
             @process_message = @notice_error, @process_message_type = 'ERROR';
    END CATCH;

    WHILE @processed < @max_items
    BEGIN
        ---------------------------------------------------------------------
        -- Atomically claim the next ADBA_NOTIFY ingress item. Only one runner can
        -- transition a row NULL -> 'PROCESSING'.
        ---------------------------------------------------------------------
        DECLARE @claimed TABLE
        (
            queue_item_id BIGINT,
            sql_instance  VARCHAR (32),
            action_exec   NVARCHAR (MAX)
        );
        DELETE FROM @claimed;

        ;WITH nxt AS
        (
            SELECT TOP (1) q.*
            FROM dbo.sqlwatch_meta_action_queue q WITH (READPAST, UPDLOCK, ROWLOCK)
            WHERE q.action_exec_type = N'ADBA_NOTIFY'
              AND q.exec_status IS NULL
              -- An approval request waits for the quiet period to end: it is raised only once,
              -- so dropping it would lose the decision.
              AND (@quiet = 0 OR JSON_VALUE(q.action_exec, N'$.kind') IS NULL
                   OR JSON_VALUE(q.action_exec, N'$.kind') <> N'approval_request'
                   OR JSON_VALUE(q.action_exec, N'$.severity') = N'Emergency')
            ORDER BY q.queue_item_id ASC
        )
        UPDATE nxt
            SET exec_status = N'PROCESSING',
                exec_time_start = SYSDATETIME()
        OUTPUT inserted.queue_item_id, inserted.sql_instance,
               CONVERT(NVARCHAR(MAX), inserted.action_exec)
          INTO @claimed (queue_item_id, sql_instance, action_exec);

        IF NOT EXISTS (SELECT 1 FROM @claimed) BREAK;   -- ingress drained

        DECLARE @queue_item_id BIGINT, @q_instance VARCHAR (32), @exec NVARCHAR (MAX);
        SELECT @queue_item_id = queue_item_id, @q_instance = sql_instance, @exec = action_exec
        FROM @claimed;

        DECLARE @final_status VARCHAR (50) = 'OK';

        BEGIN TRY
            -- Parse the NOTIFY descriptor.
            DECLARE @kind        NVARCHAR (32)  = JSON_VALUE(@exec, N'$.kind');
            DECLARE @action_code NVARCHAR (64)  = JSON_VALUE(@exec, N'$.action_code');
            DECLARE @incident_id BIGINT         = TRY_CONVERT(BIGINT, JSON_VALUE(@exec, N'$.incident_id'));
            DECLARE @approval_id BIGINT         = TRY_CONVERT(BIGINT, JSON_VALUE(@exec, N'$.approval_id'));
            DECLARE @trigger_ref NVARCHAR (256) = JSON_VALUE(@exec, N'$.trigger_ref');
            DECLARE @canon_ref   VARCHAR (8)    = JSON_VALUE(@exec, N'$.canon_ref');
            DECLARE @severity    NVARCHAR (16)  = JSON_VALUE(@exec, N'$.severity');

            SET @kind = ISNULL(@kind, N'alert');

            -- RECOVERY DETECTION (single source of recovery-ness, canon §3).
            -- usp_process_alerts marks a "back to OK" notice with $.severity='Info' AND a
            -- redundant recovery signal $.params.alert_kind='recovery' (it also sets the wire
            -- $.kind to 'alert', so we cannot rely on @kind here). A recovery MUST be a single
            -- Info digest notice and must NEVER fan to Critical/Warning channels. Because the
            -- ONLY tier driver is @severity, a recovery whose $.severity is absent/lost would be
            -- promoted to Warning by the fallback below (and an attached incident could even pull
            -- a Critical severity in via the ISNULL on the incident lookup). Detect recovery up
            -- front and force Info BEFORE both the incident lookup and the Warning fallback.
            DECLARE @alert_kind_hint NVARCHAR (16) =
                COALESCE(JSON_VALUE(@exec, N'$.params.alert_kind'), JSON_VALUE(@exec, N'$.kind'));
            DECLARE @is_recovery BIT =
                CASE WHEN @alert_kind_hint = N'recovery' THEN 1 ELSE 0 END;
            IF @is_recovery = 1
                SET @severity = N'Info';   -- recovery is always a single Info notice.

            -- Resolve severity / summary from the incident when the descriptor omits them.
            -- For a recovery @severity is already pinned to Info, so the ISNULL keeps Info and
            -- never inherits the incident's (possibly Critical) severity.
            DECLARE @summary NVARCHAR (1000) = NULL;
            IF @incident_id IS NOT NULL
            BEGIN
                SELECT @severity = ISNULL(@severity, inc.severity),
                       @summary  = inc.summary
                FROM adba.incident inc
                WHERE inc.incident_id = @incident_id;
            END;
            -- A pure detect->notify alert (adba.usp_process_alerts) carries no incident; it
            -- ships its human-readable line on $.params.summary. Prefer the incident summary,
            -- then the descriptor's params.summary, before the template-token fallbacks.
            SET @summary = ISNULL(@summary, JSON_VALUE(@exec, N'$.params.summary'));
            -- Non-recovery descriptors with no severity default to Warning; a recovery is already
            -- pinned to Info above, so this ISNULL is a no-op for recoveries.
            SET @severity = ISNULL(@severity, N'Warning');

            -- escalation tier = canon §3 mapping for the severity (single source of truth).
            DECLARE @tier NVARCHAR (16) =
                (SELECT escalation_tier FROM adba.ufn_severity_to_tier(@severity));
            SET @tier = ISNULL(@tier, N'Warning');

            -- Dedup / flap key: instance + check + (action target) trigger_ref + tier.
            DECLARE @dedup_key NVARCHAR (256) =
                CONCAT_WS(N'|', @q_instance, ISNULL(@canon_ref, N'-'),
                          ISNULL(@trigger_ref, N'-'), @tier);

            -- --------------------------------------------------------------
            -- Build the channel-NEUTRAL core from the template family for @kind.
            -- Template body is DATA with {{TOKEN}} placeholders; we substitute the
            -- known facts. The magic-link *_URL placeholders are left as-is for the
            -- sender to fill after minting (kept only for actionable approval kinds).
            -- --------------------------------------------------------------
            DECLARE @tpl_kind NVARCHAR (24) =
                CASE @kind WHEN N'approval_request' THEN N'approval'
                           WHEN N'remediation_done' THEN N'remediation'
                           ELSE N'alert' END;

            DECLARE @subject_tpl NVARCHAR (400), @body_tpl NVARCHAR (MAX);
            SELECT TOP (1) @subject_tpl = subject_tpl, @body_tpl = template_body
            FROM adba.notification_template
            WHERE kind = @tpl_kind AND channel IS NULL AND enabled = 1;

            -- Fallbacks so a missing template never drops a notification.
            SET @subject_tpl = ISNULL(@subject_tpl, N'[{{SEVERITY}}] {{INSTANCE}}: {{SUMMARY}}');
            SET @body_tpl    = ISNULL(@body_tpl,    N'{{SUMMARY}}');

            -- Evidence/before-after for a remediation_done from the audit ledger.
            DECLARE @evidence NVARCHAR (MAX) = NULL, @before NVARCHAR (MAX) = NULL, @after NVARCHAR (MAX) = NULL;
            IF @tpl_kind = N'remediation'
            BEGIN
                SELECT TOP (1) @before = ra.before_snapshot, @after = ra.after_snapshot,
                               @evidence = ra.guard_results
                FROM adba.remediation_audit ra
                WHERE ra.sql_instance = @q_instance AND ra.action_code = @action_code
                  AND ra.trigger_ref = @trigger_ref
                ORDER BY ra.audit_id DESC;
            END;

            DECLARE @display NVARCHAR (200) =
                (SELECT title FROM adba.ufn_action_title(@action_code));

            -- Token-substitution (textual replace only — never executed).
            DECLARE @subject NVARCHAR (400) = @subject_tpl;
            DECLARE @body NVARCHAR (MAX) = @body_tpl;

            DECLARE @subs TABLE (tok NVARCHAR(40), val NVARCHAR(MAX));
            -- A table variable DECLAREd inside the WHILE loop is NOT re-initialised per
            -- iteration; its rows persist across passes (same gotcha @claimed avoids at the
            -- top of the loop with its own DELETE). Without this reset, iteration 2+ APPENDS a
            -- second set of token rows and the substitution cursor sees a STALE row per token
            -- first — leaking an earlier item's SUMMARY/CHECK/ACTION onto this one.
            DELETE FROM @subs;
            INSERT INTO @subs (tok, val) VALUES
                (N'{{INSTANCE}}',  (SELECT label FROM adba.ufn_server_label(@q_instance))),
                (N'{{SEVERITY}}',  @severity),
                (N'{{CHECK}}',     ISNULL(@canon_ref, N'')),
                (N'{{ACTION}}',    ISNULL(@display, ISNULL(@action_code, N''))),
                (N'{{TITLE}}',     COALESCE(JSON_VALUE(@exec, N'$.params.title'), @summary, @display, N'aDBA notification')),
                (N'{{TIME}}',      CONVERT(NVARCHAR(16), SYSDATETIME(), 120)),
                (N'{{SUMMARY}}',   ISNULL(@summary, ISNULL(@display, N'aDBA notification'))),
                (N'{{TRIGGER}}',   ISNULL(@trigger_ref, N'')),
                (N'{{WHAT}}',      ISNULL(@display, ISNULL(@action_code, N''))),
                (N'{{WHY}}',       ISNULL(@summary, N'')),
                (N'{{EVIDENCE}}',  ISNULL(@evidence, N'')),
                (N'{{BEFORE}}',    ISNULL(@before, N'')),
                (N'{{AFTER}}',     ISNULL(@after, N'')),
                (N'{{TIME_UTC}}',  CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 127));

            DECLARE @tok NVARCHAR(40), @val NVARCHAR(MAX);
            DECLARE sc CURSOR LOCAL FAST_FORWARD FOR SELECT tok, val FROM @subs;
            OPEN sc; FETCH NEXT FROM sc INTO @tok, @val;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                SET @subject = REPLACE(@subject, @tok, @val);
                SET @body    = REPLACE(@body, @tok, @val);
                FETCH NEXT FROM sc INTO @tok, @val;
            END;
            CLOSE sc; DEALLOCATE sc;

            -- Actionable approval kinds carry magic-link placeholders; everything else nulls
            -- them so no Approve/Deny button is rendered.
            DECLARE @approve_url NVARCHAR (400) = NULL, @deny_url NVARCHAR (400) = NULL, @ack_url NVARCHAR (400) = NULL;
            IF @tpl_kind = N'approval' AND @approval_id IS NOT NULL
            BEGIN
                SET @approve_url = N'{{APPROVE_URL}}';
                SET @deny_url    = N'{{DENY_URL}}';
                SET @ack_url     = N'{{ACK_URL}}';
            END
            ELSE IF @tier IN (N'Critical', N'Emergency') AND @approval_id IS NOT NULL
            BEGIN
                -- An escalated approval: offer an Ack link. The sender signs links per approval, so
                -- without one it cannot fill the placeholder and the message would carry a dead link.
                SET @ack_url = N'{{ACK_URL}}';
            END;

            -- --------------------------------------------------------------
            -- ROUTING + DEDUP + DIGEST. Info -> digest only (no immediate rows).
            -- --------------------------------------------------------------
            IF @tier = N'Info'
            BEGIN
                -- Roll Info into today's digest batch (a single low-priority spool row the
                -- digest pass groups). Deduped by dedup_key so an unchanged Info collapses.
                IF @debug = 1
                    PRINT CONCAT(N'[notify] DIGEST(Info) dedup=', @dedup_key, N' subj=', @subject);
                ELSE IF NOT EXISTS
                (
                    SELECT 1 FROM adba.outbound_message o
                    WHERE o.sql_instance = @q_instance AND o.dedup_key = @dedup_key
                      AND o.digest_batch = CONVERT(DATE, SYSUTCDATETIME())
                      AND o.exec_status IN (N'pending', N'sent')
                )
                BEGIN
                    INSERT INTO adba.outbound_message
                        (sql_instance, channel, severity, escalation_tier, incident_id, approval_id,
                         canon_ref, dedup_key, subject, body_md, rendered_payload, exec_status,
                         digest_batch, created_utc)
                    VALUES
                        (@q_instance, N'EMAIL', @severity, @tier, @incident_id, @approval_id,
                         @canon_ref, @dedup_key, @subject, @body, NULL, N'pending',
                         CONVERT(DATE, SYSUTCDATETIME()), SYSUTCDATETIME());
                END;
            END
            ELSE
            BEGIN
                -- Fan out to every enabled routed channel for this tier.
                DECLARE @route_channel NVARCHAR (16), @route_ack BIT, @route_sla INT,
                        @route_throttle INT, @route_human BIT;

                DECLARE rc CURSOR LOCAL FAST_FORWARD FOR
                    SELECT channel, ack_required, ack_sla_minutes, throttle_minutes, is_human_priority
                    FROM adba.notification_route
                    WHERE escalation_tier = @tier AND enabled = 1
                      -- The central server gets every finding in the summary (adba.usp_rollup_emit).
                      -- A row here would never be sent, and would look like an undelivered alert.
                      AND channel <> N'ROLLUP';
                OPEN rc;
                FETCH NEXT FROM rc INTO @route_channel, @route_ack, @route_sla, @route_throttle, @route_human;

                WHILE @@FETCH_STATUS = 0
                BEGIN
                    DECLARE @suppress BIT = 0;

                    -- DEDUP / FLAP throttle: suppress a repeat with the same dedup_key on the
                    -- same channel inside the throttle window — UNLESS this is a FIRST
                    -- Emergency (never throttle the first page, ADR-008 / canon §3). We treat
                    -- "first Emergency" as: no prior outbound row exists for this dedup_key at
                    -- Emergency tier (so the very first page always goes; re-fires can dedup).
                    IF @route_throttle IS NOT NULL AND @route_throttle > 0
                    BEGIN
                        DECLARE @is_first_emergency BIT =
                            CASE WHEN @tier = N'Emergency'
                                      AND NOT EXISTS (SELECT 1 FROM adba.outbound_message o
                                                      WHERE o.sql_instance = @q_instance
                                                        AND o.dedup_key = @dedup_key
                                                        AND o.escalation_tier = N'Emergency')
                                 THEN 1 ELSE 0 END;

                        IF @is_first_emergency = 0 AND EXISTS
                        (
                            SELECT 1 FROM adba.outbound_message o
                            WHERE o.sql_instance = @q_instance
                              AND o.dedup_key = @dedup_key
                              AND o.channel = @route_channel
                              AND o.exec_status IN (N'pending', N'sending', N'sent')
                              AND o.created_utc > DATEADD(MINUTE, -@route_throttle, SYSUTCDATETIME())
                        )
                            SET @suppress = 1;
                    END;

                    DECLARE @sla_deadline DATETIME2(3) =
                        CASE WHEN @route_sla IS NOT NULL THEN DATEADD(MINUTE, @route_sla, SYSUTCDATETIME()) END;

                    -- Render the per-channel payload from the neutral core.
                    DECLARE @payload NVARCHAR (MAX) =
                        (SELECT rendered_payload FROM adba.ufn_render_channel_payload(
                            @route_channel, @severity, @subject, @body,
                            @approve_url, @deny_url, @ack_url, @dedup_key));

                    IF @suppress = 1
                    BEGIN
                        IF @debug = 1
                            PRINT CONCAT(N'[notify] SUPPRESS ', @route_channel, N' dedup=', @dedup_key, N' (throttle)');
                    END
                    ELSE IF @debug = 1
                    BEGIN
                        PRINT CONCAT(N'[notify] ENQUEUE ', @route_channel, N' tier=', @tier,
                                     N' dedup=', @dedup_key, N' ack=', @route_ack, N' subj=', @subject);
                    END
                    ELSE
                    BEGIN
                        -- created_utc set EXPLICITLY (not via column default): tSQLt.FakeTable
                        -- strips defaults, and the dedup window predicate keys on created_utc —
                        -- a NULL here would silently disable throttling.
                        INSERT INTO adba.outbound_message
                            (sql_instance, channel, severity, escalation_tier, incident_id, approval_id,
                             canon_ref, dedup_key, subject, body_md, rendered_payload, exec_status,
                             ack_required, sla_deadline_utc, created_utc)
                        VALUES
                            (@q_instance, @route_channel, @severity, @tier, @incident_id, @approval_id,
                             @canon_ref, @dedup_key, @subject, @body, @payload, N'pending',
                             @route_ack, @sla_deadline, SYSUTCDATETIME());
                    END;

                    FETCH NEXT FROM rc INTO @route_channel, @route_ack, @route_sla, @route_throttle, @route_human;
                END;
                CLOSE rc; DEALLOCATE rc;
            END;

            SET @final_status = 'OK';
        END TRY
        BEGIN CATCH
            SET @final_status = 'FAILED';
            DECLARE @err NVARCHAR (MAX) = ERROR_MESSAGE();
            BEGIN TRY
                EXEC dbo.usp_sqlwatch_internal_log
                    @proc_id = @@PROCID,
                    @process_stage = 'ADBA-PROCESS-NOTIFICATIONS',
                    @process_message = @err,
                    @process_message_type = 'ERROR';
            END TRY
            BEGIN CATCH
                -- best-effort logging; never abort the drain.
            END CATCH;
        END CATCH;

        -- Close out the ingress item (debug never marks OK so re-runs see the same items).
        IF @debug = 0
            UPDATE dbo.sqlwatch_meta_action_queue
                SET exec_status = @final_status,
                    exec_time_end = SYSDATETIME()
            WHERE sql_instance = @q_instance AND queue_item_id = @queue_item_id;
        ELSE
            UPDATE dbo.sqlwatch_meta_action_queue
                SET exec_status = NULL, exec_time_start = NULL
            WHERE sql_instance = @q_instance AND queue_item_id = @queue_item_id;

        SET @processed = @processed + 1;
    END;

    RETURN @processed;
END;
GO
