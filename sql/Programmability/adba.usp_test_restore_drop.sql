-- =============================================================================
-- adba.usp_test_restore_drop — remove the copy made by adba.usp_test_restore.
-- =============================================================================
-- Internal: call adba.usp_test_restore instead. Drops the database aDBA_restore_test, and only
-- while a row in adba.restore_test says that a test is running. The name is fixed here, so no
-- caller can point it at another database.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_test_restore_drop]
AS
BEGIN
    SET NOCOUNT ON;
    IF DB_ID(N'aDBA_restore_test') IS NULL RETURN;
    IF NOT EXISTS (SELECT 1 FROM adba.restore_test
                   WHERE sql_instance = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName')) AND outcome = N'running')
        THROW 50019, 'test_restore: aDBA did not create the database aDBA_restore_test; it was left alone', 1;

    -- A restore that failed part-way leaves the copy RESTORING, which has no user access mode to set.
    IF CONVERT(NVARCHAR (60), DATABASEPROPERTYEX(N'aDBA_restore_test', 'Status')) = N'ONLINE'
        EXEC (N'ALTER DATABASE [aDBA_restore_test] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;');
    EXEC (N'DROP DATABASE [aDBA_restore_test];');
END;
GO
