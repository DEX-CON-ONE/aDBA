USE [msdb]
GO

DECLARE @JobSvrEnv varchar(4) = 'DEV' --If set to DEV, longer capture windows will be configured for metric collection: MORE DATA = LONG RUNTIME

BEGIN TRANSACTION
DECLARE @ReturnCode INT

SELECT @ReturnCode = 0
IF NOT EXISTS (SELECT name FROM msdb.dbo.syscategories WHERE name=N'Data Collector' AND category_class=1)
BEGIN
EXEC @ReturnCode = msdb.dbo.sp_add_category @class=N'JOB', @type=N'LOCAL', @name=N'Data Collector'
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
END

IF EXISTS (SELECT 1 FROM msdb..sysjobs WHERE name = N'aDBA - HealthCheck')
BEGIN
EXEC msdb..sp_delete_jobschedule @job_name = N'aDBA - HealthCheck', @name = N'HealthCheck - Hourly'
EXEC msdb..sp_delete_job @job_name = N'aDBA - HealthCheck';
END

-- Create job
EXEC @ReturnCode =  msdb.dbo.sp_add_job @job_name=N'aDBA - HealthCheck', 
		@enabled=1, 
		@notify_level_eventlog=0, 
		@notify_level_email=2, 
		@notify_level_netsend=0, 
		@notify_level_page=0, 
		@delete_level=0, 
		@description=N'Runs sp_Blitz procedures outputted to the aDBA for collection of configuration and diagnostic information about this instance to aDBA', 
		@category_name=N'Data Collector', 
		@owner_login_name=N'sa', 
		@notify_email_operator_name=N'aDBA Operator'
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

-- Add job step: Run spBlitzFirst (Hourly)
DECLARE @BlitzFirstCapture nvarchar(3)
IF (@JobSvrEnv = 'LIVE')
BEGIN
	SET @BlitzFirstCapture = N'30'
END
ELSE
BEGIN
	SET @BlitzFirstCapture = N'300'
END
DECLARE @BlitzFirstStepCommand nvarchar(max) = N'EXEC aDBA..sp_BlitzFirst
	@OutputDatabaseName = ''aDBA'',
	@OutputSchemaName = ''dbo'',
	@OutputTableName = ''HealthCheck'',
	@OutputTableNameFileStats = ''HealthCheck_FileStats'',
	@OutputTableNamePerfMonStats = ''HealthCheck_PerfMon'',
	@OutputTableNameWaitStats = ''HealthCheck_WaitStats'',
	@OutputTableNameBlitzWho = ''HealthCheck_Sessions'',
	@CheckProcedureCache = 0,
	@OutputTableRetentionDays = 7,
	@Seconds = '+@BlitzFirstCapture
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_name=N'aDBA - HealthCheck', @step_name=N'Run spBlitzFirst (Hourly)', 
		@step_id=1, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=3, 
		@on_fail_step_id=0, 
		@retry_attempts=3, 
		@retry_interval=1, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=@BlitzFirstStepCommand, 
		@database_name=N'aDBA', 
		@output_file_name=N'C:\Program Files\Microsoft SQL Server\MSSQL12.MSSQLSERVER\MSSQL\Log\$(ESCAPE_SQUOTE(JOBNAME))_$(ESCAPE_SQUOTE(STEPID))_$(ESCAPE_SQUOTE(DATE))_$(ESCAPE_SQUOTE(TIME)).txt', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

-- Add job step: Run sp_Blitz (Daily)
DECLARE @BlitzStepCommand nvarchar(max) = N'DECLARE @TargetRunHour varchar(2) = 11

IF DATEPART(HOUR,GETDATE()) = CAST(@TargetRunHour AS int)
BEGIN
EXEC sp_Blitz 
	@CheckUserDatabaseObjects = 1,
	@CheckServerInfo = 1,
	@SkipChecksServer = '''+@@SERVERNAME+''',
	@SkipChecksDatabase = ''aDBA'',
	@SkipChecksSchema = ''dbo'',
	@SkipChecksTable = ''BlitzExclusions'',
	@SummaryMode = 1,
	@OutputDatabaseName = ''aDBA'',
	@OutputSchemaName = ''dbo'',
	@OutputTableName = ''HealthCheck_Detailed''
END
ELSE
BEGIN
PRINT ''This step is only meant to run once a day, where hour = ''+@TargetRunHour
END'
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_name=N'aDBA - HealthCheck', @step_name=N'Run sp_Blitz (Daily)', 
		@step_id=2, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=3, 
		@on_fail_step_id=0, 
		@retry_attempts=3, 
		@retry_interval=1, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=@BlitzStepCommand, 
		@database_name=N'aDBA', 
		@output_file_name=N'C:\Program Files\Microsoft SQL Server\MSSQL12.MSSQLSERVER\MSSQL\Log\$(ESCAPE_SQUOTE(JOBNAME))_$(ESCAPE_SQUOTE(STEPID))_$(ESCAPE_SQUOTE(DATE))_$(ESCAPE_SQUOTE(TIME)).txt', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

-- Add job step: Run sp_BlitzIndex (Daily)
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_name=N'aDBA - HealthCheck', @step_name=N'Run sp_BlitzIndex (Daily)', 
		@step_id=3, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=3, 
		@on_fail_step_id=0, 
		@retry_attempts=3, 
		@retry_interval=1, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'DECLARE @TargetRunHour varchar(2) = 11

IF DATEPART(HOUR,GETDATE()) = CAST(@TargetRunHour AS int)
BEGIN
EXEC sp_BlitzIndex 
	@GetAllDatabases = 1, 
	@IgnoreDatabases = ''aDBA'', 
	@filter = 2, 
	@OutputDatabaseName = ''aDBA'', 
	@OutputSchemaName = ''dbo'', 
	@OutputTableName = ''HealthCheck_Index''
END
ELSE
BEGIN
PRINT ''This step is only meant to run once a day, where hour = ''+@TargetRunHour
END', 
		@database_name=N'aDBA', 
		@output_file_name=N'C:\Program Files\Microsoft SQL Server\MSSQL12.MSSQLSERVER\MSSQL\Log\$(ESCAPE_SQUOTE(JOBNAME))_$(ESCAPE_SQUOTE(STEPID))_$(ESCAPE_SQUOTE(DATE))_$(ESCAPE_SQUOTE(TIME)).txt', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

-- Add job step: Run sp_BlitzCache (Daily)
DECLARE @BlitzCacheCapture nvarchar(2) 
IF (@JobSvrEnv = 'LIVE')
BEGIN
	SET @BlitzCacheCapture = N'1'
END
ELSE
BEGIN
	SET @BlitzCacheCapture = N'5'
END
DECLARE @BlitzCacheStepCommand nvarchar(max) = N'DECLARE @TargetRunHour varchar(2) = 11

IF DATEPART(HOUR,GETDATE()) = CAST(@TargetRunHour AS int)
BEGIN
EXEC sp_BlitzCache 
	@IgnoreSystemDBs = 1,
	@MinimumExecutionCount = 1,
	@MinutesBack = '+@BlitzCacheCapture+',
	@SortOrder = ''Duration'',
	@OutputDatabaseName = ''aDBA'', 
	@OutputSchemaName = ''dbo'', 
	@OutputTableName = ''HealthCheck_Cache''
END
ELSE
BEGIN
PRINT ''This step is only meant to run once a day, where hour = ''+@TargetRunHour
END'
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_name=N'aDBA - HealthCheck', @step_name=N'Run sp_BlitzCache (Daily)', 
		@step_id=4, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=3, 
		@on_fail_step_id=0, 
		@retry_attempts=3, 
		@retry_interval=1, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=@BlitzCacheStepCommand, 
		@database_name=N'aDBA', 
		@output_file_name=N'C:\Program Files\Microsoft SQL Server\MSSQL12.MSSQLSERVER\MSSQL\Log\$(ESCAPE_SQUOTE(JOBNAME))_$(ESCAPE_SQUOTE(STEPID))_$(ESCAPE_SQUOTE(DATE))_$(ESCAPE_SQUOTE(TIME)).txt', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

-- Add job step: Health Check Cleanup
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_name=N'aDBA - HealthCheck', @step_name=N'HealthCheck Cleanup', 
		@step_id=5, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=3, 
		@on_fail_step_id=0, 
		@retry_attempts=3, 
		@retry_interval=1, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'-- Delete Blitz history from HealthCheck_Detailed
IF EXISTS (SELECT 1 FROM sys.tables WHERE name = ''HealthCheck_Detailed'')
BEGIN
DELETE FROM [aDBA].[dbo].[HealthCheck_Detailed]
WHERE CheckDate < GETDATE()-180
END

-- Delete BlitzIndex history from HealthCheck_Index
IF EXISTS (SELECT 1 FROM sys.tables WHERE name = ''HealthCheck_Index'')
BEGIN
DELETE FROM [aDBA].[dbo].[HealthCheck_Index]
WHERE run_datetime < GETDATE()-180
END

-- Delete BlitzCache history from HealthCheck_Cache
IF EXISTS (SELECT 1 FROM sys.tables WHERE name = ''HealthCheck_Cache'')
BEGIN
DELETE FROM [aDBA].[dbo].[HealthCheck_Cache]
WHERE CheckDate < GETDATE()-180
END', 
		@database_name=N'aDBA', 
		@output_file_name=N'C:\Program Files\Microsoft SQL Server\MSSQL12.MSSQLSERVER\MSSQL\Log\$(ESCAPE_SQUOTE(JOBNAME))_$(ESCAPE_SQUOTE(STEPID))_$(ESCAPE_SQUOTE(DATE))_$(ESCAPE_SQUOTE(TIME)).txt', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

-- Add job step: Step Run Verify
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_name=N'aDBA - HealthCheck', @step_name=N'Step Run Verify', 
		@step_id=6, 
		@cmdexec_success_code=0, 
		@on_success_action=1, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'set quoted_identifier on;
declare @errorMsg nvarchar(max);

select
    @errorMsg= ''The following steps failed, please investigate:'' + LEFT(o.list, LEN(o.list)-1)
from (
    select
        [text()] = step_name + '',''
    FROM msdb.dbo.sysjobhistory jh
    join msdb.dbo.sysjobactivity ja on
        jh.job_id=ja.job_id
    where
        run_status=0 --step failed
        and step_id != 0
        and jh.job_id = CONVERT(uniqueidentifier, $(ESCAPE_NONE(JOBID)))
        and --this block ensures that we just pull information from the most recent job run
        (
            -- The start time of the step, converted to datetime
            CONVERT (DATETIME, RTRIM(run_date))
            + ( run_time * 9
                + run_time % 10000 * 6
                + run_time % 100 * 10
            ) / 216e4
            >= ja.start_execution_date -- the time the job last started
        )
    order by instance_id
    FOR XML PATH ('''')
) o (list)

if @errorMsg is null
    print '' Everything looks good...''
else
begin
    raiserror (@errorMsg, 16, 1)
end', 
		@database_name=N'msdb', 
		@output_file_name=N'C:\Program Files\Microsoft SQL Server\MSSQL12.MSSQLSERVER\MSSQL\Log\$(ESCAPE_SQUOTE(JOBNAME))_$(ESCAPE_SQUOTE(STEPID))_$(ESCAPE_SQUOTE(DATE))_$(ESCAPE_SQUOTE(TIME)).txt', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

-- Set Start Step
EXEC @ReturnCode = msdb.dbo.sp_update_job @job_name=N'aDBA - HealthCheck', @start_step_id = 1
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

-- Set Job Server
EXEC @ReturnCode = msdb.dbo.sp_add_jobserver @job_name=N'aDBA - HealthCheck', @server_name = @@SERVERNAME
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

-- Add schedule: HealthCheck Schedule - Hourly
EXEC @ReturnCode = msdb.dbo.sp_add_jobschedule @job_name=N'aDBA - HealthCheck', @name=N'HealthCheck - Hourly', 
		@enabled=1, 
		@freq_type=4, 
		@freq_interval=1, 
		@freq_subday_type=8, 
		@freq_subday_interval=1, 
		@freq_relative_interval=0, 
		@freq_recurrence_factor=0, 
		@active_start_date=20240523, 
		@active_end_date=99991231, 
		@active_start_time=500, 
		@active_end_time=459
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

-- Attach Schedule to Job
EXEC @ReturnCode = msdb.dbo.sp_attach_schedule @job_name=N'aDBA - HealthCheck',@schedule_name=N'HealthCheck - Hourly'
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
COMMIT TRANSACTION
GOTO EndSave
QuitWithRollback:
    IF (@@TRANCOUNT > 0) ROLLBACK TRANSACTION
EndSave:
GO