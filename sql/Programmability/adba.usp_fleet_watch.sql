-- =============================================================================
-- adba.usp_fleet_watch — alert when a server stops reporting (ADR-003).
-- =============================================================================
-- Run by the 'aDBA - FleetWatch' job on the central server. A server that has died cannot say so;
-- this is where it gets noticed.
--
--   * stopped         no summary for longer than its limit                    -> Critical
--   * checks_stopped  it reports, but its own checks have not run for an hour -> Warning
--   * back again      -> an Info notice, and the incident is closed
--
-- One alert per outage, repeated every adba.config 'fleet_alert_repeat_minutes' (0 = never). No
-- alert for a server that is muted for planned work, or that is not approved.
--
-- When the receiver itself is down nothing can arrive, so that is reported once, as what it is,
-- and no server is blamed. Once it is back, servers get their normal limit to report again.
-- The same holds when the receiver runs but two or more servers all fall silent together: that is
-- far more likely an expired certificate, a proxy or the network than every server at once.
--
-- Alerts use the normal route (ADBA_NOTIFY), so they reach the channels already set up here.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_fleet_watch]
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF ISNULL((SELECT config_value FROM adba.config WHERE config_key = N'node_role'), N'') <> N'central' RETURN;

    DECLARE @now DATETIME2 (3) = SYSUTCDATETIME(),
            @self VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')),
            @repeat INT = ISNULL(TRY_CONVERT(INT, (SELECT config_value FROM adba.config WHERE config_key = N'fleet_alert_repeat_minutes')), 240),
            @seen DATETIME2 (3) = TRY_CONVERT(DATETIME2 (3), (SELECT config_value FROM adba.config WHERE config_key = N'rollup_receiver_last_seen_utc'), 126),
            @resumed DATETIME2 (3) = TRY_CONVERT(DATETIME2 (3), (SELECT config_value FROM adba.config WHERE config_key = N'rollup_receiver_resumed_utc'), 126),
            @receiver_alert DATETIME2 (3) = TRY_CONVERT(DATETIME2 (3), (SELECT NULLIF(config_value, N'') FROM adba.config WHERE config_key = N'rollup_receiver_alert_utc'), 126),
            @path_alert DATETIME2 (3) = TRY_CONVERT(DATETIME2 (3), (SELECT NULLIF(config_value, N'') FROM adba.config WHERE config_key = N'rollup_path_alert_utc'), 126),
            @receiver_down BIT = 0, @path_down BIT = 0, @silent INT, @newest DATETIME2 (3);

    DECLARE @notify TABLE (severity NVARCHAR (16) NOT NULL, kind NVARCHAR (16) NOT NULL, trigger_ref NVARCHAR (200) NOT NULL, summary NVARCHAR (1000) NOT NULL);

    BEGIN TRANSACTION;

    DECLARE @lock INT;
    EXEC @lock = sp_getapplock @Resource = N'adba.fleet_watch', @LockMode = 'Exclusive', @LockTimeout = 10000;
    IF @lock < 0 BEGIN ROLLBACK TRANSACTION; RETURN; END;

    -- 1. The receiver. It matters only once another server reports here.
    IF EXISTS (SELECT 1 FROM adba.instance WHERE hmac_key_id <> 'local' AND approved = 1)
       AND (@seen IS NULL OR @seen < DATEADD(MINUTE, -5, @now))
    BEGIN
        SET @receiver_down = 1;
        IF @receiver_alert IS NULL OR (@repeat > 0 AND @receiver_alert <= DATEADD(MINUTE, -@repeat, @now))
        BEGIN
            INSERT INTO @notify (severity, kind, trigger_ref, summary)
            VALUES (N'Critical', N'alert', CONCAT(N'fleet:receiver:', CONVERT(NVARCHAR (16), @now, 126)),
                    CONCAT(N'The central summary receiver on ', @self, N' is not running (last seen ',
                           ISNULL(CONVERT(NVARCHAR (16), @seen, 120) + N' UTC', N'never'),
                           N'). Until it is back, a server that stops will not be noticed here. Restart Start-aDBARollupReceiver.ps1.'));
            UPDATE adba.config SET config_value = CONVERT(NVARCHAR (30), @now, 126), modified_utc = @now WHERE config_key = N'rollup_receiver_alert_utc';
            IF @@ROWCOUNT = 0
                INSERT INTO adba.config (config_key, config_value, data_type, description, is_secret_ref, modified_utc, modified_by)
                VALUES (N'rollup_receiver_alert_utc', CONVERT(NVARCHAR (30), @now, 126), N'string',
                        N'When the central server last alerted that its receiver is down; empty = it is running (written by adba.usp_fleet_watch).', 0, @now, SUSER_SNAME());
        END;
    END
    ELSE IF @receiver_alert IS NOT NULL
    BEGIN
        INSERT INTO @notify (severity, kind, trigger_ref, summary)
        VALUES (N'Info', N'recovery', CONCAT(N'fleet:receiver:', CONVERT(NVARCHAR (16), @receiver_alert, 126), N':back'),
                CONCAT(N'The central summary receiver on ', @self, N' is running again.'));
        UPDATE adba.config SET config_value = N'', modified_utc = @now WHERE config_key = N'rollup_receiver_alert_utc';
    END;

    -- 2. The way to the receiver. Servers report five minutes apart, so when the first one passes its
    -- limit the others have been silent for ten. Known outages and planned work do not count.
    IF @receiver_down = 0 AND (@resumed IS NULL OR @resumed <= DATEADD(MINUTE, -15, @now) OR @path_alert IS NOT NULL)
    BEGIN
        SELECT @newest = MAX(last_heartbeat_utc) FROM adba.instance WHERE hmac_key_id <> 'local' AND approved = 1;
        SELECT @silent = COUNT(*) FROM adba.vw_fleet_status v JOIN adba.instance i ON i.sql_instance = v.sql_instance
        WHERE i.hmac_key_id <> 'local' AND i.approved = 1 AND i.alert_state <> N'stopped' AND v.muted_until_utc IS NULL;
        IF @newest < DATEADD(MINUTE, -10, @now)
           AND (@path_alert IS NOT NULL
                OR (@silent >= 2 AND EXISTS (SELECT 1 FROM adba.vw_fleet_status v JOIN adba.instance i ON i.sql_instance = v.sql_instance
                                             WHERE i.hmac_key_id <> 'local' AND i.alert_state <> N'stopped' AND v.monitoring_status = N'stopped' AND v.muted_until_utc IS NULL)))
            SET @path_down = 1;
    END;
    IF @path_down = 1 AND (@path_alert IS NULL OR (@repeat > 0 AND @path_alert <= DATEADD(MINUTE, -@repeat, @now)))
    BEGIN
        INSERT INTO @notify (severity, kind, trigger_ref, summary)
        VALUES (N'Critical', N'alert', CONCAT(N'fleet:path:', CONVERT(NVARCHAR (16), @now, 126)),
                CONCAT(N'No server is getting through to the central server ', @self, N'. The last summary arrived ', CONVERT(NVARCHAR (16), @newest, 120),
                       N' UTC, and ', @silent, N' servers fell silent together. The receiver is running, so check its certificate, the proxy in front of it, its key file and the network first, then the servers.'));
        UPDATE adba.config SET config_value = CONVERT(NVARCHAR (30), @now, 126), modified_utc = @now WHERE config_key = N'rollup_path_alert_utc';
        IF @@ROWCOUNT = 0
            INSERT INTO adba.config (config_key, config_value, data_type, description, is_secret_ref, modified_utc, modified_by)
            VALUES (N'rollup_path_alert_utc', CONVERT(NVARCHAR (30), @now, 126), N'string',
                    N'When the central server last alerted that no server gets through to it; empty = they do (written by adba.usp_fleet_watch).', 0, @now, SUSER_SNAME());
    END
    ELSE IF @path_alert IS NOT NULL AND @path_down = 0 AND @receiver_down = 0
    BEGIN
        INSERT INTO @notify (severity, kind, trigger_ref, summary)
        VALUES (N'Info', N'recovery', CONCAT(N'fleet:path:', CONVERT(NVARCHAR (16), @path_alert, 126), N':back'),
                CONCAT(N'Servers are getting through to the central server ', @self, N' again.'));
        UPDATE adba.config SET config_value = N'', modified_utc = @now WHERE config_key = N'rollup_path_alert_utc';
        -- The rest get their normal limit from here, as after a receiver outage.
        UPDATE adba.config SET config_value = CONVERT(NVARCHAR (30), @now, 126), modified_utc = @now WHERE config_key = N'rollup_receiver_resumed_utc';
        SET @resumed = @now;
    END;

    -- 3. Each approved server.
    DECLARE @server TABLE (sql_instance VARCHAR (32) PRIMARY KEY, name NVARCHAR (128) NOT NULL, new_state NVARCHAR (16) NOT NULL, old_state NVARCHAR (16) NOT NULL,
        incident_id BIGINT NULL, last_alert_utc DATETIME2 (3) NULL, heartbeat_utc DATETIME2 (3) NULL, last_check_utc DATETIME2 (3) NULL, muted BIT NOT NULL);
    INSERT INTO @server (sql_instance, name, new_state, old_state, incident_id, last_alert_utc, heartbeat_utc, last_check_utc, muted)
    SELECT v.sql_instance, v.display_name, CASE v.monitoring_status WHEN N'reporting' THEN N'ok' ELSE v.monitoring_status END,
           i.alert_state, i.alert_incident_id, i.last_alert_utc, v.last_heartbeat_utc, v.last_check_utc,
           CASE WHEN v.muted_until_utc IS NOT NULL THEN 1 ELSE 0 END
    FROM adba.vw_fleet_status v
    JOIN adba.instance i ON i.sql_instance = v.sql_instance
    WHERE v.monitoring_status <> N'pending_approval'
      -- Nothing could arrive from this server while the way was closed: wait before judging it.
      AND NOT (v.monitoring_status = N'stopped' AND i.hmac_key_id <> 'local'
               AND (@receiver_down = 1 OR @path_down = 1 OR @resumed > DATEADD(MINUTE, -v.stale_after_minutes, @now)));

    DECLARE @inst VARCHAR (32), @name NVARCHAR (128), @new NVARCHAR (16), @old NVARCHAR (16), @incident BIGINT, @alerted DATETIME2 (3),
            @heartbeat DATETIME2 (3), @check DATETIME2 (3), @severity NVARCHAR (16), @text NVARCHAR (1000);

    DECLARE sc CURSOR LOCAL FAST_FORWARD FOR
        SELECT sql_instance, name, new_state, old_state, incident_id, last_alert_utc, heartbeat_utc, last_check_utc
        FROM @server
        WHERE (new_state = N'ok' AND old_state <> N'ok')
           OR (new_state <> N'ok' AND muted = 0
               AND (new_state <> old_state OR (@repeat > 0 AND last_alert_utc <= DATEADD(MINUTE, -@repeat, @now))));
    OPEN sc;
    FETCH NEXT FROM sc INTO @inst, @name, @new, @old, @incident, @alerted, @heartbeat, @check;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF @new <> @old AND @incident IS NOT NULL
            UPDATE adba.incident SET status = N'closed', closed_utc = @now WHERE incident_id = @incident AND status = N'open';

        IF @new = N'ok'
        BEGIN
            INSERT INTO @notify (severity, kind, trigger_ref, summary)
            VALUES (N'Info', N'recovery', CONCAT(N'fleet:', @inst, N':', CONVERT(NVARCHAR (16), @alerted, 126), N':back'),
                    CONCAT(@name, CASE @old WHEN N'stopped' THEN N' is reporting to the central server again.' ELSE N' is running its checks again.' END));
            UPDATE adba.instance SET alert_state = N'ok', alert_incident_id = NULL, last_alert_utc = NULL WHERE sql_instance = @inst;
        END
        ELSE
        BEGIN
            IF @new = N'stopped'
                SELECT @severity = N'Critical',
                       @text = CONCAT(@name, N' has stopped reporting. The last summary arrived ', ISNULL(CONVERT(NVARCHAR (16), @heartbeat, 120) + N' UTC', N'never'),
                                      N'. Check that the server is up, then its ''aDBA - Rollup'' job and the notification sender.');
            ELSE
                SELECT @severity = N'Warning',
                       @text = CONCAT(@name, N' is reporting, but its checks have stopped. They last ran ', ISNULL(CONVERT(NVARCHAR (16), @check, 120) + N' UTC', N'never'),
                                      N'. Its health score is out of date. Check SQL Server Agent and the ''aDBA - ProcessChecks'' job there.');
            IF @new <> @old
            BEGIN
                INSERT INTO adba.incident (sql_instance, severity, summary, status, opened_utc) VALUES (@inst, @severity, @text, N'open', @now);
                SET @incident = SCOPE_IDENTITY();
            END;
            INSERT INTO @notify (severity, kind, trigger_ref, summary)
            VALUES (@severity, N'alert', CONCAT(N'fleet:', @inst, N':', CONVERT(NVARCHAR (16), @now, 126)), @text);
            UPDATE adba.instance SET alert_state = @new, alert_incident_id = @incident, last_alert_utc = @now WHERE sql_instance = @inst;
        END;
        FETCH NEXT FROM sc INTO @inst, @name, @new, @old, @incident, @alerted, @heartbeat, @check;
    END;
    CLOSE sc;
    DEALLOCATE sc;

    INSERT INTO dbo.sqlwatch_meta_action_queue (sql_instance, action_exec_type, action_exec, exec_status)
    SELECT @self, 'ADBA_NOTIFY',
           (SELECT kind = N'alert', canon_ref = N'FLEET', trigger_ref = n.trigger_ref, severity = n.severity,
                   params = JSON_QUERY((SELECT summary = n.summary, alert_kind = n.kind FOR JSON PATH, WITHOUT_ARRAY_WRAPPER))
            FOR JSON PATH, WITHOUT_ARRAY_WRAPPER), NULL
    FROM @notify n;

    COMMIT TRANSACTION;
END;
GO
