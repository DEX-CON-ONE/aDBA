-- =============================================================================
-- adba.usp_escalation_tick — SLA breach -> escalate one tier / re-page (ADR-008, canon §3).
-- =============================================================================
-- The ack/SLA timer. Run on a short cadence (Agent job). For every UNACKED outbound row
-- that was DELIVERED, whose sla_deadline_utc has passed and whose incident is still open, it:
--   * RE-FIRES the page for an unacked Critical/Emergency (canon §3: "re-page if unacked"),
--   * ESCALATES one tier when an ack SLA is breached (Warning->Critical, Critical->Emergency),
--     by enqueuing a fresh ADBA_NOTIFY at the higher severity (which the consumer then fans
--     out per the higher tier's routing — adding PAGER, secondary page, etc.).
-- It NEVER throttles an Emergency re-fire for an open, unacked incident; it does dedup so an
-- already-escalated incident is not escalated twice in the same window.
--
-- A SAFE-AUTO failure escalating one tier (canon §3) is handled at dispatch/worker time, not
-- here; this proc owns only the ack/SLA-driven escalation of an OPEN human-priority incident.
--
-- An undelivered message is never escalated: nobody could have acknowledged it, and re-paging
-- into a stopped sender only grows its queue.
--
-- During a quiet period only Emergency incidents are paged again; the rest resume after it.
--
-- INPUTS:
--   @debug  1 = PRINT planned escalations and do not enqueue.
-- SECURITY (ADR-010): no secrets; only enqueues NOTIFY descriptors (data) for the consumer.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_escalation_tick]
    @debug    BIT           = 0,
    @at_local DATETIME2 (0) = NULL   -- evaluation instant for the quiet period (testability)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @now DATETIME2(3) = SYSUTCDATETIME();
    SET @at_local = ISNULL(@at_local, CONVERT(DATETIME2 (0), SYSDATETIME()));
    DECLARE @quiet BIT = CASE WHEN EXISTS (SELECT 1 FROM adba.ufn_window_resolve(@at_local, NULL, N'instance')
                                           WHERE quiet_window_id IS NOT NULL) THEN 1 ELSE 0 END;

    -- Breached, unacked, human-priority outbound rows tied to a still-open incident.
    DECLARE @breach TABLE
    (
        outbound_id    BIGINT,
        sql_instance   VARCHAR (32),
        incident_id    BIGINT,
        approval_id    BIGINT,
        canon_ref      VARCHAR (8),
        severity       NVARCHAR (16),
        escalation_tier NVARCHAR (16),
        dedup_key      NVARCHAR (256),
        subject        NVARCHAR (400)
    );

    INSERT INTO @breach
    SELECT o.outbound_id, o.sql_instance, o.incident_id, o.approval_id, o.canon_ref,
           o.severity, o.escalation_tier, o.dedup_key, o.subject
    FROM adba.outbound_message o
    JOIN adba.incident inc ON inc.incident_id = o.incident_id
    WHERE o.ack_required = 1
      AND o.exec_status = N'sent'
      AND o.acknowledged_utc IS NULL
      AND o.sla_deadline_utc IS NOT NULL
      AND o.sla_deadline_utc <= @now
      AND o.escalation_tier IN (N'Critical', N'Emergency')
      AND (@quiet = 0 OR o.escalation_tier = N'Emergency')
      AND inc.status = N'open';

    DECLARE @outbound_id BIGINT, @inst VARCHAR(32), @incident_id BIGINT, @approval_id BIGINT,
            @canon_ref VARCHAR(8), @severity NVARCHAR(16), @tier NVARCHAR(16),
            @dedup_key NVARCHAR(256), @subject NVARCHAR(400);

    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT outbound_id, sql_instance, incident_id, approval_id, canon_ref,
               severity, escalation_tier, dedup_key, subject FROM @breach;
    OPEN c; FETCH NEXT FROM c INTO @outbound_id, @inst, @incident_id, @approval_id,
                                   @canon_ref, @severity, @tier, @dedup_key, @subject;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        -- Next tier up (Emergency is the ceiling -> stays Emergency, just re-pages).
        DECLARE @next_sev NVARCHAR (16) =
            CASE @severity WHEN N'Warning' THEN N'Critical'
                           WHEN N'Critical' THEN N'Emergency'
                           ELSE N'Emergency' END;

        -- Dedup: don't re-escalate the same incident to the same higher severity within 10m
        -- (canon §3 Emergency auto-escalate-to-secondary 10m; reuse as the re-fire guard).
        IF NOT EXISTS
        (
            SELECT 1 FROM adba.outbound_message o2
            WHERE o2.incident_id = @incident_id
              AND o2.severity = @next_sev
              AND o2.created_utc > DATEADD(MINUTE, -10, @now)
        )
        BEGIN
            -- Re-arm: stamp this row's SLA forward so we don't spin every tick.
            UPDATE adba.outbound_message
                SET sla_deadline_utc = DATEADD(MINUTE, 10, @now)
            WHERE outbound_id = @outbound_id;

            DECLARE @notify NVARCHAR (MAX) =
            (
                SELECT kind        = N'alert',
                       incident_id = @incident_id,
                       approval_id = @approval_id,
                       canon_ref   = @canon_ref,
                       severity    = @next_sev,
                       -- short and different for every page: a repeated page must not be
                       -- throttled as a duplicate of the one nobody answered
                       trigger_ref = CONCAT(N'esc:', @incident_id, N':', CONVERT(NVARCHAR (16), @now, 126))
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            IF @debug = 1
                PRINT CONCAT(N'[escalation] incident ', @incident_id, N' ', @severity,
                             N' -> ', @next_sev, N' (SLA breach / re-page)');
            ELSE
            BEGIN
                -- Bump the incident severity so the next page reflects the escalation.
                UPDATE adba.incident SET severity = @next_sev
                WHERE incident_id = @incident_id AND severity <> N'Emergency';

                INSERT INTO dbo.sqlwatch_meta_action_queue
                    (sql_instance, action_exec_type, action_exec, exec_status)
                VALUES
                    (@inst, N'ADBA_NOTIFY', @notify, NULL);
            END;
        END;

        FETCH NEXT FROM c INTO @outbound_id, @inst, @incident_id, @approval_id,
                               @canon_ref, @severity, @tier, @dedup_key, @subject;
    END;
    CLOSE c; DEALLOCATE c;
END;
GO
