USE [aDBA]
GO

IF EXISTS (
		SELECT 1
		FROM sys.objects
		WHERE name = 'sp_aDBA_DataArchive'
		)
BEGIN
	DROP PROCEDURE sp_aDBA_DataArchive
END
GO

CREATE PROCEDURE sp_aDBA_DataArchive @BatchSize INT = 100000, @SchemaName VARCHAR(50) = 'dbo'
AS
/*
    ******************************************************************
    * Procedure Name: sp_aDBA_DataArchive
	* Author: Gareth Huggins (SQLOPTIMISE.com)
    * Created Date: 31/05/2024
    * Version: 1.1
	*		1.0 - 31/05/24 - Procedure Created
	*		1.1 - 31/05/24 - Changed Config table name (aDBA_DataArchive_Config)
    * Description: This stored procedure iterates through a configuration
    *              table to archive data from specified tables to their 
    *              corresponding archive tables based on given criteria.
    *              It processes data in batches, ensures data integrity
    *              through transactions, logs each operation's outcome,
    *              and handles errors gracefully.
    * 
    * Configuration Table Schema (aDBA.dbo.aDBA_DataArchive_Config):
    *   - TargetDbName: Database that contains the table to be archived, NOT NULL
    *   - TargetTableName: Table to be archived, NOT NULL
    *   - ArchiveDbName: Database to store archive data, NOT NULL
    *   - ArchiveTableName: Table data is archived to, NOT NULL
    *   - TableDateColumn: The column used to filter old records to be archived, NOT NULL
    *   - ArchiveThreshold: Integer of the number of years of data to be archived, NULL
    *   - ArchiveCriteria: Any additional criteria to be added to the filter, NULL
    * 
    * Parameters:
    *   @BatchSize: The number of rows to process in each batch, default is 100,000.
	*	@SchemaName: Specify the schema name if not dbo, default is dbo
    * 
    * Log Table Schema (ManagementDb.dbo.ArchiveLog):
    *   - LogID: INT IDENTITY(1,1) PRIMARY KEY
    *   - ArchiveDate: DATETIME DEFAULT GETDATE()
    *   - TargetDbName: NVARCHAR(255)
    *   - TargetTableName: NVARCHAR(255)
    *   - ArchiveDbName: NVARCHAR(255)
    *   - ArchiveTableName: NVARCHAR(255)
    *   - Status: NVARCHAR(50)
    *   - Message: NVARCHAR(MAX)
    * 
    * Usage: 
    *   1. Ensure the configuration table 'aDBA_DataArchive_Config' is populated with
    *      the necessary information.
    *   2. Execute this procedure to archive data based on the specified criteria.
    *   3. Review the log table 'aDBA_DataArchive_Log' for details on the operation's outcome.
    * 
    * Example:
    *   EXEC sp_aDBA_DataArchive @BatchSize = 50000, @SchemaName = 'Test';
    * 
    * Notes:
    *   - This procedure is designed to handle large data volumes efficiently.
    *   - Modify the configuration table and batch size as needed for your environment.
    ******************************************************************
    */
BEGIN
	SET NOCOUNT ON;

	DECLARE @TargetDbName NVARCHAR(255)
	DECLARE @TargetTableName NVARCHAR(255)
	DECLARE @ArchiveDbName NVARCHAR(255)
	DECLARE @ArchiveTableName NVARCHAR(255)
	DECLARE @TableDateColumn NVARCHAR(255)
	DECLARE @ArchiveThreshold INT
	DECLARE @ArchiveCriteria NVARCHAR(MAX)
	DECLARE @SQL NVARCHAR(MAX)
	DECLARE @RowCount INT
	DECLARE @ErrorMessage NVARCHAR(MAX)
	DECLARE @LogMessage NVARCHAR(MAX)
	DECLARE @ErrorNumber INT = 50000
    DECLARE @ErrorSeverity INT = 16
    DECLARE @ErrorState INT = 1

	-- Ensure the log table exists
	IF NOT EXISTS (
			SELECT *
			FROM sys.tables
			WHERE name = 'aDBA_DataArchive_Log'
				AND schema_id = SCHEMA_ID('dbo')
			)
	BEGIN
		CREATE TABLE aDBA.dbo.aDBA_DataArchive_Log (
			[LogID] INT IDENTITY(1, 1) PRIMARY KEY
			,[ArchiveDate] DATETIME DEFAULT GETDATE()
			,[TargetDbName] NVARCHAR(255)
			,[TargetTableName] NVARCHAR(255)
			,[ArchiveDbName] NVARCHAR(255)
			,[ArchiveTableName] NVARCHAR(255)
			,[Status] NVARCHAR(50)
			,[Message] NVARCHAR(MAX)
			);
	END

	-- Cursor to loop through each row in the configuration table
	DECLARE ArchiveCursor CURSOR
	FOR
	SELECT TargetDbName
		,TargetTableName
		,ArchiveDbName
		,ArchiveTableName
		,TargetTableDateColumn
		,ArchiveThreshold
		,ArchiveCriteria
	FROM aDBA.dbo.aDBA_DataArchive_Config

	OPEN ArchiveCursor

	FETCH NEXT
	FROM ArchiveCursor
	INTO @TargetDbName
		,@TargetTableName
		,@ArchiveDbName
		,@ArchiveTableName
		,@TableDateColumn
		,@ArchiveThreshold
		,@ArchiveCriteria

	WHILE @@FETCH_STATUS = 0
	BEGIN
		BEGIN TRY
			SET @RowCount = 1

			WHILE @RowCount > 0
			BEGIN
				BEGIN TRANSACTION

				-- Construct the dynamic SQL query to move records
				SET @SQL = '
                INSERT INTO ' + QUOTENAME(@ArchiveDbName) + '..' + QUOTENAME(@ArchiveTableName) + '
                SELECT TOP ' + CAST(@BatchSize AS NVARCHAR) + ' *
                FROM ' + QUOTENAME(@TargetDbName) + '.' + QUOTENAME(@SchemaName) + '.' + QUOTENAME(@TargetTableName) + '
                WHERE ' + QUOTENAME(@TableDateColumn) + ' < DATEADD(YEAR, -' + CAST(@ArchiveThreshold AS NVARCHAR) + ', GETDATE())'

				IF @ArchiveCriteria IS NOT NULL
				BEGIN
					SET @SQL = @SQL + ' AND ' + @ArchiveCriteria
				END

				-- Execute the insert query
				EXEC sp_executesql @SQL

				-- Get the number of rows affected
				SET @RowCount = @@ROWCOUNT

				-- If rows were inserted, delete them from the source table
				IF @RowCount > 0
				BEGIN
					SET @SQL = '
                    DELETE TOP (' + CAST(@BatchSize AS NVARCHAR(10)) + ')
                    FROM ' + QUOTENAME(@TargetDbName) + '.' + QUOTENAME(@SchemaName) + '.' + QUOTENAME(@TargetTableName) + '
                    WHERE ' + QUOTENAME(@TableDateColumn) + ' < DATEADD(YEAR, -' + CAST(@ArchiveThreshold AS NVARCHAR) + ', GETDATE())'

					IF @ArchiveCriteria IS NOT NULL
					BEGIN
						SET @SQL = @SQL + ' AND ' + @ArchiveCriteria
					END

					EXEC sp_executesql @SQL
				END

				COMMIT TRANSACTION
			END

			-- Log success
			SET @LogMessage = 'Successfully archived data for ' + @TargetDbName + '.' + @SchemaName + '.' + @TargetTableName + ' to ' + @ArchiveDbName + '.' + @ArchiveTableName

			INSERT INTO aDBA.dbo.aDBA_DataArchive_Log (
				[TargetDbName]
				,[TargetTableName]
				,[ArchiveDbName]
				,[ArchiveTableName]
				,[Status]
				,[Message]
				)
			VALUES (
				@TargetDbName
				,@TargetTableName
				,@ArchiveDbName
				,@ArchiveTableName
				,'Success'
				,@LogMessage
				)
		END TRY

		BEGIN CATCH
			-- Log failure
			ROLLBACK TRANSACTION

			SET @ErrorMessage = ERROR_MESSAGE()
			SET @LogMessage = 'Failed to archive data for ' + @TargetDbName + '.' + @SchemaName + '.' + @TargetTableName + ': ' + @ErrorMessage

			INSERT INTO aDBA.dbo.aDBA_DataArchive_Log (
				[TargetDbName]
				,[TargetTableName]
				,[ArchiveDbName]
				,[ArchiveTableName]
				,[Status]
				,[Message]
				)
			VALUES (
				@TargetDbName
				,@TargetTableName
				,@ArchiveDbName
				,@ArchiveTableName
				,'Failed'
				,@LogMessage
				)

			 -- Re-throw the error to stop the procedure execution
            RAISERROR(@ErrorMessage, @ErrorSeverity, @ErrorState); 
		END CATCH

		FETCH NEXT
		FROM ArchiveCursor
		INTO @TargetDbName
			,@TargetTableName
			,@ArchiveDbName
			,@ArchiveTableName
			,@TableDateColumn
			,@ArchiveThreshold
			,@ArchiveCriteria
	END
	CLOSE ArchiveCursor
	DEALLOCATE ArchiveCursor
END
GO