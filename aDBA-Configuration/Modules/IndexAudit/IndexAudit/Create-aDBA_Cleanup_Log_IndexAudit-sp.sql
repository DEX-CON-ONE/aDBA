USE [aDBA]
GO

/****** Object:  StoredProcedure [dbo].[aDBA_Cleanup_Log_IndexAudit]    Script Date: 31/10/2024 20:02:03 ******/
SET ANSI_NULLS ON
GO

SET QUOTED_IDENTIFIER ON
GO


CREATE PROCEDURE [dbo].[aDBA_Cleanup_Log_IndexAudit]
	@CleanupDays INT = 30
AS
BEGIN
    SET NOCOUNT ON;

    -- Delete records older than 30 days to keep the audit table clean
    DELETE FROM [aDBA].[dbo].[aDBA_Log_IndexAudit]
    WHERE run_datetime < DATEADD(DAY, -@CleanupDays, GETDATE());

    PRINT 'Old index audit records older than 30 days have been cleaned up.';
END;

GO


