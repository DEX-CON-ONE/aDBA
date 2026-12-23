USE [aDBA]
GO

IF EXISTS (SELECT 1 FROM sys.objects WHERE name = 'sp_aDBA_Setup_DataArchive')
BEGIN
	DROP PROCEDURE sp_aDBA_Setup_DataArchive
END
GO

CREATE PROCEDURE sp_aDBA_Setup_DataArchive
    @TargetDbName NVARCHAR(255),
	@TargetDbSchema NVARCHAR(255),
    @TargetTableName NVARCHAR(255),
    @ArchiveDbName NVARCHAR(255),
    @ArchiveTableName NVARCHAR(255),
    @TargetTableDateColumn NVARCHAR(255),
    @ArchiveThreshold INT,
    @ArchiveCriteria NVARCHAR(MAX) = NULL
AS
BEGIN
    /*
    ******************************************************************
    * Procedure Name: sp_aDBA_Setup_DataArchive
	* Author: Gareth Huggins (SQLOPTIMISE.com)
    * Created Date: 31/05/2024
    * Version: 1.0
    * Description: This stored procedure ensures the configuration table
    *              exists and inserts details for the specified table
    *              into the configuration table for archival purposes.
    * 
    * Parameters:
    *   @TargetDbName: Database that contains the table to be archived, NOT NULL
	*	@TargetDbSchema: Schema name of table to be archived, NOT NULL
    *   @TargetTableName: Table to be archived, NOT NULL
    *   @ArchiveDbName: Database to store archive data, NOT NULL
    *   @ArchiveTableName: Table data is archived to, NOT NULL
    *   @TargetTableDateColumn: The column used to filter old records to be archived, NOT NULL
    *   @ArchiveThreshold: Integer of the number of years of data to be archived, NOT NULL
    *   @ArchiveCriteria: Any additional criteria to be added to the filter, NULL
    * 
    * Usage: 
    *   EXEC sp_aDBA_Setup_DataArchive
    *       @TargetDbName = 'aDBA',
	*		@TargetDbSchema = 'dbo',
    *       @TargetTableName = 'CommandLog',
    *       @ArchiveDbName = 'ARCHIVE',
    *       @ArchiveTableName = 'CommandLog_Archive',
    *       @TargetTableDateColumn = 'EndTime',
    *       @ArchiveThreshold = 0,
    *       @ArchiveCriteria = 'DatabaseName = ''aDBA''';
    ******************************************************************
    */

    SET NOCOUNT ON;

    -- Ensure the configuration table exists
    IF NOT EXISTS (SELECT * FROM sys.tables WHERE name = 'aDBA_DataArchive_Config' AND schema_id = SCHEMA_ID('dbo'))
    BEGIN
        CREATE TABLE aDBA.dbo.aDBA_DataArchive_Config (
            TargetDbName NVARCHAR(255) NOT NULL,
			TargetDbSchema NVARCHAR(50) NOT NULL,
            TargetTableName NVARCHAR(255) NOT NULL,
            ArchiveDbName NVARCHAR(255) NOT NULL,
            ArchiveTableName NVARCHAR(255) NOT NULL,
            TargetTableDateColumn NVARCHAR(255) NOT NULL,
            ArchiveThreshold INT NOT NULL,
            ArchiveCriteria NVARCHAR(MAX) NULL
        );
    END

    -- Insert the details into the configuration table
    INSERT INTO aDBA.dbo.aDBA_DataArchive_Config (
        TargetDbName,
		TargetDbSchema,
        TargetTableName,
        ArchiveDbName,
        ArchiveTableName,
        TargetTableDateColumn,
        ArchiveThreshold,
        ArchiveCriteria
    )
    VALUES (
        @TargetDbName,
		@TargetDbSchema,
        @TargetTableName,
        @ArchiveDbName,
        @ArchiveTableName,
        @TargetTableDateColumn,
        @ArchiveThreshold,
        @ArchiveCriteria
    );

    PRINT 'Configuration details for ' + @TargetDbName + '.' + @TargetDbSchema + '.' + @TargetTableName + ' have been successfully added to the sp_aDBA_Setup_DataArchive table.';
END
GO
