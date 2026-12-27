-- =============================================================================
-- adba.usp_change_raise — a person asks for a change (an RFC).
-- =============================================================================
-- The request goes through the same approval, window, worker and audit as one aDBA raises
-- itself; it always needs a decision, whatever the mode. The person who asked may also approve
-- it: both names are kept on the record.
--
-- Only actions whose target a person can name are accepted, and the values are bound as
-- parameters by the worker, never joined into SQL.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_change_raise]
    @action_code   NVARCHAR (64),
    @reason        NVARCHAR (1000),
    @requested_by  SYSNAME        = NULL,
    @database_name SYSNAME        = NULL,
    @schema_name   SYSNAME        = NULL,
    @object_name   SYSNAME        = NULL,
    @index_name    SYSNAME        = NULL,
    @file_name     SYSNAME        = NULL,
    @new_size_mb   INT            = NULL,
    @backup_type   NVARCHAR (10)  = NULL,
    @run_now       BIT            = 0,     -- 1 = run once approved, without waiting for a maintenance window
    @change_id     BIGINT         = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SELECT @reason = NULLIF(LTRIM(RTRIM(@reason)), N''), @schema_name = NULLIF(LTRIM(RTRIM(@schema_name)), N''),
           @object_name = NULLIF(LTRIM(RTRIM(@object_name)), N''), @index_name = NULLIF(LTRIM(RTRIM(@index_name)), N''),
           @file_name = NULLIF(LTRIM(RTRIM(@file_name)), N''), @requested_by = ISNULL(NULLIF(@requested_by, N'system'), ORIGINAL_LOGIN());

    IF @action_code IS NULL OR @action_code NOT IN (N'run_backup', N'run_checkdb', N'update_statistics', N'index_rebuild', N'grow_file')
        THROW 50100, 'That change cannot be requested here.', 1;
    IF NOT EXISTS (SELECT 1 FROM adba.action_catalog
                   WHERE action_code = @action_code
                     -- "Only watch" switches off what aDBA does by itself, not what a person asks for.
                     AND (enabled = 1 OR (auto_allowed = 1 AND EXISTS (SELECT 1 FROM adba.config WHERE config_key = N'remediation_mode' AND config_value = N'detect_only')))
                     AND (available_mi = 1 OR CONVERT(INT, SERVERPROPERTY('EngineEdition')) <> 8))
        THROW 50100, 'That change is switched off or not available on this server.', 1;
    IF @reason IS NULL OR LEN(@reason) < 5
        THROW 50100, 'Say why the change is needed.', 1;
    IF NOT EXISTS (SELECT 1 FROM adba.vw_user_database WHERE name = @database_name AND state_desc = N'ONLINE')
        THROW 50100, 'Choose an online database.', 1;
    IF @action_code <> N'run_backup' AND EXISTS (SELECT 1 FROM adba.vw_user_database WHERE name = @database_name AND is_secondary = 1)
        THROW 50100, 'That database is a read-only secondary copy here. Raise the change on the primary.', 1;
    IF @action_code IN (N'update_statistics', N'index_rebuild') AND (@schema_name IS NULL OR @object_name IS NULL)
        THROW 50100, 'Enter the schema and the table.', 1;
    IF @action_code = N'index_rebuild' AND @index_name IS NULL
        THROW 50100, 'Enter the index.', 1;
    IF @action_code = N'grow_file' AND (@file_name IS NULL OR @new_size_mb IS NULL OR @new_size_mb < 1)
        THROW 50100, 'Enter the file''s logical name and its new size in MB.', 1;
    IF @new_size_mb > 16777216
        THROW 50100, 'A file can be at most 16777216 MB (16 TB).', 1;
    IF @action_code = N'run_backup' AND (@backup_type IS NULL OR @backup_type NOT IN (N'full', N'log'))
        THROW 50100, 'Choose a full or a log backup.', 1;

    -- Leave out what the action does not use, so the record shows only what will be done.
    IF @action_code NOT IN (N'update_statistics', N'index_rebuild') SELECT @schema_name = NULL, @object_name = NULL;
    IF @action_code <> N'index_rebuild' SET @index_name = NULL;
    IF @action_code <> N'grow_file' SELECT @file_name = NULL, @new_size_mb = NULL;
    IF @action_code <> N'run_backup' SET @backup_type = NULL;
    SET @run_now = CASE WHEN @run_now = 1 AND EXISTS (SELECT 1 FROM adba.action_catalog WHERE action_code = @action_code AND requires_window = 1) THEN 1 END;

    -- sql_instance is VARCHAR (32) across the vendored tables; @@SERVERNAME is what the engine uses.
    DECLARE @instance VARCHAR (32) = @@SERVERNAME, @application_id INT, @summary NVARCHAR (1000),
            @trigger_ref NVARCHAR (256) = LEFT(CONCAT_WS(N':', N'manual', @action_code, @database_name, @schema_name,
                                                         @object_name, @index_name, @file_name, @backup_type), 256);
    IF EXISTS (SELECT 1 FROM adba.change_request
               WHERE sql_instance = @instance AND trigger_ref = @trigger_ref AND closed_utc IS NULL)
        THROW 50100, 'The same change is already open.', 1;

    IF (SELECT COUNT(*) FROM adba.change_request WHERE requested_by = @requested_by AND closed_utc IS NULL) >= 20
        THROW 50100, 'You already have 20 open requests. Decide or cancel some first.', 1;

    DECLARE @params NVARCHAR (MAX) =
        (SELECT database_name = @database_name, schema_name = @schema_name, object_name = @object_name, index_name = @index_name,
                file_name = @file_name, new_size_mb = @new_size_mb, backup_type = @backup_type,
                run_now = @run_now
         FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
    SELECT @summary = CONCAT(N'Approval required: ', display_name, N' on ', (SELECT label FROM adba.ufn_server_label(@instance)), N', requested by ', @requested_by)
    FROM adba.action_catalog WHERE action_code = @action_code;
    -- The same application as adba.usp_remediation_dispatch would choose.
    SELECT TOP (1) @application_id = e.application_id
    FROM adba.app_environment e
    JOIN adba.application ap ON ap.application_id = e.application_id AND ap.enabled = 1
    WHERE e.enabled = 1 AND e.sql_instance = @instance AND e.database_name = @database_name
    ORDER BY e.app_env_id;

    EXEC adba.usp_change_open
        @action_code = @action_code, @sql_instance = @instance, @tier = N'APPROVAL', @needs_approval = 1,
        @trigger_ref = @trigger_ref, @params_json = @params, @application_id = @application_id, @summary = @summary,
        @audit_note = N'requested by a person; awaiting human decision', @requested_by = @requested_by, @reason = @reason,
        @change_id = @change_id OUTPUT;
END;
GO
