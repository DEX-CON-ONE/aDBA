-- =============================================================================
-- adba.usp_metadata_refresh — keep the lists of monitored objects current.
-- =============================================================================
-- The per-database checks (D1 file space, J1 statistics, J2 fragmentation) are created by
-- usp_sqlwatch_internal_expand_checks from dbo.sqlwatch_meta_database, and several collectors
-- write nothing until their metadata exists. Upstream SQLWATCH runs these from Service Broker
-- activation. aDBA does not: with TRUSTWORTHY OFF an activated procedure has no server-level
-- permission, so checks and collectors fail there. An Agent job runs them instead.
--
-- Each step has its own TRY/CATCH, so one failing step does not stop the rest. The
-- procedure still fails at the end, so the Agent job shows red.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_metadata_refresh]
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @steps TABLE (id INT IDENTITY (1, 1) PRIMARY KEY, proc_name NVARCHAR (300) NOT NULL);
    INSERT INTO @steps (proc_name)
    VALUES (N'dbo.usp_sqlwatch_internal_add_database'),
           (N'dbo.usp_sqlwatch_internal_add_master_file'),
           (N'dbo.usp_sqlwatch_internal_add_table'),
           (N'dbo.usp_sqlwatch_internal_add_job'),
           (N'dbo.usp_sqlwatch_internal_add_performance_counter'),
           (N'dbo.usp_sqlwatch_internal_add_memory_clerk'),
           (N'dbo.usp_sqlwatch_internal_add_wait_type'),
           (N'dbo.usp_sqlwatch_internal_add_index'),
           (N'dbo.usp_sqlwatch_internal_add_procedure'),
           (N'dbo.usp_sqlwatch_internal_expand_checks');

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

    IF @failed <> N''
    BEGIN
        SET @failed = CONCAT(N'usp_metadata_refresh failed in:', @failed);
        THROW 50018, @failed, 1;
    END;
END;
GO
