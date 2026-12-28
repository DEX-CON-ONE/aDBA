# End-to-end operability: detect → dispatch → worker, plus Install-aDBA scheduling

This document covers how aDBA runs end to end: the `detect → dispatch → worker` wiring, and the
non-interactive, idempotent installer that publishes the DACPAC and schedules the loop.

See also: `docs/remediation-engine-impl.md`, `docs/check-catalog-impl.md`,
`docs/adr/ADR-005-remediation-tiering.md`, `docs/adr/ADR-006-proactive-perf-loop.md`,
`docs/adr/ADR-009-install-autoupdate.md`, `docs/adr/ADR-011-multi-platform-support.md`.

---

## Part A — the detect → dispatch → worker thread (T-SQL)

### The gap that was closed
* `adba.usp_remediation_worker` already expected per-action targets at `$.params.*` in the
  queue descriptor and bound them via a fixed typed `sp_executesql` contract.
* `adba.usp_remediation_dispatch` enqueued a descriptor **without** a `$.params` object, so a
  SAFE_AUTO action reached the worker with no targets — `update_statistics` had no object,
  `kill_blocker` had no spid, etc.
* Nothing translated a **breached check** into a dispatch call, and breached checks did not
  build the per-action **context** the guards/templates need.

### 1. `$.params` contract (dispatch → worker)
`usp_remediation_dispatch` now extracts each per-action target from its `@context` JSON with
`JSON_VALUE` / `TRY_CONVERT` (so a value is parsed as **data**, never code), re-emits them as a
typed JSON object via `FOR JSON`, and nests that object into the queue descriptor with
`JSON_QUERY` so it is embedded as a real JSON **object** (not an escaped string):

```json
{
  "action_code": "update_statistics",
  "audit_id": 123,
  "trigger_ref": "chk:J1:MyDb.dbo.Orders",
  "window_id": 4,
  "params": {
    "database_name": "MyDb", "schema_name": "dbo", "object_name": "Orders",
    "index_name": null, "file_name": null, "job_name": null,
    "new_size_mb": null, "blocker_spid": null, "plan_handle": null
  }
}
```

The `$.params` key set mirrors the worker's typed contract **exactly**:

| key             | type in worker  | used by |
|-----------------|-----------------|---------|
| `database_name` | `sysname`       | update_statistics, index_rebuild, run_backup, run_checkdb, grow_file |
| `schema_name`   | `sysname`       | update_statistics, index_rebuild |
| `object_name`   | `sysname`       | update_statistics, index_rebuild |
| `index_name`    | `sysname`       | index_rebuild |
| `file_name`     | `sysname`       | grow_file |
| `job_name`      | `sysname`       | retry_job |
| `new_size_mb`   | `int`           | grow_file |
| `blocker_spid`  | `int`           | kill_blocker |
| `blocker_login_time` | `datetime` | kill_blocker (which session had that number) |
| `plan_handle`   | hex → `varbinary(64)` | clear_single_plan |
| `backup_type`   | `nvarchar(4)`: `FULL` or `LOG` | run_backup |

**Injection-safety is preserved end-to-end:** every value travels as JSON data; the worker
binds it as a typed `sp_executesql` parameter and `QUOTENAME()`s identifiers inside the
committed catalog template. Nothing is ever concatenated into executable SQL. The same
`$.params` is also carried on the `ADBA_NOTIFY` descriptor so the approved-execution path can
re-enqueue an `ADBA_REMEDIATE` with the exact detected targets.

### 2. Breach → dispatch bridge: `adba.usp_process_remediations`
Runs **right after** `dbo.usp_sqlwatch_internal_process_checks` (same Agent job step / cadence).
It:

1. Reads the engine's latest per-check result from `dbo.sqlwatch_meta_check`
   (`last_check_status IN ('WARNING','CRITICAL')`) for this instance, joined to
   `adba.check_meta` (must have `action_code` and be enabled) and `adba.action_catalog`
   (action enabled).
2. Builds the per-action **context JSON** from the live finding (see §3).
3. Computes a **stable, per-object `trigger_ref`** (e.g. `chk:J1:MyDb.dbo.Orders`,
   `chk:F1`) so idempotency is per object, not just per check.
4. **Idempotency gate** — skips a check whose action already has an OPEN attempt for that
   exact `trigger_ref`:
   * a SAFE_AUTO item still on `dbo.sqlwatch_meta_action_queue` (status `NULL`/`PROCESSING`/`RETRYING`), or
   * a recent dispatch audit (`success`/`deferred`) inside the look-back window
     (`adba.config.remediation_reopen_after_minutes`, default 60), or
   * an already-open APPROVAL incident for that action.
   So a blocker that stays blocked across consecutive 2-minute ticks is dispatched **once**.
5. Calls `adba.usp_remediation_dispatch`, which tier-routes (SAFE_AUTO → window/guards/enqueue,
   APPROVAL → incident/approval/notify). The bridge **never executes** an action and never
   aborts the whole sweep on one check's failure (per-check try/catch → vendored app log).

### 3. Context population (the facts each linked action needs)
| canon | action | context built from |
|-------|--------|--------------------|
| F1 | `kill_blocker` | `dm_os_waiting_tasks` (longest wait) + `dm_exec_sessions`: `blocker_spid`, `blocker_app`, `blocker_login`, `blocker_is_system`, `block_seconds`, `victim_count`, `log_bytes` (open-tran log footprint from `dm_tran_database_transactions`) — the four kill_blocker guards’ facts |
| E2 | `clear_single_plan` | worst avg-elapsed `plan_handle` (hex) from `dm_exec_query_stats` |
| J1 | `update_statistics` | worst `modification_counter` user object: `database_name/schema_name/object_name` |
| J2 | `index_rebuild` | worst-fragmented index (`page_count>1000`): `database/schema/object/index` |
| B1/B2 | `run_backup` | most-overdue database that is itself past the check's warning age: `database_name`, `backup_type` (`FULL` for B1, `LOG` for B2) |
| C1 | `run_checkdb` | most-overdue CHECKDB database that is itself past the check's warning age: `database_name` |
| D1 | `grow_file` | file nearest full: `database_name/file_name/new_size_mb` (+25%, grow-only) |
| G1 | `retry_job` | job whose last run failed, if it is aDBA's own or listed in `retry_job_names`: `job_name` |

**Run ahead of the deadline (B1 and C1).** Both wait for a maintenance window. Acting only once the
limit had passed would make each nightly backup later than the last, until one fell due after the
window closed and a night was missed. So while a window is open, a database that would pass the
limit before the *next* window opens is dealt with now, if it is already past half the limit or was
last done outside a window. This
applies only where aDBA took the last one: a server with its own backup or CHECKDB job is left to it
until the check fails. A backup somebody takes by hand `WITH COPY_ONLY` does not count as such a job, so
use that before an upgrade. It also needs the action to be SAFE_AUTO. A
deferral recorded while no window was open stops holding a fix back once a window opens.

**After a fix.** Its check is marked due, so the next cycle shows the result.

**Unanswered approvals.** Each run first calls `adba.usp_approval_expire`. A request nobody answered
before `expires_utc` becomes `expired`, and its incident closes. If the problem is still there, a new
request is raised with current facts.

**Fail-safe:** when a context cannot resolve a live target (e.g. an F1 breach but no live
blocker on the instance) the bridge builds no context and does **not** dispatch — it never acts
on a target that no longer exists.

---

## Part B — `Install-aDBA.ps1` + SQL Agent jobs (PowerShell)

`Install-aDBA.ps1` (repo root) is non-interactive, idempotent, PSScriptAnalyzer-clean, and
supports both publish back-ends.

### Flow
1. **Publish the DACPAC** — `sqlpackage.exe` by default (no module needed), or dbatools
   `Publish-DbaDacPackage` with `-UseDbatools`. Schema-compare upgrade, not drop/create. The
   database options in the project are set by a first install only; an upgrade leaves the DBA's own.
2. **Auto-config probe** — reads `SERVERPROPERTY('EngineEdition')` to classify the platform
   (`box` / `ec2` / `mi`; MI = EngineEdition 8, EC2 inferred from `sys.dm_server_registry`),
   detects SQL Agent presence (`sys.dm_server_services`, Express ⇒ none), Database Mail
   (`msdb.dbo.sysmail_profile`) and data drives (`sys.master_files`). Writes the facts to
   `adba.config` (`platform`, `engine_edition`, `product_version`, `agent_present`,
   `dbmail_present`, `data_drives`, `scheduler`). Idempotent upserts; **no secrets**.
3. **Optional file config** — `-ConfigPath` applies a curated, non-secret subset of the legacy
   `aDBAConfig.json` (environment label, node role, notify mode, job prefix, install flags).
4. **Optional tool deps** — `-InstallTools` installs First Responder Kit (`sp_Blitz*`),
   `sp_WhoIsActive`, and (when configured) Ola Hallengren’s Maintenance Solution via dbatools.
5. **Agent jobs** — idempotent create-or-update (see below).

### The `aDBA - ` Agent job set
| job | step | default cadence (config key) |
|-----|------|------------------------------|
| `aDBA - Collectors` | drive the vendored SQLWATCH logger/Broker collectors | 1 min (`job_collectors_interval_minutes`) |
| `aDBA - ProcessChecks` | `adba.usp_record_availability` → `adba.usp_collect_metric_samples` → `usp_sqlwatch_internal_process_checks` → `adba.usp_process_remediations` → `adba.usp_process_alerts` | 5 min (`job_processchecks_interval_minutes`) |
| `aDBA - RemediationWorker` | `adba.usp_remediation_worker @max_items=25` (drain queue) | 1 min (`job_worker_interval_minutes`) |
| `aDBA - BaselineRefresh` | `adba.usp_baseline_refresh` | 60 min (`job_baseline_interval_minutes`) |
| `aDBA - MetadataRefresh` | `adba.usp_metadata_refresh`: object lists, then the per-database checks (D1/J1/J2) | 60 min (`job_metadata_interval_minutes`); also started once by the installer |
| `aDBA - Housekeeping` | `adba.usp_housekeeping`: expire old monitoring data, baseline samples, closed notifications and aDBA's own backups | daily (`job_housekeeping_daily_time`) |
| `aDBA - RestoreTest` | `adba.usp_test_restore`; does nothing until [test restores](check-catalog-impl.md#test-restores-b4) are switched on | daily (`job_restoretest_daily_time`) |

With `Install-aDBA.ps1 -LeastPrivilege`, these jobs are owned by the limited login `aDBA_jobs`,
except RemediationWorker, Housekeeping, RestoreTest, and Notify where Agent runs the sender. See
[ADR-010](adr/ADR-010-security-model.md#least-privilege-login-matrix).

Prefix and all cadences come from `adba.config` (overridable). Jobs are created with a recurring
minute-frequency schedule. **On Azure SQL MI** the Agent exists, so jobs are created normally.
**When Agent is absent (Express)** the installer writes `scheduler=external` and prints a note to
schedule the procs yourself, with a ready-to-paste Windows Task Scheduler example.

### Verification
`tools/Verify-Install.ps1` (parameterised by `-SqlInstance`/`-Database`, defaults from
`$env:ADBA_VERIFY_INSTANCE`) asserts the schema + operability objects
(`usp_remediation_dispatch`, `usp_remediation_worker`, `usp_process_remediations`,
`usp_guard_evaluate`, `usp_baseline_refresh`), the auto-probed `adba.config` facts, and the
`aDBA - ` Agent jobs (when Agent is present). Exits non-zero on any missing object.

---

## Tests added (tSQLt, `tests/sql/TestClass.aDBA.sql`)
* `test process_remediations proc exists`
* `test dispatch threads params into queue descriptor` — `$.params` carries every typed target.
* `test dispatch to worker binds threaded params` — full thread: dispatch builds `$.params`,
  worker binds `object_name` into the template output.
* `test breach to dispatch is idempotent` — a sustained J1 breach dispatches **once**, not every sweep.
* `test F1 breach with no live blocker does not dispatch` — fail-safe.
* `test F1 context carries all kill_blocker guard facts` — full guard-fact context passes all
  four guards and threads `blocker_spid`.
* `test config seeds expected non-secret keys` — extended to the new config keys.

Build: green on .NET 8 (`dotnet build sql/aDBA.Database.sqlproj -c Release`).
Installer + verify: PSScriptAnalyzer-clean. Secret-scan gate: clean.
