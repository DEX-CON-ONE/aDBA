/*
  Seed.SqlwatchConfig.sql — vendored SQLWATCH RUNTIME config seed.

  WHY THIS EXISTS
  ---------------
  The model carries the SQLWATCH OBJECTS (dbo.sqlwatch_*) but NOT
  the runtime reference data SQLWATCH ships in its own post-deployment scripts. Without
  it the engine cannot run: dbo.usp_sqlwatch_internal_process_checks -> _insert_header
  INSERTs a row into dbo.sqlwatch_logger_snapshot_header which has an enforced
  FK (fk_sqlwatch_logger_snapshot_header_type_id) onto dbo.sqlwatch_config_snapshot_type.
  An empty snapshot-type table => "INSERT statement conflicted with FOREIGN KEY
  constraint" and the whole check sweep fails before it writes a snapshot.

  WHAT IT SEEDS (the curated subset the KEPT engine/collectors/retention actually use)
  -----------------------------------------------------------------------------------
    1. dbo.sqlwatch_config_snapshot_type        — REQUIRED. The FK target. Every kept
       collector + process_checks(=18) + process_reports(=20) + retention reference an id
       here. Ported VERBATIM from SQLWATCH (ids/descs/retention_days unchanged) so FKs
       resolve and retention day-counts match upstream.
    2. dbo.sqlwatch_config                       — REQUIRED. ufn_sqlwatch_get_config_value
       reads these; process_checks (ids 8,12) and usp_sqlwatch_internal_retention
       (ids 1,3,4) NULL-out without them, breaking error handling + retention.
    3. dbo.sqlwatch_config_performance_counters  — the performance collector INNER JOINs
       this; empty => the kept performance logger collects nothing.
    4. exclusion defaults (exclude_database / include_index_histogram / exclude_wait_stats
       / exclude_procedure / exclude_xes_long_query) — keep the kept collectors quiet and
       correct (skip system DBs, noise wait types, Agent/DatabaseMail long-query churn).
       These are non-fatal but ship with SQLWATCH and the curated collectors expect them.

  WHAT IT DOES NOT SEED (dropped features — out of scope per the curated subset)
  -----------------------------------------------------------------------------------
    No central-repository, dashboard, report-style/report/action, Azure-Monitor or
    XES-start seeding. Those features were dropped from the aDBA subset; seeding their
    config would be dead data. (aDBA's own check/action/report content is seeded by the
    adba.* seeds that run AFTER this fragment.)

  IDEMPOTENCY / OPERATOR SAFETY (ADR-009)
  -----------------------------------------------------------------------------------
  Runs on EVERY publish. Every block is INSERT-if-not-matched (MERGE / NOT EXISTS): it
  fills in any missing default row but NEVER overwrites a value an operator has edited
  (e.g. a tuned retention_days or a toggled config_value). snapshot_type is the one
  exception: it reconciles the human-readable *description* on drift (cosmetic only),
  exactly as SQLWATCH's own seed does, while leaving retention_days/collect alone.

  ORDER MATTERS: snapshot_type MUST seed before the exclusion tables — they FK to it
  (ON DELETE CASCADE). This fragment is also wired into Script.PostDeployment.sql BEFORE
  the adba seeds that depend on a runnable engine (before Seed.CheckCatalog).
*/

SET NOCOUNT ON;
GO

-------------------------------------------------------------------------------
-- 1. dbo.sqlwatch_config_snapshot_type  (THE FK TARGET — ported verbatim)
--    Source: SqlWatch.Monitor/.../Reference-Data/Script.PostDeployment-LoadConfig-SnapshotTypes.sql
-------------------------------------------------------------------------------
;merge [dbo].[sqlwatch_config_snapshot_type] as target
using (
    /* performance data logger */
    select [snapshot_type_id] = 1, [snapshot_type_desc] = 'Performance', [snapshot_retention_days] = 8
    union  /* size data logger */
    select 2, 'Disk Utilisation Database', 365
    union  /* indexes */
    select 3, 'Missing indexes', 32
    union  /* XES Waits */
    select 6, 'XES Waits', 32
    union  /* XES SQLWATCH Long queries */
    select 7, 'XES Long Queries', 8
    union  /* Query data for XES Waits */
    select 8, 'XES Wait Queries (NOT USED)', 8
    union  /* XES SQLWATCH Blockers */
    select 9, 'XES Blockers', 32
    union  /* XES diagnostics */
    select 10, 'XES Query Processing', 32
    union  /* whoisactive */
    select 11, 'WhoIsActive', 3
    union  /* index usage */
    select 14, 'Index Stats', 7
    union  /* index histogram */
    select 15, 'Index Histogram', -1
    union  /* agent history */
    select 16, 'Agent History', 30
    union  /* Os volume utilisation */
    select 17, 'Disk Utilisation OS', 365
    union  /* Checks History (process_checks) */
    select 18, 'Checks', 8
    union  /* Actions History */
    select 19, 'Actions', 2
    union  /* Reports History (process_reports) */
    select 20, 'Reports', 2
    union  /* Error Logging */
    select 21, 'N/A', 7
    union  /* Table Size */
    select 22, 'Disk Utilisation Table', 30
    union  /* Errorlog */
    select 25, 'ERRORLOG', 30
    union  /* System Configuration */
    select 26, 'System Configuration', 365
    union  /* Procedure Stats */
    select 27, 'Procedure Stats', 32
    union  /* Query Stats */
    select 28, 'Query Stats', 32
    union  /* AG */
    select 29, 'Availability Groups', 32
    union  /* Exec Requests */
    select 30, 'Exec Requests and Sessions', 2
    union  /* Query Problems */
    select 31, 'XES Query Problems', 2
) as source
on (source.[snapshot_type_id] = target.[snapshot_type_id])
when matched and source.[snapshot_type_desc] <> target.[snapshot_type_desc] then
    update set [snapshot_type_desc] = source.[snapshot_type_desc]
when not matched then
    insert ([snapshot_type_id],[snapshot_type_desc],[snapshot_retention_days])
    values (source.[snapshot_type_id],source.[snapshot_type_desc],source.[snapshot_retention_days]);
GO

-------------------------------------------------------------------------------
-- 2. dbo.sqlwatch_config  (retention/baseline/behaviour settings)
--    Source: Script.PostDeployment-LoadConfig-Global.sql (names kept EXACT — config_name
--    carries a UNIQUE index). NOT MATCHED only: never clobber an operator-edited value.
-------------------------------------------------------------------------------
declare @config table (config_id int, config_name varchar(255), config_value smallint);
insert into @config (config_id, config_name, config_value) values
     (1 ,'Application Log (app_log) retention days'           ,7)
    ,(2 ,'Last Seen Items (date_last_seen) retention days'    ,7)
    ,(3 ,'Action Queue Failed Items retention days'           ,30)
    ,(4 ,'Action Queue Success Items retention days'          ,7)
    ,(5 ,'Last Seen Items purge batch size'                   ,100)
    ,(6 ,'Logger Retention batch size'                        ,500)
    ,(7 ,'Logger Log Info messages'                           ,0)
    ,(8 ,'Error on NULL check value'                          ,0)
    ,(9 ,'Fail back to system_health session'                 ,0)
    ,(11,'Log flapping checks in the app_log'                 ,0)
    ,(12,'Re-run CHECK_ERROR frequency minutes'               ,60)
    ,(13,'Use Broker Activation'                              ,0)
    ,(14,'Index Usage Age Hours'                              ,24)
    ,(15,'Index Usage Batch Size'                             ,1000)
    ,(16,'Strict Baseline Checks'                             ,0)
    ,(17,'Baseline Check Threshold Deviation %'               ,20)
    ,(18,'Default Check Threshold Deviation %'                ,10)
    ,(19,'Expand Checks by SQL Instance'                      ,0)
    ,(21,'Use CLR to collect performance counters. This is experimental.' ,0)
    ,(22,'Collect Execution Plans'                            ,1)
    ,(23,'Store RAW XML Event Data'                           ,1);

merge dbo.sqlwatch_config as target
using @config as source
on target.config_id = source.config_id
when not matched then
    insert (config_id, config_name, config_value)
    values (source.config_id, source.config_name, source.config_value);
GO

-------------------------------------------------------------------------------
-- 3. dbo.sqlwatch_config_performance_counters  (the performance collector's allowlist)
--    Source: Script.PostDeployment-LoadConfig-PerformanceCounters.sql. Insert-if-missing
--    on the natural key (object_name, instance_name, counter_name).
-------------------------------------------------------------------------------
if object_id('tempdb..#sqlwatch_seed_perf_counters') is not null drop table #sqlwatch_seed_perf_counters;
create table #sqlwatch_seed_perf_counters (
    [object_name] nvarchar(128) not null,
    [instance_name] nvarchar(128) not null,
    [counter_name] nvarchar(128) not null,
    [base_counter_name] nvarchar(128) null,
    [collect] bit null,
    constraint tmp_pk_sqlwatch_seed_perf_counters primary key ([object_name],[instance_name],[counter_name])
);

insert into #sqlwatch_seed_perf_counters ([collect],[object_name],[counter_name],[instance_name],[base_counter_name])
values
     (0,'Access Methods','Forwarded Records/sec','',NULL)
    ,(1,'Access Methods','Full Scans/sec','',NULL)
    ,(1,'Access Methods','Page Splits/sec','',NULL)
    ,(1,'Access Methods','Pages Allocated/sec','',NULL)
    ,(0,'Access Methods','Table Lock Escalations/sec','',NULL)
    ,(1,'Access Methods','Index Searches/sec','',NULL)
    ,(1,'Access Methods','Page Deallocations/sec','',NULL)
    ,(1,'Access Methods','Page compression attempts/sec','',NULL)
    ,(1,'Access Methods','Pages compressed/sec','',NULL)
    ,(1,'Availability Replica','Bytes Received from Replica/sec','<* !_Total>',NULL)
    ,(1,'Availability Replica','Bytes Sent to Replica/sec','<* !_Total>',NULL)
    ,(1,'Buffer Manager','Buffer cache hit ratio','','Buffer cache hit ratio base ')
    ,(1,'Buffer Manager','Buffer cache hit ratio base','',NULL)
    ,(1,'Buffer Manager','Checkpoint pages/sec','',NULL)
    ,(1,'Buffer Manager','Lazy writes/sec','',NULL)
    ,(1,'Buffer Manager','Page reads/sec','',NULL)
    ,(1,'Buffer Manager','Readahead pages/sec','',NULL)
    ,(1,'Buffer Manager','Page lookups/sec','',NULL)
    ,(1,'Buffer Manager','Workfiles Created/sec','',NULL)
    ,(1,'Buffer Manager','Worktables Created/sec','',NULL)
    ,(1,'Buffer Manager','Free list stalls/sec','',NULL)
    ,(1,'Buffer Manager','Page writes/sec','',NULL)
    ,(0,'Buffer Manager','Background writer pages/sec','',NULL)
    ,(1,'Buffer Node','Page life expectancy','000',NULL)
    ,(1,'Database Replica','Log Bytes Received/sec','<* !_Total>',NULL)
    ,(1,'Database Replica','Log Send Queue','<* !_Total>',NULL)
    ,(1,'Database Replica','Redone Bytes/sec','<* !_Total>',NULL)
    ,(1,'Database Replica','Transaction Delay','<* !_Total>',NULL)
    ,(1,'Databases','Log Bytes Flushed/sec','_Total',NULL)
    ,(1,'Databases','Log Flushes/sec','_Total',NULL)
    ,(1,'Databases','Log Growths','_Total',NULL)
    ,(1,'Databases','Transactions/sec','<* !_Total>',NULL)
    ,(1,'Databases','Write Transactions/sec','_Total',NULL)
    ,(1,'Databases','Active Transactions','_Total',NULL)
    ,(1,'Databases','Log Truncations','_Total',NULL)
    ,(1,'Databases','Log Shrinks','_Total',NULL)
    ,(1,'General Statistics','Active Temp Tables','',NULL)
    ,(1,'General Statistics','Logins/sec','',NULL)
    ,(1,'General Statistics','Processes blocked','',NULL)
    ,(1,'General Statistics','User Connections','',NULL)
    ,(1,'General Statistics','Temp Tables Creation Rate','',NULL)
    ,(1,'Latches','Latch Waits/sec','',NULL)
    ,(1,'Locks','Average Wait Time (ms)','_Total','Average Wait Time Base ')
    ,(1,'Locks','Average Wait Time Base','_Total',NULL)
    ,(1,'Locks','Number of Deadlocks/sec','_Total',NULL)
    ,(1,'Locks','Lock Requests/sec','_Total',NULL)
    ,(1,'Locks','Lock Waits/sec','_Total',NULL)
    ,(1,'Locks','Lock Timeouts/sec','_Total',NULL)
    ,(1,'Memory Manager','Memory Grants Outstanding','',NULL)
    ,(1,'Memory Manager','Memory Grants Pending','',NULL)
    ,(1,'Memory Manager','SQL Cache Memory (KB)','',NULL)
    ,(1,'Memory Manager','Stolen Server Memory (KB)','',NULL)
    ,(1,'Memory Manager','Target Server Memory (KB)','',NULL)
    ,(1,'Memory Manager','Total Server Memory (KB)','',NULL)
    ,(1,'Memory Manager','Connection Memory (KB)','',NULL)
    ,(1,'Memory Manager','Lock Memory (KB)','',NULL)
    ,(1,'Memory Manager','Optimizer Memory (KB)','',NULL)
    ,(1,'Resource Pool Stats','CPU usage %','<* !_Total>','CPU usage % base ')
    ,(1,'Resource Pool Stats','CPU usage % base','<* !_Total>',NULL)
    ,(0,'SQL Errors','Errors/sec','_Total',NULL)
    ,(1,'SQL Errors','Errors/sec','DB Offline Errors',NULL)
    ,(1,'SQL Errors','Errors/sec','Kill Connection Errors',NULL)
    ,(1,'SQL Errors','Errors/sec','User Errors',NULL)
    ,(1,'SQL Statistics','Batch Requests/sec','',NULL)
    ,(1,'SQL Statistics','Failed Auto-Params/sec','',NULL)
    ,(0,'SQL Statistics','SQL Attention rate','',NULL)
    ,(1,'SQL Statistics','SQL Compilations/sec','',NULL)
    ,(1,'SQL Statistics','SQL Re-Compilations/sec','',NULL)
    ,(1,'SQL Statistics','Forced Parameterizations/sec','',NULL)
    ,(1,'SQL Statistics','Auto-Param Attempts/sec','',NULL)
    ,(1,'Transactions','Free Space in tempdb (KB)','',NULL)
    ,(1,'Wait Statistics','Log write waits','Average wait time (ms)',NULL)
    ,(1,'Wait Statistics','Network IO waits','Average wait time (ms)',NULL)
    ,(1,'Wait Statistics','Page IO latch waits','Average wait time (ms)',NULL)
    ,(1,'Wait Statistics','Page latch waits','Average wait time (ms)',NULL)
    ,(1,'Wait Statistics','Page IO latch waits','Cumulative wait time (ms) per second',NULL)
    ,(1,'Wait Statistics','Page latch waits','Cumulative wait time (ms) per second',NULL)
    ,(1,'Win32_PerfFormattedData_PerfOS_Processor','Processor Time %','SQL',NULL)
    ,(1,'Win32_PerfFormattedData_PerfOS_Processor','Idle Time %','SQL',NULL)
    ,(1,'Win32_PerfFormattedData_PerfOS_Processor','Processor Time %','System',NULL);

insert into [dbo].[sqlwatch_config_performance_counters] ([object_name],[instance_name],[counter_name],[base_counter_name],[collect])
select s.[object_name], s.[instance_name], s.[counter_name], s.[base_counter_name], s.[collect]
from #sqlwatch_seed_perf_counters s
left join [dbo].[sqlwatch_config_performance_counters] t
    on s.[object_name]   = t.[object_name]   collate database_default
   and s.[instance_name] = t.[instance_name] collate database_default
   and s.[counter_name]  = t.[counter_name]  collate database_default
where t.[counter_name] is null;

drop table #sqlwatch_seed_perf_counters;
GO

-------------------------------------------------------------------------------
-- 4a. dbo.sqlwatch_config_exclude_database  (FKs snapshot_type -> must run after step 1)
--     Source: Script.PostDeployment-LoadConfig-DefaultExclusions.sql
-------------------------------------------------------------------------------
;merge [dbo].[sqlwatch_config_exclude_database] as target
using (
    select [database_name_pattern] = '%ReportServer%', [snapshot_type_id] = 3
    union all select 'msdb',3
    union all select 'master',3
    union all select 'tempdb',14
    union all select 'tempdb',15
    union all select 'tempdb',22
    union all select 'model', 22
) as source
on target.[database_name_pattern] = source.[database_name_pattern]
and target.[snapshot_type_id] = source.[snapshot_type_id]
when not matched then
    insert ([database_name_pattern], [snapshot_type_id])
    values (source.[database_name_pattern], source.[snapshot_type_id]);
GO

-------------------------------------------------------------------------------
-- 4b. dbo.sqlwatch_config_include_index_histogram
-------------------------------------------------------------------------------
;merge [dbo].[sqlwatch_config_include_index_histogram] as target
using (
    select [object_name_pattern] = '%.dbo.table%', [index_name_pattern] = '%'
) as source
on target.[object_name_pattern] = source.[object_name_pattern]
and target.[index_name_pattern] = source.[index_name_pattern]
when not matched then
    insert ([object_name_pattern], [index_name_pattern])
    values (source.[object_name_pattern], source.[index_name_pattern]);
GO

-------------------------------------------------------------------------------
-- 4c. dbo.sqlwatch_config_exclude_xes_long_query  (Agent + DatabaseMail noise)
-------------------------------------------------------------------------------
;merge [dbo].[sqlwatch_config_exclude_xes_long_query] as target
using (
    select [statement] = null, [sql_text] = null, [username] = null,
           [client_hostname] = null, [client_app_name] = 'DatabaseMail%'
    union all
    select null, null, null, null, 'SQLAgent - TSQL JobStep%'
) as source
on isnull(source.[statement],'')        = isnull(target.[statement],'')
and isnull(source.[sql_text],'')        = isnull(target.[sql_text],'')
and isnull(source.[username],'')        = isnull(target.[username],'')
and isnull(source.[client_hostname],'') = isnull(target.[client_hostname],'')
and isnull(source.[client_app_name],'') = isnull(target.[client_app_name],'')
when not matched then
    insert ([statement], [sql_text], [username], [client_hostname], [client_app_name])
    values (source.[statement], source.[sql_text], source.[username], source.[client_hostname], source.[client_app_name]);
GO

-------------------------------------------------------------------------------
-- 4d. dbo.sqlwatch_config_exclude_wait_stats  (benign/idle wait types — Tiger + SQLskills lists)
--     Uses the vendored ufn_sqlwatch_split_string to parse the canonical CSVs verbatim.
-------------------------------------------------------------------------------
declare @waits_exclusion table ([wait_type] [nvarchar](60));

insert into @waits_exclusion ([wait_type])
select [value]
from ufn_sqlwatch_split_string ('RESOURCE_QUEUE,SQLTRACE_INCREMENTAL_FLUSH_SLEEP,
SP_SERVER_DIAGNOSTICS_SLEEP,SOSHOST_SLEEP,SP_PREEMPTIVE_SERVER_DIAGNOSTICS_SLEEP,QDS_PERSIST_TASK_MAIN_LOOP_SLEEP,
QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP,LOGMGR_QUEUE,CHECKPOINT_QUEUE,REQUEST_FOR_DEADLOCK_SEARCH,XE_TIMER_EVENT,
BROKER_TASK_STOP,CLR_MANUAL_EVENT,CLR_AUTO_EVENT,DISPATCHER_QUEUE_SEMAPHORE,FT_IFTS_SCHEDULER_IDLE_WAIT,BROKER_TO_FLUSH,
XE_DISPATCHER_WAIT,XE_DISPATCHER_JOIN,MSQL_XP,WAIT_FOR_RESULTS,CLR_SEMAPHORE,LAZYWRITER_SLEEP,SLEEP_TASK,
SLEEP_SYSTEMTASK,SQLTRACE_BUFFER_FLUSH,WAITFOR,BROKER_EVENTHANDLER,TRACEWRITE,FT_IFTSHC_MUTEX,BROKER_RECEIVE_WAITFOR,
ONDEMAND_TASK_QUEUE,DBMIRROR_EVENTS_QUEUE,DBMIRRORING_CMD,BROKER_TRANSMITTER,SQLTRACE_WAIT_ENTRIES,SLEEP_BPOOL_FLUSH,SQLTRACE_LOCK,
DIRTY_PAGE_POLL,HADR_FILESTREAM_IOMGR_IOCOMPLETION,
WAIT_XTP_OFFLINE_CKPT_NEW_LOG',DEFAULT)
union
select [value]
from ufn_sqlwatch_split_string ('BROKER_RECEIVE_WAITFOR,BROKER_TRANSMITTER,CHKPT, CXCONSUMER, EXECSYNC,FSAGENT,
KSOURCE_WAKEUP, MEMORY_ALLOCATION_EXT, ONDEMAND_TASK_QUEUE, PARALLEL_REDO_DRAIN_WORKER,PARALLEL_REDO_LOG_CACHE,
PARALLEL_REDO_TRAN_LIST, PARALLEL_REDO_WORKER_SYNC, PARALLEL_REDO_WORKER_WAIT_WORK,PREEMPTIVE_XE_GETTARGETSTATE,
PWAIT_ALL_COMPONENTS_INITIALIZED, PWAIT_DIRECTLOGCONSUMER_GETNEXT, QDS_ASYNC_QUEUE, QDS_SHUTDOWN_QUEUE,
REDO_THREAD_PENDING_WORK, RESOURCE_QUEUE, SERVER_IDLE_CHECK,SLEEP_DBSTARTUP,SLEEP_DCOMSTARTUP,
SLEEP_MASTERDBREADY,SLEEP_MASTERMDREADY, SLEEP_MASTERUPGRADED, SLEEP_MSDBSTARTUP, SLEEP_TEMPDBSTARTUP,
SNI_HTTP_ACCEPT, SOS_WORK_DISPATCHER, SQLTRACE_INCREMENTAL_FLUSH_SLEEP, SQLTRACE_WAIT_ENTRIES, WAITFOR_TASKSHUTDOWN,
WAIT_XTP_RECOVERY, WAIT_XTP_HOST_WAIT, WAIT_XTP_CKPT_CLOSE',DEFAULT);

merge dbo.sqlwatch_config_exclude_wait_stats as target
using (
    select distinct [wait_type] = rtrim(ltrim(replace(replace(s.[wait_type],char(10),''),char(13),'')))
    from @waits_exclusion s
) as source
on source.[wait_type] = target.[wait_type]
when not matched then
    insert ([wait_type]) values (source.[wait_type]);
GO

-------------------------------------------------------------------------------
-- 4e. dbo.sqlwatch_config_exclude_procedure  (skip system-db sp_ procedures — type 27)
-------------------------------------------------------------------------------
;merge [dbo].[sqlwatch_config_exclude_procedure] as target
using (
    select [database_name_pattern]='msdb',   [procedure_name_pattern]='dbo.sp[_]%', [snapshot_type_id] = 27
    union  select 'master', 'dbo.sp[_]%', 27
) as source
on source.[database_name_pattern] = target.[database_name_pattern]
and source.[procedure_name_pattern] = target.[procedure_name_pattern]
and source.[snapshot_type_id] = target.[snapshot_type_id]
when not matched then
    insert ([database_name_pattern], [procedure_name_pattern], [snapshot_type_id])
    values (source.[database_name_pattern], source.[procedure_name_pattern], source.[snapshot_type_id]);
GO
