# R1 — SQLWATCH Componentisation & Embedding Strategy

> Background research from June 2026, before the product was built. It is kept to explain why decisions were made. Where it differs from the code or an ADR, the code and the ADR are right.

**Date:** 2026-06-27
**Sources:** the SQLWATCH repository (release 4.11.0.576) and a test installation of SQLWATCH **4.8.0.548**.

---

## 0. Executive context

aDBA **embeds** SQLWATCH (MIT) as its collection + check + action + report substrate, adding a tiered safe-remediation layer and priority human-DBA escalation on top. v1 is deterministic (no AI). Upstream SQLWATCH is effectively frozen, so aDBA must own a clean **self-update** path for both the embedded subset and its own layer.

SQLWATCH is delivered as a **single SSDT DACPAC** (`SQLWATCH.sqlproj` → `SQLWATCH.dacpac`) that deploys into one user database per monitored instance. There is no microservice boundary — every "component" below is a set of objects inside one schema (`dbo`), wired together by foreign keys, Service Broker, and SQL Agent jobs. This is the single most important architectural fact for embedding: **you cannot cleanly "drop a module" the way you would remove a package; you remove objects and must respect intra-schema dependencies.**

Object census of the test installation (from `sys.objects`, v4.8):

| Object type | Count |
|---|---|
| USER_TABLE | 108 |
| VIEW | 50 |
| SQL_STORED_PROCEDURE | 112 |
| CLR_STORED_PROCEDURE | 1 |
| Scalar / TVF / inline functions | 32 / 4 / 1 |
| SQL_TRIGGER | 39 |
| FOREIGN_KEY_CONSTRAINT | 95 |
| SERVICE_QUEUE | 1 (`sqlwatch_exec`) |
| CHECK / DEFAULT / PK / UNIQUE constraints | 9 / 102 / 106 / 10 |

(Repo 4.11 source tree: 93 table `.sql`, 80 procedure `.sql`, 46 view, 36 function files — counts differ from the installed census because 4.11 > 4.8 and because some files define multiple objects / triggers are inline.)

Config-as-data seeded by the post-deploy scripts and present in the test installation: **141 checks**, **16 actions**, **17 reports**.

---

## 1. Component inventory

SQLWATCH decomposes into the following logical modules. Object names follow strict prefix conventions which make grouping reliable.

### 1.1 Collectors (the "logger" engine) — `usp_sqlwatch_logger_*` → `sqlwatch_logger_*`
Each collector proc gathers data from DMVs / system views and writes a snapshot into a `sqlwatch_logger_*` fact table, keyed by a snapshot header.

Collector procs (`dbo\Procedures`):
`usp_sqlwatch_logger_performance`, `..._disk_utilisation`, `..._disk_utilisation_os_volume`, `..._disk_utilisation_table`, `..._index_usage_stats`, `..._index_histogram`, `..._missing_index_stats`, `..._procedure_stats`, `..._query_stats`, `..._requests_and_sessions`, `..._agent_job_history`, `..._errorlog`, `..._system_configuration`, `..._hadr_database_replica_states`, `..._whoisactive`, plus the Extended-Events drainers `..._xes_blockers`, `..._xes_waits`, `..._xes_long_queries`, `..._xes_query_problems`, `..._xes_diagnostics`.

Backing fact tables (`dbo\Tables`, `sqlwatch_logger_*`): `..._perf_os_performance_counters`, `..._perf_os_wait_stats`, `..._perf_os_memory_clerks`, `..._perf_os_process_memory`, `..._perf_os_schedulers`, `..._perf_file_stats`, `..._perf_query_stats`, `..._perf_procedure_stats`, `..._disk_utilisation_{volume,database,table}`, `..._index_usage_stats`, `..._index_histogram`, `..._index_missing_stats`, `..._dm_exec_requests_stats`, `..._dm_exec_sessions_stats`, `..._agent_job_history`, `..._errorlog`, `..._system_configuration`, `..._hadr_database_replica_states`, `..._whoisactive`, and the XE facts `..._xes_{blockers,waits,wait_event,long_queries,query_problems,query_processing,iosubsystem}`. Snapshots are tied together via `sqlwatch_logger_snapshot_header` + `sqlwatch_config_snapshot_type`.

### 1.2 Check engine — `usp_sqlwatch_internal_process_checks` + `sqlwatch_config_check`
`usp_sqlwatch_internal_process_checks` is the deterministic alerting core. It reads check definitions from `sqlwatch_config_check` (each row = a name, a `check_query`, warning/critical thresholds, baseline flag), executes each query, compares the returned value against thresholds (with optional **baseline/deviation** logic via `ufn_sqlwatch_get_check_baseline`, `..._get_threshold_*`), computes a status (OK/WARNING/CRITICAL), records it to `sqlwatch_logger_check`, detects status changes / flapping, and emits **actions** (XML) for any check that has linked actions. Helpers: `usp_sqlwatch_internal_expand_checks`, `usp_sqlwatch_internal_add_check`, `usp_sqlwatch_config_add_check`. Supporting config tables: `sqlwatch_config_check`, `_check_action`, `_check_template`, `_check_template_action`, `_check_action_template`, `_baseline`, `sqlwatch_meta_check`. Live: **141 checks** seeded from `Script.PostDeployment-CreateDefaultChecks.sql`.

### 1.3 Action engine — `sqlwatch_config_action` + queue procs
When a check fails, `usp_sqlwatch_internal_process_actions` resolves the action type (email / Pushover / Slack / report / etc. via `ufn_sqlwatch_get_delivery_command`), applies per-action throttling (hourly limit, repeat period, recovery, flapping suppression), renders subject/body from templates, and **enqueues** the action into `sqlwatch_meta_action_queue`. Queue workers: `usp_sqlwatch_internal_action_queue_get_next` and `usp_sqlwatch_internal_action_queue_update`. Config: `sqlwatch_config_action`. Live: **16 actions**. Failure visibility: `vw_sqlwatch_help_action_queue_failures`.
> **This queue is the natural seam where aDBA inserts tiered safe remediation** — aDBA can add its own action types / a remediation worker that consumes the same queue rather than re-inventing the dispatch pipeline.

### 1.4 Report engine — `usp_sqlwatch_internal_process_reports` + `sqlwatch_config_report`
Renders parameterised HTML/Power-BI-style reports from the `vw_sqlwatch_report_*` star-schema views (40+ `dim`/`fact` views), driven by `sqlwatch_config_report` (17 installed), `_report_action`, `_report_style`, `sqlwatch_meta_report`. Output rendered via `usp_sqlwatch_internal_query_to_html_table`. Actions can trigger reports (`Script.PostDeployment-CreateDefaultReportActions.sql`).

### 1.5 Config-as-data — `sqlwatch_config*`
~25 `sqlwatch_config_*` tables hold all behaviour as data: global key/value (`sqlwatch_config`, read via `ufn_sqlwatch_get_config_value`), checks, actions, reports, report styles, snapshot types, performance counters, wait-stat categories, and exclusion lists (`_exclude_database`, `_exclude_procedure`, `_exclude_wait_stats`, `_exclude_xes_long_query`, `_include_errorlog_keywords`, `_include_index_histogram`). `sqlwatch_config_sql_instance` is the per-instance registry (used by retention and central repository). Seeded entirely by `Scripts\Post-Deployment\Reference-Data\*`.

### 1.6 Meta / staging — `sqlwatch_meta_*`, `sqlwatch_stage_*`
`sqlwatch_meta_*` (~35 tables) are dimension/lookup tables that de-duplicate high-cardinality attributes (databases, tables, indexes, procedures, queries/plans, performance counters, wait stats, servers, agent jobs, errorlog text). They are populated by the `usp_sqlwatch_internal_add_*` helpers and are **referenced by FKs from the logger fact tables** — i.e. they are not optional relative to the collectors that use them. `sqlwatch_stage_*` are transient staging tables (`_perf_os_wait_stats`, `_ring_buffer`, `_xes_exec_count`, `_repository_tables_to_import`).

### 1.7 Self-maintenance / retention — `usp_sqlwatch_internal_retention` + friends
`usp_sqlwatch_internal_retention` deletes aged snapshot data per `sqlwatch_config_snapshot_type.snapshot_retention_days` and trims the action queue / app log per global config. Companions: `usp_sqlwatch_internal_purge_deleted_items`, `usp_sqlwatch_internal_purge_jobhistory`, `usp_sqlwatch_purge_orphaned_snapshots`. Designed for "zero maintenance" (README). **Keep — this is core to an unattended product.**

### 1.8 Service Broker — queue `sqlwatch_exec` + service `sqlwatch_exec`
One queue/service pair (`dbo\Queues\sqlwatch_exec.sql`, `dbo\Services\sqlwatch_exec.sql`) with activation proc `usp_sqlwatch_internal_exec_activated` (+ `..._exec_activated_async`). Two roles: (a) **DialogTimer** messages drive timed collection batches (hard-coded conversation-group GUIDs, e.g. the 5-second batch `B273076A-...`) — this is the **Express Edition path** where SQL Agent is unavailable; (b) **async execution** — any proc can be enqueued to run off the Agent thread. Diagnostics/restart: `usp_sqlwatch_internal_broker_diagnostics`, `usp_sqlwatch_internal_restart_queues`. The DACPAC sets `ServiceBrokerOption=EnableBroker` at db level.

### 1.9 Extended Events sessions — `dbo\Extended Events\*`
Five server-scoped XE sessions: `SQLWATCH_blockers`, `SQLWATCH_waits`, `SQLWATCH_long_queries`, `SQLWATCH_query_problems`, `SQLWATCH_health`. Drained by the `usp_sqlwatch_logger_xes_*` collectors into `sqlwatch_logger_xes_*`. Note SSDT cannot ALTER existing XE sessions, hence the manual drop/recreate dance in `Script.PreDeployment2.sql` / post-deploy (`DropXES.sql`).

### 1.10 CLR — `StreamPerformanceCounters`
Single CLR proc (`dbo\Procedures\CLR\StreamPerformanceCounters.cs`). **The body is an empty placeholder ("THIS IS TO DO")** — it does nothing. But its presence forces the DACPAC to set **`Trustworthy=True`, `PermissionSet=UNSAFE`** at the database level — a material security cost for zero functional benefit.

### 1.11 Central repository (multi-instance import) — `usp_sqlwatch_repository_*` + `Project.SqlWatchImport`
Optional "pull data from many monitored instances into one repository" feature: `usp_sqlwatch_repository_get_remote_data`, `..._remote_table_{enqueue,dequeue,import,import_worker}`, `..._populate_tables_to_import`, `usp_sqlwatch_config_repository_*` (linked servers, remote-instance registration, repository agent jobs), tables `sqlwatch_meta_repository_*`, `sqlwatch_stage_repository_*`, plus a separate **C# console app** `Project.SqlWatchImport`. aDBA monitors each instance locally → **this whole module is out of scope for aDBA v1.**

### 1.12 SQL Agent job model
`usp_sqlwatch_config_create_default_agent_jobs` builds the jobs (via a `##sqlwatch_jobs` temp table → `msdb` sproc calls). Jobs observed (note the `[aDBA]` token = database name injected into job names):
`SQLWATCH-[aDBA]-INTERNAL-{CONFIG,CHECKS,ACTIONS,RETENTION,TRENDS}`, `SQLWATCH-[aDBA]-LOGGER-{PERFORMANCE,DISK-UTILISATION,INDEXES,PROCS,SYSCONFIG,WHOISACTIVE,XES,AGENT-HISTORY,AG}`, `SQLWATCH-[aDBA]-REPORT-AZMONITOR`. If Agent is absent/Express, collection falls back to the Service Broker DialogTimer path (§1.8).

---

## 2. KEEP / DROP / MODIFY recommendation

| Module | Recommendation | Rationale / dependency notes |
|---|---|---|
| Collectors (`logger`) — core perf/wait/file/disk/errorlog/sysconfig | **KEEP** | The data foundation. Disk-utilisation volume collector is WMI/Windows-only (see Risks). |
| Collectors — `index_histogram`, `missing_index_stats`, `procedure_stats`, `query_stats` | **KEEP (default OFF via config)** | Heavyweight; useful for deeper tuning work. Gate via `sqlwatch_config_*`, not by removal. |
| Collectors — `whoisactive` | **KEEP, MODIFY** | Depends on Adam Machanic's `sp_WhoIsActive` being present. Make optional / bundle-or-skip. |
| Collectors — `hadr_database_replica_states` (AG) | **KEEP (no-op on standalone)** | Harmless; `LOGGER-AG` job idle without Availability Groups. |
| Extended Events sessions + `xes_*` collectors | **KEEP** | Needed for blockers/waits/long-queries. Carries the SSDT ALTER-XE deploy quirk (§1.9). |
| Check engine (`process_checks`, `config_check`, baselines, templates) | **KEEP** | Core differentiator surface for aDBA's deterministic logic. |
| Action engine (`process_actions`, action queue, `config_action`) | **KEEP, EXTEND** | aDBA's tiered safe-remediation hooks in here as new action types / a queue consumer. Best seam in the product. |
| Report engine (`process_reports`, `report_*` views, styles) | **KEEP, trim** | Keep email/HTML alert reports. The 40+ Power-BI star-schema `vw_sqlwatch_report_*` views can stay (cheap, dependency-light) but are candidates to **defer** if aDBA ships its own UI. |
| Config-as-data (`sqlwatch_config*`) | **KEEP** | Entire product is config-driven; non-negotiable. |
| Meta / staging (`sqlwatch_meta_*`, `sqlwatch_stage_*`) | **KEEP** | **Cannot drop** — logger fact tables FK to meta dimensions. |
| Self-maintenance / retention | **KEEP** | Essential for an unattended product. |
| Service Broker (`sqlwatch_exec`) | **KEEP** | Needed for Express fallback + async exec; also the cleanest place to run aDBA remediation async. |
| CLR `StreamPerformanceCounters` | **DROP** | Empty placeholder. Dropping it lets aDBA set **`Trustworthy=False` / no UNSAFE CLR**, a real security win. Removes the only CLR object. |
| Central repository (`repository_*`, `config_repository_*`, repo agent jobs, linked servers) | **DROP** | Out of scope; aDBA is per-instance. Removes a large surface + linked-server requirement. |
| `Project.SqlWatchImport` (C# console importer) | **DROP** | Only used by central repository. |
| `Project.SqlWatchImport` + `dbachecks*` tables (`dbachecksChecks`, `dbachecksResults`) | **DROP / verify** | Legacy dbatools-checks integration; confirm nothing references before removing. |
| Azure Monitor report job (`REPORT-AZMONITOR`, `Azure Workbook.json`) | **DROP** | Azure-specific; not part of aDBA's on-prem-first scope. |
| SqlWatch.Dashboard (Power BI `.pbit`) | **DROP from product** | aDBA ships its own reports. |

**Hard dependency constraints (what blocks naive deletion):**
- 95 FKs bind logger facts → meta dimensions → snapshot header → config. Any table removal must be checked against `sys.foreign_keys`. Use the DACPAC's schema-compare to prove a clean drop set rather than hand-deleting.
- `DropObjectsNotInSource=True` in `SQLWATCH.publish.xml` means **anything you remove from the project source will be DROPPED on next publish** — powerful but dangerous; aDBA must own this profile.
- Check → action → report are chained: a check references actions (`sqlwatch_config_check_action`), an action can reference a report (`sqlwatch_config_report_action`). Trim seeded *data*, not the engine procs.
- Removing the CLR proc also requires removing the db-level `Trustworthy`/`UNSAFE` settings in `SQLWATCH.sqlproj` (§1.10) — do both together.

---

## 3. Build / deploy / upgrade mechanics

### 3.1 Build
- Source of truth: SSDT project `SqlWatch.Monitor\Project.SqlWatch.Database\SQLWATCH.sqlproj`. MSBuild compiles it to **`SQLWATCH.dacpac`**.
- `SQLWATCH-Build-Release.ps1`: `nuget restore` → `MSBuild` the `.sln` (VS2019, builds DB + .NET importer) or just the `.sqlproj` (older VS for SQL ≤2017) → copies dashboard → **reads the version out of the dacpac** (`Expand-Archive` the dacpac, parse `DacMetadata.xml` `DacType.Version`) → renames/zips a `SQLWATCH <version> <timestamp>` release.
- **Versioning:** `WriteDacVersion.targets` is an MSBuild target that writes `Scripts\Pre-Deployment\SetDacVersion.sql` (`:setvar DacVersion "x.y.z.b"`) at build time from `$(DacVersion)`/`$(Version)`. `DbVersion.txt` holds the human version (`4.11`). The version ends up in `DacMetadata.xml` inside the dacpac **and** is written into a runtime table (`sqlwatch_app_version`, surfaced by `vw_sqlwatch_app_version`) by the pre-deploy SetDacVersion step. This dual recording (DAC metadata + app table) is what makes upgrades idempotent and queryable. Live `aDBA` reports `4.8.0.548`.

### 3.2 Deploy
Three supported paths, all converging on the same DACPAC:
1. **dbatools** (README-preferred): `Install-DbaSqlWatch -SqlInstance ... -Database SQLWATCH` — wraps SqlPackage publish + sets RCSI etc.
2. **SqlPackage publish** directly: `sqlpackage.exe /Action:Publish /SourceFile:SQLWATCH.dacpac /TargetDatabaseName:... /TargetServerName:... /p:RegisterDataTierApplication=True`. This is what `SQLWATCH-Deploy.ps1` and `appveyor.yml` (deploys to SQL2012/14/16/17) do. `SQLWATCH-Deploy.ps1` adds an optional `-RunAsJob` Start-Job wrapper (AppVeyor XML-streaming workaround).
3. **SSMS Data-Tier Application** deploy of the dacpac (manual).

Publish profile `SQLWATCH.publish.xml`: `DropObjectsNotInSource=True`, `BlockOnPossibleDataLoss=False`, `DoNotDropPermissions/Users=True`. DB-level options baked into the project (`SQLWATCH.sqlproj`): **`ReadCommittedSnapshot=True` + `AllowSnapshotIsolation=True`** (RCSI — why a dedicated DB is recommended), **`Recovery=SIMPLE`**, **`ServiceBrokerOption=EnableBroker`**, **`Trustworthy=True`**, **`PermissionSet=UNSAFE`** (the latter two only because of the CLR proc).

**Post-deploy seeding** (`Script.PostDeployment1.sql`, SQLCMD `:r` includes from `Scripts\Post-Deployment\Reference-Data\*`): loads local server meta, databases, default performance counters, snapshot types, exclusions, report styles, **default action templates, actions, checks, reports, error-log keywords, global config**, then data-fixes (last-seen dates, report-time migration, fix non-trusted constraints). This is how a fresh deploy arrives pre-loaded with 141 checks / 16 actions / 17 reports.

### 3.3 Invocation model (Agent vs Broker)
- **Primary:** SQL Agent jobs (§1.12) call collectors on schedules and call `..._process_checks` / `..._process_actions` / `..._retention` on their own cadences.
- **Fallback / async:** Service Broker `sqlwatch_exec` activation (DialogTimer batches for Express; async enqueue for any proc). `usp_sqlwatch_config_create_default_agent_jobs` warns and no-ops if Agent isn't running, deferring to Broker.

### 3.4 Upgrade
Upgrades are **declarative DACPAC schema-compare**: re-publishing a newer dacpac makes SqlPackage diff the live schema vs the dacpac model and generate the minimal ALTER/CREATE/DROP plan. `DropObjectsNotInSource=True` keeps the target converged to source. Data is preserved (publish, not redeploy) except where retention/data-fix scripts run. The version table + DAC metadata give a queryable "what's installed". **Caveat:** XE sessions can't be ALTERed by SSDT (handled by manual drop/recreate scripts); this is the one place the declarative model leaks.

---

## 4. Recommended embedding strategy

### Options weighed
- **Git submodule of upstream:** Pulls the *whole* project (central repository, importer, dashboard, CLR) and couples aDBA's build to upstream layout. Upstream is **frozen**, so the main submodule benefit (easy upstream merges) is worthless. Worst fit.
- **Vendor the full DACPAC as a binary, deploy aDBA objects separately:** Treats SQLWATCH as an opaque dependency. But aDBA wants to *drop* CLR/repository, *extend* the action engine, and own `DropObjectsNotInSource` — impossible without owning the source model. Also leaves two publish steps and two version stories.
- **Vendor-the-subset into a single aDBA SSDT project (re-rooted, same `dbo` names) — RECOMMENDED.**

### Recommendation: **Vendor the curated subset into one aDBA-owned SSDT/DACPAC project, keeping object names but owning the source.**

Copy only the KEEP objects (§2) of the **4.11.0.576** source into a new SSDT project `aDBA.Database` (the aDBA layer lives in the same project, ideally a separate schema e.g. `adba` to keep aDBA's remediation/escalation objects visually and dependency-distinct from the embedded `dbo` SQLWATCH objects). Drop CLR, central repository, the importer C# app, Azure Monitor report, and the Power BI dashboard. Because the CLR proc is gone, set `Trustworthy=False` and remove `UNSAFE` — a clean security posture out of the box.

**Why this wins:**
1. **One DACPAC, one version, one publish, one self-update path** — exactly what the auto-update mandate needs. aDBA owns `DacVersion` and the publish profile; `sqlpackage /Action:Publish` of the new dacpac is the entire upgrade mechanism for *both* the embedded subset and aDBA's own layer simultaneously. No two-train coordination.
2. **Freedom to drop/extend** — owning the source model lets aDBA delete unwanted objects (and let `DropObjectsNotInSource=True` enforce convergence) and add remediation action-types into the existing action queue without forking a binary.
3. **No upstream-merge tax** — upstream is frozen, so there's nothing to merge; vendoring loses nothing. Track provenance with a `VENDORED.md` recording the exact upstream commit/tag (4.11.0.576) so a future manual cherry-pick is auditable.
4. **Keeps SQLWATCH's biggest assets** — the config-as-data model, the declarative schema-compare upgrade engine, and the Broker/Agent dual invocation — all of which aDBA would otherwise have to rebuild.

**Guardrails:** keep aDBA objects in their own schema; keep a documented diff vs upstream 4.11; preserve the `sqlwatch_app_version` pattern and add an `adba_version` alongside it so the console can report both embedded-subset and aDBA-layer versions; before any object removal, run a SqlPackage **DeployReport** (`/Action:DeployReport`) against a copy of the target database to prove the drop set is FK-clean and non-data-lossy.

---

## 5. SQL Server 2022 specifics & risks

1. **WMI disk collector is Windows-only.** `usp_sqlwatch_logger_disk_utilisation_os_volume` relies on WMI; README explicitly warns it fails on Docker/Linux. Fine on Windows, but flag for any Linux/container target.
2. **Tested only to SQL 2019 upstream.** README's support matrix tops out at 2019; aDBA targets **SQL Server 2022**. Risk areas to regression-test: new/changed DMV columns, XE schema differences, `sp_WhoIsActive` behaviour, and ledger/contained-availability features. The test installation *works* on 2022 (objects present, jobs running), but full collector validation on 2022 is an open action.
3. **CLR / Trustworthy / UNSAFE security smell.** The only CLR object is an empty placeholder yet forces `Trustworthy=True` + `UNSAFE` at the db level — a privilege-escalation surface flagged by most security baselines. **Dropping it (recommended) removes the entire concern.**
4. **`DropObjectsNotInSource=True` is destructive.** A publish from a subset project will DROP any object not in source — including, on a first aDBA publish over an existing SQLWATCH database, the CLR proc, repository objects, etc. Intended, but must be done deliberately with a DeployReport first.
5. **RCSI + EnableBroker + SIMPLE recovery are set at db level.** Deploying aDBA into an existing shared database would change its isolation/recovery/broker behaviour. aDBA must deploy into a **dedicated database** (as SQLWATCH recommends) — keep that constraint.
6. **XE sessions are server-scoped and not ALTER-able by SSDT.** Upgrades that change an XE session need the manual drop/recreate handling (`Script.PreDeployment2.sql`, `DropXES.sql`); aDBA's auto-update must carry these scripts or the XE collectors silently run against a stale session.
7. **Service Broker hard-coded conversation-group GUIDs** in `usp_sqlwatch_internal_exec_activated` (e.g. `B273076A-...`) — opaque batch wiring; treat as load-bearing, don't rename casually.
8. **`sp_WhoIsActive` external dependency** — the `whoisactive` collector needs Adam Machanic's proc installed; bundle it (MIT/compatible) or make the collector optional, or `LOGGER-WHOISACTIVE` errors every run.
9. **Upgrading an older SQLWATCH install.** aDBA should baseline on the 4.11 source, so publishing over an older install (4.8, for example) also upgrades the embedded subset. Treat that as a migration and review a DeployReport first.

---

## 6. Key file/object references
- Project / build: `SqlWatch.Monitor\Project.SqlWatch.Database\SQLWATCH.sqlproj`, `...\WriteDacVersion.targets`, `...\DbVersion.txt`, `SQLWATCH-Build-Release.ps1`.
- Deploy: `SQLWATCH-Deploy.ps1`, `...\SQLWATCH.publish.xml`, `appveyor.yml`, README install section.
- Post-deploy seeds: `...\Scripts\Post-Deployment\Reference-Data\Script.PostDeployment-CreateDefault{Checks,Actions,Reports,ReportActions,ActionTemplate}.sql`, `...-LoadConfig-*.sql`.
- Engines: `dbo\Procedures\usp_sqlwatch_internal_process_{checks,actions,reports}.sql`, `..._retention.sql`, `..._exec_activated.sql`, `..._action_queue_{get_next,update}.sql`, `usp_sqlwatch_config_create_default_agent_jobs.sql`.
- Broker / XE / CLR: `dbo\Queues\sqlwatch_exec.sql`, `dbo\Services\sqlwatch_exec.sql`, `dbo\Extended Events\SQLWATCH_*.sql`, `dbo\Procedures\CLR\StreamPerformanceCounters.cs`.
- Out-of-scope: `dbo\Procedures\usp_sqlwatch_repository_*.sql`, `usp_sqlwatch_config_repository_*.sql`, `Project.SqlWatchImport\`, `SqlWatch.Dashboard\`.
