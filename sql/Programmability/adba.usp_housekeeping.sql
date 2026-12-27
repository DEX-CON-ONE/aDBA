-- =============================================================================
-- adba.usp_housekeeping — remove aDBA's own expired data and backup files.
-- =============================================================================
-- Run daily by the 'aDBA - Housekeeping' job. Applies the SQLWATCH retention settings to the
-- monitoring data, removes expired aDBA backups (adba.usp_backup_cleanup), then expires
-- metric samples, closed notifications, finished changes and, on a central server, old receipts and daily scores.
--
-- Each step has its own TRY/CATCH, so one failing step does not stop the rest. The
-- procedure still fails at the end, so the Agent job shows red.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_housekeeping]
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @steps TABLE (id INT IDENTITY (1, 1) PRIMARY KEY, proc_name NVARCHAR (300) NOT NULL);
    INSERT INTO @steps (proc_name)
    VALUES (N'dbo.usp_sqlwatch_internal_retention'),
           (N'dbo.usp_sqlwatch_internal_purge_deleted_items'),
           (N'adba.usp_backup_cleanup');

    DECLARE @id INT = 1, @proc NVARCHAR (300), @failed NVARCHAR (1800) = N'';
    WHILE EXISTS (SELECT 1 FROM @steps WHERE id = @id)
    BEGIN
        SELECT @proc = proc_name FROM @steps WHERE id = @id;
        BEGIN TRY
            EXEC @proc;
        END TRY
        BEGIN CATCH
            SET @failed = LEFT(CONCAT(@failed, N' ', @proc, N': ', ERROR_MESSAGE()), 1800);
            IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        END CATCH;
        SET @id += 1;
    END;

    DECLARE @samples INT = TRY_CONVERT(INT, (SELECT config_value FROM adba.config WHERE config_key = N'metric_sample_retention_days')),
            @outbound INT = TRY_CONVERT(INT, (SELECT config_value FROM adba.config WHERE config_key = N'outbound_retention_days')),
            @inbox INT = TRY_CONVERT(INT, (SELECT config_value FROM adba.config WHERE config_key = N'rollup_inbox_retention_days')),
            @scores INT = TRY_CONVERT(INT, (SELECT config_value FROM adba.config WHERE config_key = N'fleet_score_retention_days')),
            @changes INT = TRY_CONVERT(INT, (SELECT config_value FROM adba.config WHERE config_key = N'change_retention_days')),
            @rows INT = 1;
    BEGIN TRY
        WHILE @rows > 0
        BEGIN
            DELETE TOP (10000) FROM adba.metric_sample
            WHERE snapshot_time < DATEADD(DAY, -ISNULL(NULLIF(@samples, 0), 35), SYSUTCDATETIME());
            SET @rows = @@ROWCOUNT;
        END;
        SET @rows = 1;
        WHILE @rows > 0
        BEGIN
            DELETE TOP (10000) FROM adba.outbound_message
            WHERE created_utc < DATEADD(DAY, -ISNULL(NULLIF(@outbound, 0), 90), SYSUTCDATETIME())
              AND exec_status NOT IN (N'pending', N'sending');
            SET @rows = @@ROWCOUNT;
        END;
        SET @rows = 1;
        WHILE @rows > 0
        BEGIN
            DELETE TOP (10000) FROM adba.rollup_inbox
            WHERE received_utc < DATEADD(DAY, -ISNULL(NULLIF(@inbox, 0), 14), SYSUTCDATETIME());
            SET @rows = @@ROWCOUNT;
        END;
        SET @rows = CASE WHEN @changes > 0 THEN 1 ELSE 0 END;
        WHILE @rows > 0
        BEGIN
            DELETE TOP (10000) FROM adba.change_request WHERE closed_utc < DATEADD(DAY, -@changes, SYSUTCDATETIME());
            SET @rows = @@ROWCOUNT;
        END;
        -- The text of someone's query can hold customer data, and is only needed to decide.
        UPDATE adba.change_request SET context = JSON_MODIFY(context, N'$.last_query', NULL)
        WHERE closed_utc < DATEADD(DAY, -30, SYSUTCDATETIME()) AND ISJSON(context) = 1 AND JSON_VALUE(context, N'$.last_query') IS NOT NULL;
        DELETE FROM adba.fleet_score_day
        WHERE day_utc < DATEADD(DAY, -ISNULL(NULLIF(@scores, 0), 400), SYSUTCDATETIME());
    END TRY
    BEGIN CATCH
        SET @failed = LEFT(CONCAT(@failed, N' expiry: ', ERROR_MESSAGE()), 1800);
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    END CATCH;

    IF @failed <> N''
    BEGIN
        SET @failed = CONCAT(N'usp_housekeeping failed in:', @failed);
        THROW 50018, @failed, 1;
    END;
END;
GO
