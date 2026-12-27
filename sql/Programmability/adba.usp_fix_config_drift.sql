-- =============================================================================
-- adba.usp_fix_config_drift — the body of the fix_config_drift action (canon H1).
-- =============================================================================
-- Corrects exactly what check H1 counts, and nothing else:
--   * max degree of parallelism 0     -> CPUs per NUMA node, at most 8
--   * cost threshold for parallelism 5 -> 50
--   * auto-shrink or auto-close on    -> off, per user database
--   * page verify not CHECKSUM        -> CHECKSUM, per user database
-- A value somebody has already chosen is left alone, because H1 does not count it.
--
-- Always needs a person's approval (ADR-005) and waits for a maintenance window, because
-- changing the two server settings clears the plan cache.
--
--   @plan_only 1 = return the plan in @before / @after and change nothing.
--   @before    JSON: every setting that differs, with its value now. This is the undo record.
--   @after     JSON: the values it sets.
--   @settings  JSON: both together, for the request a person decides about.
--
-- An approved change sets only what the request showed. A setting that has started to differ
-- since then is left for the next request.
--
-- SAFETY: RECONFIGURE applies every pending server setting, not only ours. If someone else has
-- left one pending, nothing is changed and the action fails with the setting's name.
-- Read-only databases and secondary replicas cannot be altered and are skipped (H1 skips them too).
-- One database that cannot be changed does not stop the others. If anything failed, the settings
-- that did change are written to adba.remediation_audit with their old values, and then the
-- action fails, naming what was not changed.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_fix_config_drift]
    @plan_only BIT            = 0,
    @before    NVARCHAR (MAX) = NULL OUTPUT,
    @after     NVARCHAR (MAX) = NULL OUTPUT,
    @settings  NVARCHAR (MAX) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @msg NVARCHAR (2048);
    DECLARE @change TABLE (id INT IDENTITY (1, 1) PRIMARY KEY, database_name SYSNAME NULL, setting NVARCHAR (60) NOT NULL,
                           old_value NVARCHAR (60) NOT NULL, new_value NVARCHAR (60) NOT NULL, error NVARCHAR (400) NULL);

    DECLARE @maxdop INT =
        (SELECT CASE WHEN MIN(n.cpus) > 8 THEN 8 ELSE MIN(n.cpus) END
         FROM (SELECT cpus = COUNT(*) FROM sys.dm_os_schedulers
               WHERE status = N'VISIBLE ONLINE' GROUP BY parent_node_id) n);

    INSERT INTO @change (setting, old_value, new_value)
    SELECT c.name, CONVERT(NVARCHAR (60), c.value_in_use),
           CASE c.name WHEN N'max degree of parallelism' THEN CONVERT(NVARCHAR (60), ISNULL(@maxdop, 8)) ELSE N'50' END
    FROM sys.configurations c
    WHERE (c.name = N'max degree of parallelism' AND CONVERT(INT, c.value_in_use) = 0)
       OR (c.name = N'cost threshold for parallelism' AND CONVERT(INT, c.value_in_use) = 5);

    INSERT INTO @change (database_name, setting, old_value, new_value)
    SELECT d.name, s.setting, s.old_value, s.new_value
    FROM sys.databases d
    JOIN adba.vw_user_database u ON u.database_id = d.database_id AND u.is_secondary = 0
    CROSS APPLY (VALUES (N'AUTO_SHRINK', CASE WHEN d.is_auto_shrink_on = 1 THEN N'ON' END, N'OFF'),
                        (N'AUTO_CLOSE',  CASE WHEN d.is_auto_close_on = 1 THEN N'ON' END,  N'OFF'),
                        (N'PAGE_VERIFY', CASE WHEN d.page_verify_option_desc <> N'CHECKSUM'
                                              THEN CONVERT(NVARCHAR (60), d.page_verify_option_desc) END, N'CHECKSUM')
                ) s (setting, old_value, new_value)
    WHERE s.old_value IS NOT NULL AND d.state_desc = N'ONLINE' AND d.is_read_only = 0;

    DECLARE @shown NVARCHAR (MAX) =
        (SELECT TOP (1) JSON_QUERY(cr.context, N'$.settings') FROM adba.change_request cr
         WHERE cr.action_code = N'fix_config_drift' AND cr.state = N'implementing' AND ISJSON(cr.context) = 1
         ORDER BY cr.change_id DESC);
    IF @plan_only = 0 AND @shown IS NOT NULL
        DELETE c FROM @change c
        WHERE NOT EXISTS (SELECT 1 FROM OPENJSON(@shown) WITH ([database] NVARCHAR (128), setting NVARCHAR (60), new_value NVARCHAR (60)) s
                          WHERE s.setting = c.setting AND s.new_value = c.new_value AND ISNULL(s.[database], N'') = ISNULL(c.database_name, N''));

    SET @settings = (SELECT database_name AS [database], setting, old_value, new_value FROM @change ORDER BY id FOR JSON PATH);
    SET @before = (SELECT database_name AS [database], setting, old_value AS [value] FROM @change ORDER BY id FOR JSON PATH);
    SET @after  = (SELECT database_name AS [database], setting, new_value AS [value] FROM @change ORDER BY id FOR JSON PATH);
    SELECT @before = ISNULL(@before, N'[]'), @after = ISNULL(@after, N'[]');
    IF @plan_only = 1 OR @before = N'[]' RETURN;

    DECLARE @id INT = 0, @db SYSNAME, @setting NVARCHAR (60), @new NVARCHAR (60), @do NVARCHAR (MAX), @value INT;

    ---------------------------------------------------------------- server settings
    IF EXISTS (SELECT 1 FROM @change WHERE database_name IS NULL)
    BEGIN
        -- min server memory reports a running value of 16 when it is set to 0.
        DECLARE @pending NVARCHAR (400) =
            (SELECT TOP (1) c.name FROM sys.configurations c
             WHERE c.value <> c.value_in_use AND c.is_dynamic = 1
               AND NOT (c.name = N'min server memory (MB)' AND CONVERT(INT, c.value) = 0)
             ORDER BY c.name);
        IF @pending IS NOT NULL
        BEGIN
            SET @msg = CONCAT(N'fix_config_drift: the server setting "', @pending,
                              N'" was changed by someone but not applied yet. Apply or undo it first; nothing was changed.');
            THROW 50024, @msg, 1;
        END;

        DECLARE @advanced INT = (SELECT CONVERT(INT, value_in_use) FROM sys.configurations WHERE name = N'show advanced options');
        IF @advanced = 0
        BEGIN
            EXEC sys.sp_configure N'show advanced options', 1;
            RECONFIGURE;
        END;
        WHILE 1 = 1
        BEGIN
            SET @setting = NULL;
            SELECT TOP (1) @id = id, @setting = setting, @value = CONVERT(INT, new_value)
            FROM @change WHERE database_name IS NULL AND id > @id ORDER BY id;
            IF @setting IS NULL BREAK;
            EXEC sys.sp_configure @setting, @value;
        END;
        RECONFIGURE;
        IF @advanced = 0
        BEGIN
            EXEC sys.sp_configure N'show advanced options', 0;
            RECONFIGURE;
        END;
    END;

    ---------------------------------------------------------------- database settings
    SET @id = 0;
    WHILE 1 = 1
    BEGIN
        SET @db = NULL;
        SELECT TOP (1) @id = id, @db = database_name, @setting = setting, @new = new_value
        FROM @change WHERE database_name IS NOT NULL AND id > @id ORDER BY id;
        IF @db IS NULL BREAK;
        -- @setting and @new come from the fixed list above, never from outside.
        SET @do = N'ALTER DATABASE ' + QUOTENAME(@db) + N' SET ' + @setting + N' ' + @new + N' WITH NO_WAIT;';
        BEGIN TRY
            EXEC sys.sp_executesql @do;
        END TRY
        BEGIN CATCH
            UPDATE @change SET error = LEFT(ERROR_MESSAGE(), 400) WHERE id = @id;
        END CATCH;
    END;

    IF NOT EXISTS (SELECT 1 FROM @change WHERE error IS NOT NULL) RETURN;

    -- An output value is lost when a procedure throws, so the undo record is saved here.
    IF EXISTS (SELECT 1 FROM @change WHERE error IS NULL)
        INSERT INTO adba.remediation_audit (sql_instance, action_code, tier, trigger_ref, before_snapshot, after_snapshot, outcome, error_text, completed_utc)
        SELECT CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')), N'fix_config_drift', N'APPROVAL', N'chk:H1',
               (SELECT database_name AS [database], setting, old_value AS [value] FROM @change WHERE error IS NULL ORDER BY id FOR JSON PATH),
               (SELECT database_name AS [database], setting, new_value AS [value] FROM @change WHERE error IS NULL ORDER BY id FOR JSON PATH),
               N'success', N'partly applied: these settings were changed, others failed', SYSUTCDATETIME();

    SELECT @msg = LEFT(CONCAT(N'fix_config_drift: not changed: ',
                              STRING_AGG(CONVERT(NVARCHAR (MAX), CONCAT(database_name, N' ', setting, N' (', error, N')')), N'; ')), 2000)
    FROM @change WHERE error IS NOT NULL;
    THROW 50024, @msg, 1;
END;
GO
