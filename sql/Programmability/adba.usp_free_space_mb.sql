-- =============================================================================
-- adba.usp_free_space_mb — free space on the volume that holds a folder.
-- =============================================================================
-- @free_mb is NULL when it cannot be read, for example for a network share. The longest
-- matching mount point wins, because a folder can be its own volume. Read-only.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_free_space_mb]
    @folder  NVARCHAR (4000),
    @free_mb BIGINT = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @free_mb = NULL;

    DECLARE @sql NVARCHAR (MAX) = N'
        SELECT TOP (1) @mb = v.free_bytes / 1048576
        FROM (
            SELECT path = vs.volume_mount_point, free_bytes = vs.available_bytes
            FROM sys.master_files f
            CROSS APPLY sys.dm_os_volume_stats(f.database_id, f.file_id) vs
            UNION ALL
            SELECT fixed_drive_path, free_space_in_bytes FROM sys.dm_os_enumerate_fixed_drives
        ) v
        WHERE v.path IS NOT NULL AND LEFT(@d + N''\'', LEN(v.path)) = v.path
        ORDER BY LEN(v.path) DESC;';
    BEGIN TRY
        EXEC sys.sp_executesql @sql, N'@d nvarchar(4000), @mb bigint OUTPUT', @d = @folder, @mb = @free_mb OUTPUT;
    END TRY
    BEGIN CATCH
        SET @free_mb = NULL;
    END CATCH;
END;
GO
