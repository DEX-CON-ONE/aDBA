-- =============================================================================
-- adba.usp_set_allowed_programs — the programs whose blocking session may be ended automatically.
-- =============================================================================
-- @programs holds one program name per line, exactly as SQL Server shows it in
-- sys.dm_exec_sessions.program_name. It replaces the list. An empty list, as shipped, means that
-- aDBA always asks before it ends a session. The other guards (how long, how many are blocked,
-- how much must be rolled back, not a system session) still apply to a listed program.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_set_allowed_programs]
    @programs NVARCHAR (MAX),
    @actor    SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @list TABLE (name NVARCHAR (4000) NOT NULL);
    INSERT INTO @list (name)
    SELECT DISTINCT LTRIM(RTRIM(value)) FROM STRING_SPLIT(REPLACE(ISNULL(@programs, N''), NCHAR(13), N''), NCHAR(10))
    WHERE LTRIM(RTRIM(value)) <> N'';
    IF (SELECT COUNT(*) FROM @list) > 50 OR EXISTS (SELECT 1 FROM @list WHERE LEN(name) > 128)
        THROW 50100, 'Enter up to 50 program names of up to 128 characters.', 1;

    DECLARE @json NVARCHAR (MAX) = CONCAT(N'[', (SELECT STRING_AGG(CONVERT(NVARCHAR (MAX), N'"' + STRING_ESCAPE(name, 'json') + N'"'), N',')
                                                        WITHIN GROUP (ORDER BY name) FROM @list), N']');
    SET @actor = ISNULL(@actor, ORIGINAL_LOGIN());
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = @actor;
    UPDATE adba.guard_definition
    SET config_json = JSON_MODIFY(ISNULL(config_json, N'{}'), N'$.allowed_apps', JSON_QUERY(@json)),
        modified_utc = SYSUTCDATETIME(), modified_by = @actor
    WHERE guard_name = N'app_allowlist';
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = NULL;
END;
GO
