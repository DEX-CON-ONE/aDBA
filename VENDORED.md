# VENDORED — embedded SQLWATCH provenance, KEEP closure & diff log

> Living document. Records exactly what upstream code aDBA embeds, at which tag, and
> every deviation from it. Required by **ADR-001** as the traceability guardrail for the
> single-DACPAC embedding strategy. Companion drop ledger: **/DROP_LIST.md**.

## Upstream source

| Field | Value |
|---|---|
| Project | SQLWATCH |
| Upstream tag | **4.11.0.576** |
| Source tree | `SqlWatch.Monitor/Project.SqlWatch.Database/dbo/` |
| Embedding model | Curated subset vendored into the aDBA-owned SSDT/SDK project (`sql/aDBA.Database.sqlproj`), single `aDBA.dacpac`, single version. |
| Object naming | SQLWATCH `dbo.sqlwatch_*` names **preserved** (ADR-001 — engine stays upstream-traceable). |
| aDBA layer | All aDBA-owned objects in a separate `adba` schema. |

## Status: vendored 2026-06-27

The full KEEP closure is in `sql/dbo/` (organised by type: `Tables`,
`Procedures`, `Functions`, `Views`, `Types`, `Extended Events`, `Queues`, `Services`),
preserving the upstream `dbo.sqlwatch_*` names. `dotnet build sql/aDBA.Database.sqlproj -c Release`
is **green: 0 errors, 0 warnings**, producing `sql/bin/Release/aDBA.dacpac`.

**Vendored counts (source `.sql` files under `sql/dbo/`):** Tables 138 (62 table defs + their
PK/index/constraint files across the logger subdirs), Procedures 67, Functions 36, Views 46,
Types 5, Extended Events 5, Queues 1, Services 1. DACPAC model: 89 tables, 67 procs, 46 views,
36 functions, 5 XE sessions, 1 Service Broker queue + 1 service, 5 table types, 94 FK constraints.
**No SqlAssembly, no CLR, TRUSTWORTHY=OFF** (verified in `model.xml`).

### Build wiring (sqlproj)
- Switched to the SDK default `**/*.sql` glob include (removed the explicit `<Build Include>`
  lines); only PostDeploy/seed fragments are carved out of the Build glob.
- Added system-database references as NuGet `<PackageReference>` pinned to the **150 line** to
  match the Sql150 DSP: `Microsoft.SqlServer.Dacpacs.Master` 150.1.2 and
  `Microsoft.SqlServer.Dacpacs.Msdb` 150.0.1 (`DatabaseVariableLiteralValue=msdb`). A 170-line
  msdb.dacpac fails to load against Sql150 (SQL72025) and breaks every `msdb.dbo.*` reference.
- Narrow per-file suppression of **SQL71502** on `usp_sqlwatch_internal_create_agent_job.sql`
  only — it references the global temp tables `##sqlwatch_jobs`/`##sqlwatch_steps` created at
  runtime by its caller; SSDT cannot model cross-proc global temp tables.

### Deviations from verbatim upstream
- **R-INST** `Tables/sqlwatch_config_sql_instance.sql`: dropped secret columns
  `linked_server_name`,`sql_user`,`sql_secret` (D7); excised trigger
  `trg_..._central_repository` (D2). Kept `_sanitise` + `_remove_meta`.
- **R-SRV** `Tables/sqlwatch_meta_server.sql`: excised trigger `trg_..._delete_import_status` (D2).
  Kept `_last_updated` + `_delete_header`.
- **R-DIAG** `Views/vw_sqlwatch_help_diagnostics.sql`: trimmed the `central_repo_import_status`
  branch (sourced dropped `sqlwatch_meta_repository_import_status`, D2).
- **R-JOBS** `Procedures/usp_sqlwatch_config_create_default_agent_jobs.sql`: removed the
  `SQLWATCH-REPORT-AZMONITOR` job row + step (D5).
- **R-CLR** (no build break): kept both `ufn_sqlwatch_get_clr_status` /
  `ufn_sqlwatch_get_clr_collector_status` (pure T-SQL); the CLR TVF is only named inside
  dynamic-SQL string literals (not validated by SSDT), gated OFF by config id 21.
- **R-PRIV** `Procedures/usp_sqlwatch_logger_performance.sql`: `TRUNCATE` of the one-row
  `sqlwatch_stage_ring_buffer` became `DELETE`, so the job's login needs no `ALTER` on the table.
- **R-NAMES** `Procedures/usp_sqlwatch_internal_foreachdb.sql`: database names are quoted before they
  go into a command, so a name cannot run as code. One message in
  `Procedures/usp_sqlwatch_logger_disk_utilisation_table.sql` changed to suit.
- **sp_WhoIsActive (optional external, K1):** in `usp_sqlwatch_logger_whoisactive.sql` the static
  `exec dbo.sp_WhoIsActive` (which is not vendored) is wrapped in `sp_executesql` so the build does
  not require it; it was already runtime-guarded by an `object_id()` check and is default-OFF.
- **Restore-test copy:** `vw_sqlwatch_sys_databases.sql` leaves out `aDBA_restore_test`, the
  short-lived database that `adba.usp_test_restore` creates and drops.
- **First minute after a start:** `usp_sqlwatch_logger_performance.sql` leaves out counters with no
  value. Upstream inserted NULL CPU rows until SQL Server had recorded its first minute, and the
  whole sample failed.

---

## KEEP closure (what is vendored)

Counts below are over `dbo/` in the upstream tree. **Drop the objects in /DROP_LIST.md and apply
its Ripples**; everything else in these families is kept.

### K1 — Collectors (`usp_sqlwatch_logger_*`) — KEEP all
`usp_sqlwatch_logger_performance`, `_disk_utilisation`, `_disk_utilisation_os_volume`,
`_disk_utilisation_table`, `_index_usage_stats`, `_index_histogram`, `_missing_index_stats`,
`_procedure_stats`, `_query_stats`, `_requests_and_sessions`, `_agent_job_history`, `_errorlog`,
`_system_configuration`, `_hadr_database_replica_states`, `_whoisactive`, and the XE drainers
`_xes_blockers`, `_xes_waits`, `_xes_long_queries`, `_xes_query_problems`, `_xes_diagnostics`.
> Heavyweight collectors (`index_histogram`, `missing_index_stats`, `procedure_stats`,
> `query_stats`, `whoisactive`) are **kept but default-OFF** via `sqlwatch_config_*` (keep-but-disable).
> `whoisactive` also needs external `sp_WhoIsActive` → make optional.

### K2 — Logger fact tables (`sqlwatch_logger_*`) — KEEP all
`_perf_os_performance_counters`, `_perf_os_wait_stats`, `_perf_os_memory_clerks`,
`_perf_os_process_memory`, `_perf_os_schedulers`, `_perf_file_stats`, `_perf_query_stats`,
`_perf_procedure_stats`, `_disk_utilisation_{volume,database,table}`, `_index_usage_stats`,
`_index_histogram`, `_index_missing_stats`, `_dm_exec_requests_stats`, `_dm_exec_sessions_stats`,
`_agent_job_history`, `_errorlog`, `_system_configuration`, `_hadr_database_replica_states`,
`_whoisactive`, `_check`, `_check_action`, `_report_action`, `_snapshot_header`,
and XE facts `_xes_{blockers,iosubsystem,long_queries,query_problems,query_processing,wait_event}`.

### K3 — Check engine — KEEP
Procs: `usp_sqlwatch_internal_process_checks`, `usp_sqlwatch_internal_expand_checks`,
`usp_sqlwatch_internal_add_check`, `usp_sqlwatch_config_add_check`.
Tables: `sqlwatch_config_check`, `_check_action`, `_check_template`, `_check_template_action`,
`_check_action_template`, `sqlwatch_config_baseline`, `sqlwatch_meta_check`, `sqlwatch_meta_baseline`,
`sqlwatch_meta_snapshot_header_baseline`.
Functions: `ufn_sqlwatch_get_check_baseline`, `_get_check_status`, `_get_threshold_comparator`,
`_get_threshold_deviation`, `_get_threshold_value`, `_get_delta_value`.

### K4 — Action engine + queue (the remediation seam) — KEEP, EXTEND
Procs: `usp_sqlwatch_internal_process_actions`, `usp_sqlwatch_internal_action_queue_get_next`,
`usp_sqlwatch_internal_action_queue_update`, `usp_sqlwatch_config_add_action`.
Tables: `sqlwatch_config_action`, **`sqlwatch_meta_action_queue`** (aDBA's tiered safe-remediation
hooks in here as new action types / a queue consumer).
Functions: `ufn_sqlwatch_get_delivery_command`.

### K5 — Report engine — KEEP, trimmed to email/HTML
Procs: `usp_sqlwatch_internal_process_reports`, `usp_sqlwatch_internal_query_to_html_table`,
`usp_sqlwatch_config_add_report`.
Tables: `sqlwatch_config_report`, `_report_action`, `_report_style`, `sqlwatch_meta_report`.
Views: all `vw_sqlwatch_report_dim_*` and `vw_sqlwatch_report_fact_*` star-schema views
(cheap, dependency-light) + `vw_sqlwatch_report_config_check_action`. (Candidates to defer once
aDBA ships its own UI, but kept for now.)

### K6 — Config-as-data (`sqlwatch_config*`) — KEEP all (minus D7 columns)
`sqlwatch_config`, `_action`, `_activated_procedures`, `_baseline`, `_check`, `_check_action`,
`_check_action_template`, `_check_template`, `_check_template_action`, `_exclude_database`,
`_exclude_procedure`, `_exclude_wait_stats`, `_exclude_xes_long_query`,
`_include_errorlog_keywords`, `_include_index_histogram`, `_performance_counters`, `_report`,
`_report_action`, `_report_style`, `_snapshot_type`, `_sql_instance` (**minus** secret columns — D7),
`_wait_stats`.
Function: `ufn_sqlwatch_get_config_value`.

### K7 — Meta / staging dimensions — KEEP (FK-required by collectors)
All `sqlwatch_meta_*` **except** the three `sqlwatch_meta_repository_import_*` (dropped, D2):
`_action_queue`, `_agent_job`, `_agent_job_step`, `_baseline`, `_check`, `_database`,
`_errorlog_attribute`, `_errorlog_keyword`, `_errorlog_text`, `_index`, `_index_missing`,
`_master_file`, `_memory_clerk`, `_os_volume`, `_performance_counter`,
`_performance_counter_instance`, `_procedure`, `_program_name`, `_query_plan`, `_query_plan_hash`,
`_report`, `_server` (**minus** the import-status trigger — R-SRV), `_snapshot_header_baseline`,
`_sql_query`, `_system_configuration`, `_system_configuration_scd`, `_table`, `_wait_stats`.
Staging `sqlwatch_stage_*` **except** `_repository_tables_to_import` (dropped, D2):
`_perf_os_wait_stats`, `_ring_buffer`, `_xes_exec_count`.
Trend table: `sqlwatch_trend_perf_os_performance_counters`.
`add_*` helpers: `usp_sqlwatch_internal_add_{database,index,index_missing,job,master_file,
memory_clerk,os_volume,performance_counter,procedure,system_configuration,table,wait_type}`.

### K8 — Self-maintenance / retention — KEEP
`usp_sqlwatch_internal_retention`, `usp_sqlwatch_internal_purge_deleted_items`,
`usp_sqlwatch_internal_purge_jobhistory`, `usp_sqlwatch_purge_orphaned_snapshots`.

### K9 — Service Broker `sqlwatch_exec` (Express fallback + async) — KEEP
Queue `dbo/Queues/sqlwatch_exec.sql`, Service `dbo/Services/sqlwatch_exec.sql`.
Procs: `usp_sqlwatch_internal_exec_activated`, `_exec_activated_async`,
`usp_sqlwatch_internal_broker_diagnostics`, `usp_sqlwatch_internal_restart_queues`,
`usp_sqlwatch_internal_migrate_jobs_to_queues`. DB option `ServiceBrokerOption=EnableBroker` kept.
> Hard-coded conversation-group GUIDs in `_exec_activated` are load-bearing — do not rename.

### K10 — Extended Events sessions — KEEP all 5
`dbo/Extended Events/SQLWATCH_blockers.sql`, `_waits.sql`, `_long_queries.sql`,
`_query_problems.sql`, `_health.sql`. (Carry the SSDT ALTER-XE drop/recreate quirk — R1 §1.9/§5.6.)
Helpers: `usp_sqlwatch_internal_start_xes`, `_get_xes_data`, `_update_xes_query_count`.

### K11 — Types — KEEP all 5
`utype_event_data`, `utype_handle`, `utype_plan_handle`, `utype_plan_id`, `utype_sql_handle`.

### K12 — Functions & views (shared/util) — KEEP
All remaining `ufn_sqlwatch_*` utility functions (string/time/version/parse/xes helpers), **incl.
both CLR-status functions** `ufn_sqlwatch_get_clr_status` + `ufn_sqlwatch_get_clr_collector_status`
(pure T-SQL, no assembly dependency — see /DROP_LIST.md R-CLR).
Help/util views: `vw_sqlwatch_app_version`, `_help_action_queue_failures`,
`_help_diagnostics` (**trimmed** — R-DIAG), `_help_last_snapshot_time`, `_help_logger_log_failures`,
`_internal_table_snapshot`, `_logger_errorlog`, `_meta_wait_stats_category`,
`_sys_configurations`, `_sys_databases`.

### K13 — Orchestration / infra procs — KEEP
`usp_sqlwatch_config_create_default_agent_jobs` (**trimmed** — R-JOBS),
`usp_sqlwatch_config_set_default_agent_jobs`, `usp_sqlwatch_internal_create_agent_job`,
`usp_sqlwatch_config_sqlserver_set_blocked_proc_threshold`, `usp_sqlwatch_internal_foreachdb`,
`usp_sqlwatch_internal_insert_header`, `usp_sqlwatch_internal_log`,
`usp_sqlwatch_internal_get_last_snapshot_time`, `_get_last_snapshot_time_in_tables`,
`_get_query_plans`, `_run_job`, `_tester`. Tables: `sqlwatch_app_log`, `sqlwatch_app_version`.

---

## What is DROPPED
See **/DROP_LIST.md** (D1–D7) and **ADR-002** for the exact object list and the dependency Ripples
(R-INST, R-SRV, R-DIAG, R-JOBS, R-CLR).

Changes made to vendored files are listed under *Deviations from verbatim upstream* above.
