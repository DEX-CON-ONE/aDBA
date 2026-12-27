-- =============================================================================
-- adba.usp_close_stale_notifications — keep an undelivered backlog from flooding channels.
-- =============================================================================
-- When the sender has been down, its queue holds alerts that are no longer news. This closes
-- every message older than adba.config 'notify_max_age_minutes' and queues ONE summary per
-- channel in their place. It also returns messages a crashed sender left half-sent.
--
-- Runs in the Notify job before new alerts are queued, and again at the start of every sender
-- run, so a sender that is started by hand after months still sends one summary, not the backlog.
--
-- Closed messages are kept as exec_status 'expired' and point to their summary through
-- rolled_into_id. While the outage lasts the same summary is updated, not repeated.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_close_stale_notifications]
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @now DATETIME2 (3) = SYSUTCDATETIME(),
            @inst VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')),
            @max_age INT = TRY_CONVERT(INT, (SELECT config_value FROM adba.config WHERE config_key = N'notify_max_age_minutes'));
    IF @max_age IS NULL OR @max_age <= 0 SET @max_age = 240;
    DECLARE @cutoff DATETIME2 (3) = DATEADD(MINUTE, -@max_age, @now),
            @local_offset INT = DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME());

    BEGIN TRANSACTION;

    -- One runner at a time: the Notify job and the sender may overlap.
    DECLARE @lock INT;
    EXEC @lock = sp_getapplock @Resource = N'adba.close_stale_notifications', @LockMode = 'Exclusive', @LockTimeout = 10000;
    IF @lock < 0 BEGIN ROLLBACK TRANSACTION; RETURN; END;

    -- 1. A sender that stopped between claim and result leaves its rows in 'sending'.
    UPDATE adba.outbound_message
    SET exec_status = N'pending', claimed_utc = NULL
    WHERE exec_status = N'sending' AND ISNULL(claimed_utc, created_utc) < DATEADD(MINUTE, -15, @now);

    -- 2. Alerts nobody has turned into messages yet (the Notify job itself was stopped).
    DECLARE @ingress TABLE (sql_instance VARCHAR (32), action_exec NVARCHAR (MAX), queued_utc DATETIME2 (3));
    UPDATE dbo.sqlwatch_meta_action_queue
    SET exec_status = 'OK', exec_time_end = SYSDATETIME()
    OUTPUT inserted.sql_instance, inserted.action_exec, DATEADD(MINUTE, -@local_offset, inserted.time_queued) INTO @ingress
    WHERE action_exec_type = 'ADBA_NOTIFY' AND (exec_status IS NULL OR exec_status = 'PROCESSING')
      AND time_queued < DATEADD(MINUTE, @local_offset, @cutoff);

    INSERT INTO adba.outbound_message
        (sql_instance, channel, severity, escalation_tier, incident_id, approval_id, canon_ref, dedup_key, subject, exec_status, created_utc)
    SELECT i.sql_instance, N'EMAIL', s.severity, s.severity,
           TRY_CONVERT(BIGINT, JSON_VALUE(j.doc, N'$.incident_id')), TRY_CONVERT(BIGINT, JSON_VALUE(j.doc, N'$.approval_id')),
           LEFT(JSON_VALUE(j.doc, N'$.canon_ref'), 8), N'stale-queue-item',
           LEFT(COALESCE(JSON_VALUE(j.doc, N'$.params.summary'), JSON_VALUE(j.doc, N'$.action_code'), N'alert'), 400),
           N'expired', i.queued_utc
    FROM @ingress i
    CROSS APPLY (SELECT doc = CASE WHEN ISJSON(i.action_exec) = 1 THEN i.action_exec ELSE N'{}' END) j
    CROSS APPLY (SELECT severity = CASE WHEN JSON_VALUE(j.doc, N'$.severity') IN (N'Emergency', N'Critical', N'Warning', N'Info')
                                        THEN JSON_VALUE(j.doc, N'$.severity') ELSE N'Warning' END) s;

    -- 3. Everything to close, per channel. Info rows waiting for the daily digest are left for
    --    the digest, ROLLUP rows for the central server, and summaries are never rolled up.
    DECLARE @stale TABLE (outbound_id BIGINT PRIMARY KEY, sql_instance VARCHAR (32) NOT NULL, channel NVARCHAR (16) NOT NULL);
    INSERT INTO @stale (outbound_id, sql_instance, channel)
    SELECT outbound_id, sql_instance, channel
    FROM adba.outbound_message WITH (UPDLOCK, READPAST)
    WHERE rolled_into_id IS NULL AND channel <> N'ROLLUP' AND digest_batch IS NULL
      AND created_utc < @cutoff AND dedup_key NOT LIKE N'%|BACKLOG|%'
      AND exec_status IN (N'pending', N'failed', N'expired');

    DECLARE @group TABLE (id INT IDENTITY (1, 1) PRIMARY KEY, sql_instance VARCHAR (32) NOT NULL, channel NVARCHAR (16) NOT NULL);
    INSERT INTO @group (sql_instance, channel) SELECT DISTINCT sql_instance, channel FROM @stale;

    DECLARE @id INT = 1, @q_inst VARCHAR (32), @channel NVARCHAR (16), @summary BIGINT, @key NVARCHAR (256),
            @n INT, @first DATETIME2 (3), @last DATETIME2 (3), @lines NVARCHAR (MAX), @approvals INT,
            @subject NVARCHAR (400), @body NVARCHAR (MAX), @payload NVARCHAR (MAX);

    WHILE EXISTS (SELECT 1 FROM @group WHERE id = @id)
    BEGIN
        SELECT @q_inst = sql_instance, @channel = channel FROM @group WHERE id = @id;
        SELECT @key = CONCAT(@q_inst, N'|BACKLOG|', @channel), @summary = NULL;

        SELECT TOP (1) @summary = outbound_id FROM adba.outbound_message
        WHERE sql_instance = @q_inst AND dedup_key = @key AND channel = @channel AND exec_status IN (N'pending', N'failed')
        ORDER BY outbound_id DESC;

        IF @summary IS NULL
        BEGIN
            INSERT INTO adba.outbound_message (sql_instance, channel, severity, escalation_tier, dedup_key, subject, exec_status, created_utc)
            VALUES (@q_inst, @channel, N'Warning', N'Warning', @key, N'', N'pending', @now);
            SET @summary = SCOPE_IDENTITY();
        END;

        UPDATE o SET exec_status = N'expired', rolled_into_id = @summary
        FROM adba.outbound_message o
        JOIN @stale s ON s.outbound_id = o.outbound_id
        WHERE s.sql_instance = @q_inst AND s.channel = @channel;

        SELECT @n = COUNT(*), @first = MIN(created_utc), @last = MAX(created_utc)
        FROM adba.outbound_message WHERE rolled_into_id = @summary;

        SELECT @lines = STRING_AGG(CONVERT(NVARCHAR (MAX), CONCAT(N'- ', g.name, N': ', g.n, N' (last ', CONVERT(NVARCHAR (16), g.last_utc, 120), N' UTC)')), NCHAR(10))
                        WITHIN GROUP (ORDER BY g.n DESC, g.name)
        FROM (SELECT TOP (10) name = COALESCE(NULLIF(canon_ref, ''), N'other'), n = COUNT(*), last_utc = MAX(created_utc)
              FROM adba.outbound_message WHERE rolled_into_id = @summary
              GROUP BY COALESCE(NULLIF(canon_ref, ''), N'other') ORDER BY COUNT(*) DESC) g;

        SELECT @approvals = COUNT(*) FROM adba.approval WHERE status = N'pending' AND (expires_utc IS NULL OR expires_utc > @now);

        SET @subject = CONCAT(N'[Warning] ', (SELECT label FROM adba.ufn_server_label(@q_inst)), N': ', @n, N' older alert(s) were not delivered');
        SET @body = CONCAT(
            @n, N' alert(s) raised between ', CONVERT(NVARCHAR (16), @first, 120), N' and ', CONVERT(NVARCHAR (16), @last, 120),
            N' UTC could not be delivered in time. They are closed and will not be sent one by one.', NCHAR(10), NCHAR(10),
            N'By check (top 10):', NCHAR(10), @lines, NCHAR(10), NCHAR(10),
            CASE WHEN @approvals > 0 THEN CONCAT(@approvals, N' approval(s) are still waiting for a decision.', NCHAR(10)) ELSE N'' END,
            N'For what is wrong now, run: EXEC adba.usp_health_report;');
        SELECT @payload = rendered_payload
        FROM adba.ufn_render_channel_payload(@channel, N'Warning', @subject, @body, NULL, NULL, NULL, @key);

        UPDATE adba.outbound_message
        SET subject = @subject, body_md = @body, rendered_payload = @payload, exec_status = N'pending',
            retry_count = 0, next_attempt_utc = NULL, created_utc = @now
        WHERE outbound_id = @summary;

        SET @id += 1;
    END;

    COMMIT TRANSACTION;
END;
GO
