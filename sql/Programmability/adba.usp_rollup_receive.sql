-- =============================================================================
-- adba.usp_rollup_receive — take in one server's summary on the central server (ADR-003).
-- =============================================================================
-- Called by scripts/Start-aDBARollupReceiver.ps1 AFTER it has checked the signature, with the
-- name of the key that signed it. This procedure decides whether that key may speak for the
-- server named in the summary, and stores the summary.
--
-- @result:
--   accepted          stored.
--   pending_approval  the server is new or not approved yet; only its name and what it is (version, edition, host) is kept.
--   duplicate         not newer than the one already stored. It does NOT count as a sign of life, so
--                     replaying an old summary cannot hide an outage.
--   rejected_identity the key belongs to another server, or the server to another key.
--   rejected_payload  not a summary this version understands.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_rollup_receive]
    @key_id  VARCHAR (64),
    @payload NVARCHAR (MAX),
    @result  NVARCHAR (24)  = NULL OUTPUT,
    @detail  NVARCHAR (400) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @now DATETIME2 (3) = SYSUTCDATETIME(),
            @self VARCHAR (32) = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')),
            @inst VARCHAR (32), @generated DATETIME2 (3), @schema INT, @score INT,
            @known_key VARCHAR (64), @approved BIT, @other VARCHAR (32), @previous DATETIME2 (3);
    SELECT @result = NULL, @detail = NULL;

    IF ISNULL((SELECT config_value FROM adba.config WHERE config_key = N'node_role'), N'') <> N'central'
        SELECT @result = N'rejected_payload', @detail = N'This server is not set up as the central server.';
    ELSE IF ISNULL(ISJSON(@payload), 0) = 0
        SELECT @result = N'rejected_payload', @detail = N'The summary is not valid JSON.';
    ELSE
    BEGIN
        SELECT @schema = TRY_CONVERT(INT, JSON_VALUE(@payload, N'$.schema')),
               @generated = TRY_CONVERT(DATETIME2 (3), JSON_VALUE(@payload, N'$.generated_utc'), 126),
               @score = TRY_CONVERT(INT, JSON_VALUE(@payload, N'$.score.health_score'));
        IF LEN(JSON_VALUE(@payload, N'$.sql_instance')) <= 32 SET @inst = NULLIF(JSON_VALUE(@payload, N'$.sql_instance'), N'');

        IF @schema IS NULL OR @inst IS NULL OR @generated IS NULL OR @score IS NULL OR @score NOT BETWEEN 0 AND 100
            SELECT @result = N'rejected_payload', @detail = N'The summary has no usable schema, server name, time or score.';
        -- These names are shown to people, on a terminal too, before anyone has approved the server.
        ELSE IF EXISTS (SELECT 1 FROM (SELECT v = CONVERT(NVARCHAR (MAX), @inst) UNION ALL SELECT value FROM OPENJSON(@payload, N'$.server')) n
                        WHERE n.v LIKE N'%[' + NCHAR(0) + N'-' + NCHAR(31) + NCHAR(127) + N'-' + NCHAR(159) + N']%' COLLATE Latin1_General_BIN2)
            SELECT @result = N'rejected_payload', @detail = N'A name in the summary holds control characters.', @inst = NULL;
        ELSE IF @schema <> 1
            SELECT @result = N'rejected_payload', @detail = CONCAT(N'Summary version ', @schema, N' is newer than this central server understands. Upgrade the central server first.');
        ELSE IF @generated > DATEADD(MINUTE, 10, @now)
            -- Stored, it would make every later summary look old until the clocks met.
            SELECT @result = N'rejected_payload', @detail = N'The summary is dated in the future. Check the clock on that server.';
        ELSE IF (@key_id = 'local' AND @inst <> @self) OR (@key_id <> 'local' AND @inst = @self)
            SELECT @result = N'rejected_identity', @detail = N'Only the central server itself can report under its own name.';
    END;

    BEGIN TRANSACTION;

    IF @result IS NULL
    BEGIN
        -- Serialises two summaries from the same server, and two servers claiming the same name.
        SELECT @known_key = hmac_key_id, @approved = approved
        FROM adba.instance WITH (UPDLOCK, HOLDLOCK) WHERE sql_instance = @inst;

        IF @known_key IS NULL
        BEGIN
            SELECT @other = sql_instance FROM adba.instance WITH (UPDLOCK, HOLDLOCK) WHERE hmac_key_id = @key_id;
            IF @other IS NOT NULL AND @key_id = 'local'
                SELECT @result = N'rejected_identity', @detail = CONCAT(N'This server used to be called ', @other, N'. Remove that name with Set-aDBAFleetServer.ps1 -Remove.');
            ELSE IF @other IS NOT NULL
                SELECT @result = N'rejected_identity', @detail = CONCAT(N'Key ', @key_id, N' already belongs to ', @other, N'. Give every server its own key.');
            ELSE
            BEGIN
                SET @approved = CASE WHEN @key_id = 'local' THEN 1 ELSE 0 END;
                INSERT INTO adba.instance (sql_instance, hmac_key_id, registered_utc, approved, approved_utc, approved_by, alert_state)
                VALUES (@inst, @key_id, @now, @approved, CASE WHEN @approved = 1 THEN @now END, CASE WHEN @approved = 1 THEN SUSER_SNAME() END, N'ok');
            END;
        END
        ELSE IF @known_key <> @key_id
            SELECT @result = N'rejected_identity', @detail = CONCAT(N'Server ', @inst, N' is registered with another key.');
    END;

    IF @result IS NULL
    BEGIN
        SELECT @previous = generated_utc FROM adba.fleet_instance_state WHERE sql_instance = @inst;
        IF @previous >= @generated
            SELECT @result = N'duplicate', @detail = N'A summary at least as new is already stored.';
    END;

    IF @result IS NULL
    BEGIN
        UPDATE adba.instance
        SET last_heartbeat_utc = @now, payload_schema_version = @schema,
            node_role       = LEFT(JSON_VALUE(@payload, N'$.server.node_role'), 16),
            environment     = LEFT(JSON_VALUE(@payload, N'$.server.environment'), 64),
            adba_version    = LEFT(JSON_VALUE(@payload, N'$.server.adba_version'), 50),
            product_version = LEFT(JSON_VALUE(@payload, N'$.server.product_version'), 64),
            edition         = LEFT(JSON_VALUE(@payload, N'$.server.edition'), 128),
            host_name       = LEFT(JSON_VALUE(@payload, N'$.server.host_name'), 128),
            is_clustered    = TRY_CONVERT(BIT, JSON_VALUE(@payload, N'$.server.is_clustered'))
        WHERE sql_instance = @inst;

        IF @approved = 0
            SELECT @result = N'pending_approval', @detail = N'This server is waiting to be approved on the central server.';
        ELSE
        BEGIN
            DELETE FROM adba.fleet_instance_state WHERE sql_instance = @inst;
            INSERT INTO adba.fleet_instance_state
                (sql_instance, received_utc, generated_utc, health_score, health_grade, emergency_count, critical_count, warning_count,
                 info_count, checks_evaluated, last_check_utc, pending_approvals, fixes_succeeded_24h, fixes_failed_24h,
                 outbound_pending, outbound_oldest_minutes, summary_json)
            SELECT @inst, @now, @generated, @score, LEFT(s.health_grade, 1), ISNULL(s.emergency_count, 0), ISNULL(s.critical_count, 0),
                   ISNULL(s.warning_count, 0), ISNULL(s.info_count, 0), ISNULL(s.checks_evaluated, 0),
                   TRY_CONVERT(DATETIME2 (3), JSON_VALUE(@payload, N'$.server.last_check_utc'), 126),
                   ISNULL(TRY_CONVERT(INT, JSON_VALUE(@payload, N'$.pending_approvals')), 0),
                   ISNULL(TRY_CONVERT(INT, JSON_VALUE(@payload, N'$.fixes_succeeded_24h')), 0),
                   ISNULL(TRY_CONVERT(INT, JSON_VALUE(@payload, N'$.fixes_failed_24h')), 0),
                   ISNULL(TRY_CONVERT(INT, JSON_VALUE(@payload, N'$.queue.outbound_pending_count')), 0),
                   TRY_CONVERT(INT, JSON_VALUE(@payload, N'$.queue.outbound_oldest_pending_age_min')), @payload
            FROM OPENJSON(@payload, N'$.score')
                 WITH (health_grade NVARCHAR (4), emergency_count INT, critical_count INT, warning_count INT, info_count INT, checks_evaluated INT) s;

            UPDATE adba.fleet_score_day
            SET last_score = @score, lowest_score = CASE WHEN @score < lowest_score THEN @score ELSE lowest_score END
            WHERE sql_instance = @inst AND day_utc = CONVERT(DATE, @now);
            IF @@ROWCOUNT = 0
                INSERT INTO adba.fleet_score_day (sql_instance, day_utc, last_score, lowest_score)
                VALUES (@inst, CONVERT(DATE, @now), @score, @score);

            SET @result = N'accepted';
        END;
    END;

    -- At most one receipt a minute for each key and result, so no server can fill the disk with them.
    INSERT INTO adba.rollup_inbox (received_utc, key_id, sql_instance, generated_utc, payload_bytes, result, detail)
    SELECT @now, @key_id, @inst, @generated, ISNULL(DATALENGTH(@payload), 0), @result, @detail
    WHERE NOT EXISTS (SELECT 1 FROM adba.rollup_inbox WHERE key_id = @key_id AND result = @result AND received_utc > DATEADD(MINUTE, -1, @now));

    COMMIT TRANSACTION;
END;
GO
