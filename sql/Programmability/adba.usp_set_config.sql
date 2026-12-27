-- adba.usp_set_config — change one setting listed in adba.vw_setting, within its limits.
-- Errors numbered 50100 in this and the other settings procedures are written for the person at
-- the screen, and the app shows them as they are. adba.catalog_audit records every change.
CREATE PROCEDURE [adba].[usp_set_config]
    @setting_key NVARCHAR (128),
    @value       NVARCHAR (400),
    @actor       SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @label NVARCHAR (200), @type NVARCHAR (10), @min INT, @max INT, @unit NVARCHAR (20), @msg NVARCHAR (400);
    SELECT @label = label, @type = value_type, @min = min_value, @max = max_value, @unit = unit
    FROM adba.vw_setting WHERE setting_key = @setting_key;
    IF @label IS NULL
        THROW 50100, 'That setting cannot be changed here.', 1;

    SET @value = LTRIM(RTRIM(@value));
    IF @type = N'bool'
    BEGIN
        SET @value = CASE WHEN @value IN (N'true', N'1', N'on') THEN N'true' WHEN @value IN (N'false', N'0', N'off') THEN N'false' END;
        IF @value IS NULL
            THROW 50100, 'Choose on or off.', 1;
    END
    ELSE
    BEGIN
        -- Digits only: TRY_CONVERT alone reads an empty string as 0.
        IF @value IS NULL OR @value = N'' OR @value LIKE N'%[^0-9]%' OR TRY_CONVERT(INT, @value) IS NULL
           OR TRY_CONVERT(INT, @value) NOT BETWEEN @min AND @max
        BEGIN
            SET @msg = CONCAT(@label, N': enter a whole number from ', @min, N' to ', @max, N' ', @unit, N'.');
            THROW 50100, @msg, 1;
        END;
        SET @value = CONVERT(NVARCHAR (20), CONVERT(INT, @value));
    END;

    SET @actor = ISNULL(@actor, ORIGINAL_LOGIN());
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = @actor;
    UPDATE adba.config
    SET config_value = @value, modified_utc = SYSUTCDATETIME(), modified_by = @actor
    WHERE config_key = @setting_key AND (config_value <> @value OR config_value IS NULL);
    IF NOT EXISTS (SELECT 1 FROM adba.config WHERE config_key = @setting_key)
        INSERT INTO adba.config (config_key, config_value, data_type, description, modified_by)
        VALUES (@setting_key, @value, @type, @label, @actor);
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = NULL;
END;
GO
