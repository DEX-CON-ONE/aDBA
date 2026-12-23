USE [aDBA]
GO

/****** Object:  StoredProcedure [dbo].[aDBA_HealthCheck_IndexAuditor]    Script Date: 31/10/2024 20:04:12 ******/
SET ANSI_NULLS ON
GO

SET QUOTED_IDENTIFIER ON
GO


CREATE PROCEDURE [dbo].[aDBA_HealthCheck_IndexAuditor]
    @TargetDatabase NVARCHAR(128),
	@EmailRecipients NVARCHAR(256) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    -- Variables for email
    DECLARE @ProfileName VARCHAR(128) = 'aDBA-MailProfile';
    DECLARE @Body NVARCHAR(MAX) = '';
	DECLARE @Subject NVARCHAR(256) = 'aDBA Index Audit ['+CAST(CAST(GETDATE() AS DATE) AS NVARCHAR(10))+'] - Index Recommendations for ' + @TargetDatabase;

	-- Variables for logging
	DECLARE @RowCount INT;

	-- Set recipients to aDBA Operator if parameter NULL
	IF @EmailRecipients IS NULL 
	BEGIN
		SELECT @EmailRecipients = email_address
		FROM msdb.dbo.sysoperators
		WHERE name = 'aDBA Operator';
	END;

-- Cleanup temporary tables
    DROP TABLE IF EXISTS #UsageRecommendations;
    DROP TABLE IF EXISTS #DuplicateIndexes;
    DROP TABLE IF EXISTS #SingleIndexRecommendations;

    -- Step 1: Identify tables that have only 1 non-clustered index
    PRINT 'Step 1: Identifying tables with only one non-clustered index.';
    
    WITH SingleIndexTables AS (
        SELECT 
            database_name,
            schema_name,
            table_name,
            COUNT(*) AS IndexCount
        FROM [aDBA].[dbo].[aDBA_Log_IndexAudit]
        WHERE is_primary_key = 0 
          AND index_name NOT LIKE '%_FK'
          AND CAST(run_datetime AS DATE) = CAST((SELECT TOP 1 run_datetime FROM aDBA_Log_IndexAudit ORDER BY run_datetime DESC) AS DATE)
        GROUP BY database_name, schema_name, table_name
    )

    -- Convert SingleIndexRecommendations into a temporary table
    SELECT 
        i.database_name,
        i.schema_name,
        i.table_name,
        i.index_name,
        i.total_reads,
        i.user_updates,
        i.total_reserved_MB,
        i.index_usage_summary,
        s.IndexCount as CountOfTableNCIndexes
    INTO #SingleIndexRecommendations
    FROM [aDBA].[dbo].[aDBA_Log_IndexAudit] i
    JOIN SingleIndexTables s ON i.table_name = s.table_name
    WHERE i.is_primary_key = 0 
      AND i.index_name NOT LIKE '%_FK'
      AND i.total_reads = 0
      AND i.user_updates > 100
      AND CAST(run_datetime AS DATE) = CAST((SELECT TOP 1 run_datetime FROM aDBA_Log_IndexAudit ORDER BY run_datetime DESC) AS DATE);

    SET @RowCount = @@ROWCOUNT;
    PRINT 'Rows inserted into #SingleIndexRecommendations: ' + CAST(@RowCount AS NVARCHAR(10));

    -- Convert DuplicateIndexes into a temporary table
    PRINT 'Step 2: Identifying duplicate indexes.';
    
    SELECT 
        i1.database_name,
        i1.schema_name,
        i1.table_name,
        i1.index_name AS DuplicateIndex,
        i2.index_name AS ExistingIndex,
        i1.key_column_names_with_sort_order,
        i1.include_column_names AS DuplicateIncludeColumns,
        i2.include_column_names AS ExistingIncludeColumns,
        i1.total_reserved_MB AS DuplicateSize,
        i2.total_reserved_MB AS ExistingSize,
        i1.total_reads AS DuplicateReads,
        i2.total_reads AS ExistingReads,
        i1.index_usage_summary AS DuplicateUsageSummary,
        i2.index_usage_summary AS ExistingUsageSummary,
        i1.user_updates AS DuplicateUpdates,
        i2.user_updates AS ExistingUpdates,
        i1.Drop_Tsql AS DropDuplicateIndexTsql
    INTO #DuplicateIndexes
    FROM [aDBA].[dbo].[aDBA_Log_IndexAudit] i1
    JOIN [aDBA].[dbo].[aDBA_Log_IndexAudit] i2
        ON i1.table_name = i2.table_name
        AND i1.index_name <> i2.index_name
        AND i1.key_column_names_with_sort_order = i2.key_column_names_with_sort_order
        AND i1.include_column_names = i2.include_column_names
    WHERE i1.is_primary_key = 0
      AND i2.is_primary_key = 0
      AND i1.index_name NOT LIKE '%_FK'
      AND i2.index_name NOT LIKE '%_FK'
      AND CAST(i1.run_datetime AS DATE) = CAST((SELECT TOP 1 run_datetime FROM aDBA_Log_IndexAudit ORDER BY run_datetime DESC) AS DATE)
      AND CAST(i2.run_datetime AS DATE) = CAST((SELECT TOP 1 run_datetime FROM aDBA_Log_IndexAudit ORDER BY run_datetime DESC) AS DATE);

    SET @RowCount = @@ROWCOUNT;
    PRINT 'Rows inserted into #DuplicateIndexes: ' + CAST(@RowCount AS NVARCHAR(10));

    -- Last CTE: Usage Index Recommendations
    PRINT 'Step 3: Identifying usage-based recommendations.';
    
    SELECT 
        i.database_name,
        i.schema_name,
        i.table_name,
        i.index_name,
        i.Drop_Tsql,
        i.Create_Tsql,
        i.total_reads,
        i.user_updates,
        i.total_reserved_MB,
        i.index_usage_summary, 
        CASE 
            WHEN i.total_reads = 0 AND i.user_updates > 100 THEN 'High Write, No Read'
            WHEN i.user_updates > 10 * i.total_reads THEN 'High Update-to-Read Ratio'
        END AS Recommendation
    INTO #UsageRecommendations
    FROM [aDBA].[dbo].[aDBA_Log_IndexAudit] i
    LEFT JOIN #SingleIndexRecommendations s ON i.table_name = s.table_name
    WHERE s.CountOfTableNCIndexes > 1 -- Exclude tables with only 1 non-clustered index
      AND i.is_primary_key = 0
      AND i.index_name NOT LIKE '%_FK'
      AND (i.total_reads = 0 OR i.user_updates > 10 * i.total_reads)
      AND CAST(run_datetime AS DATE) = CAST((SELECT TOP 1 run_datetime FROM aDBA_Log_IndexAudit ORDER BY run_datetime DESC) AS DATE);

    SET @RowCount = @@ROWCOUNT;
    PRINT 'Rows inserted into #UsageRecommendations: ' + CAST(@RowCount AS NVARCHAR(10));

    -- Combine the results into the email body
    PRINT 'Step 4: Building email body.';
	SET @Body = @Body + '<h3>Usage-Based Index Recommendations (Ordered by Size and Activity)</h3>';
	SET @Body = @Body + '<p><strong>Usage-Based Index Recommendations:</strong><br>' +
					'These are indexes that are underused but are consuming space or causing overhead due to frequent updates. Focus on the "Recommendation" and "Usage Summary" columns to decide whether to drop these indexes.<br>' +
					'Before removing an index, ensure that it isnt critical for queries by reviewing the query execution plans and usage statistics.<br>' +
					'For more details on managing non-clustered indexes and deciding when to remove them, you can refer to: ' +
					'<a href="https://sqlperformance.com/2017/03/sql-indexes/performance-myths-clustered-vs-non-clustered">SQL Performance - Clustered vs Non-Clustered Indexes</a>.</p><br>';

    SET @Body = @Body + '<table border="1" cellpadding="5" cellspacing="0"><tr>' +
                        '<th>Database</th><th>Table</th><th>Index</th><th>Recommendation</th>' +
                        '<th>Usage Summary</th><th>Size (MB)</th><th>Drop Script</th></tr>';
    
    SET @Body = @Body + (
        SELECT '<tr>' +
               '<td>' + database_name + '</td>' +
               '<td>' + table_name + '</td>' +
               '<td>' + index_name + '</td>' +
               '<td>' + Recommendation + '</td>' +
               '<td>' + index_usage_summary + '</td>' +
               '<td>' + CAST(total_reserved_MB AS NVARCHAR(50)) + '</td>' +
               '<td>' + Drop_Tsql + '</td>' +
               '</tr>'
        FROM #UsageRecommendations
        ORDER BY total_reads ASC, user_updates DESC, total_reserved_MB DESC -- Order by priority
        FOR XML PATH(''), TYPE
    ).value('.', 'NVARCHAR(MAX)');
    
    SET @Body = @Body + '</table>';

    -- Adding Duplicate Index Recommendations
    SET @Body = @Body + '<h3>Duplicate Indexes (Ordered by Size)</h3>';
	SET @Body = @Body + '<p><strong>Duplicate Indexes:</strong><br>' +
						'This section highlights indexes that have the same key columns and are likely redundant. Redundant indexes increase overhead, particularly on write-heavy tables.<br>' +
						'Check if both indexes are serving similar purposes, and if so, consolidate or remove one of them.<br>' +
						'For more information on handling duplicate indexes, visit: '  +
						'<a href="https://www.sqlshack.com/designing-effective-sql-server-non-clustered-indexes/">SQL Shack - Designing effective SQL Server non-clustered indexes</a>.</p><br>';
    SET @Body = @Body + '<p>These indexes have the same key columns and included columns. Consider dropping the duplicate index listed in each row.</p><br>';
    SET @Body = @Body + '<table border="1" cellpadding="5" cellspacing="0"><tr>' +
                        '<th>Database</th><th>Table</th><th>Duplicate Index</th>' +
                        '<th>Existing Index</th><th>Duplicate Size (MB)</th>' +
                        '<th>Usage Summary (Duplicate)</th><th>Drop Script</th></tr>';
    
    SET @Body = @Body + (
        SELECT '<tr>' +
               '<td>' + database_name + '</td>' +
               '<td>' + table_name + '</td>' +
               '<td>' + DuplicateIndex + '</td>' +
               '<td>' + ExistingIndex + '</td>' +
               '<td>' + CAST(DuplicateSize AS NVARCHAR(50)) + '</td>' +
               '<td>' + DuplicateUsageSummary + '</td>' +
               '<td>' + DropDuplicateIndexTsql + '</td>' +
               '</tr>'
        FROM #DuplicateIndexes
        ORDER BY DuplicateSize DESC -- Order by size
        FOR XML PATH(''), TYPE
    ).value('.', 'NVARCHAR(MAX)');

    SET @Body = @Body + '</table>';

    -- Adding Single Index Table Guidance
	SET @Body = @Body + '<p><strong>Tables with Only One Non-Clustered Index:</strong><br>' +
						'If the table has only one non-clustered index, removing it can have a significant impact on query performance. However, if the index shows low or no read activity but high write activity, it may be worth considering for removal.<br>' +
						'When evaluating the only non-clustered index on a table for removal, it’s essential to consider if the index is small to disable the index instead of removing it. For guidance, see: ' +
						'<a href="https://www.brentozar.com/archive/2013/02/disabling-vs-dropping-indexes/">Brent Ozar - Disabling vs. Dropping Indexes</a>.</p>';
    SET @Body = @Body + '<table border="1" cellpadding="5" cellspacing="0"><tr>' +
                        '<th>Database</th><th>Table</th><th>Index</th>' +
                        '<th>Usage Summary</th><th>Size (MB)</th></tr>';
    
    SET @Body = @Body + (
        SELECT '<tr>' +
               '<td>' + database_name + '</td>' +
               '<td>' + table_name + '</td>' +
               '<td>' + index_name + '</td>' +
               '<td>' + index_usage_summary + '</td>' +
               '<td>' + CAST(total_reserved_MB AS NVARCHAR(50)) + '</td>' +
               '</tr>'
        FROM #SingleIndexRecommendations
        ORDER BY total_reserved_MB DESC -- Order by size for single index tables
        FOR XML PATH(''), TYPE
    ).value('.', 'NVARCHAR(MAX)');

    SET @Body = @Body + '</table>';

    -- Send the email
    PRINT 'Step 5: Sending email.';
    
    EXEC msdb.dbo.sp_send_dbmail
        @profile_name = @ProfileName, 
        @recipients = @EmailRecipients,
        @subject = @Subject,
        @body = @Body,
        @body_format = 'HTML';

    -- Cleanup temporary tables
    DROP TABLE IF EXISTS #UsageRecommendations;
    DROP TABLE IF EXISTS #DuplicateIndexes;
    DROP TABLE IF EXISTS #SingleIndexRecommendations;

    PRINT 'Email with index recommendations sent to DBA team.';
END;
GO


