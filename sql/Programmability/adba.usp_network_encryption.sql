-- =============================================================================
-- adba.usp_network_encryption — how is TLS set up for connections? (checks K2 and K3)
-- =============================================================================
-- Windows: the instance's network settings in the registry (sys.dm_server_registry).
-- Linux:   that view has no network rows. The settings are in /var/opt/mssql/mssql.conf,
--          [network] forceencryption and tlscert; a missing file means the defaults (both off).
--
-- A NULL output means it could not be read, for example because the login may not read files
-- (ADMINISTER BULK OPERATIONS). The checks then make no claim.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_network_encryption]
    @force_encryption BIT = NULL OUTPUT,
    @has_certificate  BIT = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SELECT @force_encryption = NULL, @has_certificate = NULL;

    IF EXISTS (SELECT 1 FROM sys.dm_os_host_info WHERE host_platform = N'Linux')
    BEGIN
        DECLARE @conf NVARCHAR (MAX) = N'', @exists INT;
        EXEC sys.sp_executesql N'SELECT @x = file_exists FROM sys.dm_os_file_exists(N''/var/opt/mssql/mssql.conf'');',
            N'@x int OUTPUT', @x = @exists OUTPUT;
        IF @exists = 1
        BEGIN
            IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, 'ADMINISTER BULK OPERATIONS'), 0) = 0 RETURN;
            EXEC sys.sp_executesql
                N'SELECT @c = CONVERT(nvarchar(max), BulkColumn) FROM OPENROWSET(BULK N''/var/opt/mssql/mssql.conf'', SINGLE_CLOB) f;',
                N'@c nvarchar(max) OUTPUT', @c = @conf OUTPUT;
        END;
        SELECT @force_encryption = ISNULL(MAX(CASE WHEN l.line IN (N'forceencryption=1', N'forceencryption=true') THEN 1 ELSE 0 END), 0),
               @has_certificate  = ISNULL(MAX(CASE WHEN l.line LIKE N'tlscert=_%' THEN 1 ELSE 0 END), 0)
        FROM STRING_SPLIT(REPLACE(ISNULL(@conf, N''), NCHAR(13), N''), NCHAR(10)) s
        CROSS APPLY (SELECT line = LOWER(REPLACE(REPLACE(s.value, N' ', N''), NCHAR(9), N''))) l;
        RETURN;
    END;

    EXEC sys.sp_executesql
        N'SELECT @f = ISNULL(MAX(CASE WHEN value_name = N''ForceEncryption''
                                       AND TRY_CONVERT(int, CONVERT(nvarchar(16), value_data)) = 1 THEN 1 ELSE 0 END), 0),
                 @c = ISNULL(MAX(CASE WHEN value_name = N''Certificate''
                                       AND NULLIF(LTRIM(RTRIM(CONVERT(nvarchar(256), value_data))), N'''') IS NOT NULL THEN 1 ELSE 0 END), 0)
          FROM sys.dm_server_registry WHERE registry_key LIKE N''%SuperSocketNetLib%'';',
        N'@f bit OUTPUT, @c bit OUTPUT', @f = @force_encryption OUTPUT, @c = @has_certificate OUTPUT;
END;
GO
