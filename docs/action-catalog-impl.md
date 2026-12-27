# Remediation action catalog — content (OPERATIONAL_CANON §2 / ADR-005 / ADR-011)

This is the **content** layer of the remediation engine: every `action_code` the v1
check catalog (`adba.check_meta`) references is a fully-defined `adba.action_catalog`
row — its safety **tier**, **maintenance-window** gating, **guard set**, **reversibility**
(how the undo is captured), **per-platform availability** (ADR-011), default thresholds,
and a **real, parameterised `script_template`** that `adba.usp_remediation_worker` executes.

The engine *structure* (dispatch → window → guards → worker → audit) is described in
[remediation-engine-impl.md](remediation-engine-impl.md). This document covers the canon §2
actions, the **guard bodies and the template SQL**.

> **THIS CODE RUNS AGAINST PRODUCTION via the worker. Safety is paramount.** Every template
> is committed, code-reviewed, parameterised T-SQL — never free text from a check. See
> [Injection safety](#injection-safety) and [Reversibility](#reversibility).

## The catalog (canon §2)

| action_code | tier | window | guards | reversible | box/ec2/mi | template summary |
|---|---|---|---|---|---|---|
| `update_statistics` (J1) | SAFE_AUTO | yes | — | capture (note) | ✅/✅/✅ | sampled `UPDATE STATISTICS` on one object; captures prior stats `modification_counter` snapshot |
| `cycle_errorlog` | SAFE_AUTO | yes | — | no | ✅/✅/✅ | `EXEC sp_cycle_errorlog` (additive, no undo) |
| `clear_single_plan` (E2) | SAFE_AUTO | no | — | no | ✅/✅/✅ | `DBCC FREEPROCCACHE(@plan_handle)` — **single handle only**, THROWs on NULL (never instance-wide) |
| `run_backup` (B1/B2) | SAFE_AUTO | yes | free space, checked in the procedure | no (additive) | ✅/✅/✅ | `adba.usp_run_backup`: B1 → full `COPY_ONLY` (`TO DISK`, or `TO URL` on MI); B2 → `BACKUP LOG` (refused on MI) |
| `run_checkdb` (C1) | SAFE_AUTO | yes | — | no (read-only) | ✅/✅/✅ | `DBCC CHECKDB(...) WITH NO_INFOMSGS` — no repair clause => cannot modify data |
| `retry_job` (G1) | SAFE_AUTO | no | — | no | ✅/✅/✅ | `msdb.dbo.sp_start_job @job_name`, at most once in 24 hours, and only for aDBA's own jobs and those you name in `retry_job_names`; refuses if already running. `success` means the job started: G1 shows whether it then worked |
| `kill_blocker` (F1) | SAFE_AUTO **(guarded)** | no | app_allowlist, victim_count, not_system, small_rollback | session-level (capture) | ✅/✅/✅ | re-validates user spid (>50) then `KILL`; captures blocker session/login/program first |
| `index_rebuild` (J2) | APPROVAL | yes | — | capture (pre-DDL def) | ✅/✅/✅ | `ALTER INDEX REBUILD`; captures prior index definition (name/type/fill_factor) |
| `grow_file` (D1) | APPROVAL | no | — | capture (prior size) | ✅/✅/❌ | `ALTER DATABASE MODIFY FILE (SIZE=)`, **grow-only**; captures prior size; N/A on MI (managed storage) |
| `fix_config_drift` (H1) | APPROVAL | yes | — | capture (old values) | ✅/✅/✅ | `adba.usp_fix_config_drift`: MAXDOP 0 → CPUs per NUMA node, at most 8; cost threshold 5 → 50; auto-shrink and auto-close off; page verify `CHECKSUM`. Values somebody has chosen are left alone. Refuses if another server setting is waiting to be applied |
| `remove_crash_dumps` (D4) | APPROVAL | no | — | no | ✅/✅/❌ | `adba.usp_crash_dumps`: deletes dumps older than 7 days, always keeping the newest two |
| `repair_corruption` (C2) | APPROVAL **+ always pages a human** | no | — | no | ✅/✅/❌ | **never auto** — template THROWs on the unattended path; real REPAIR only via approved-execution path; N/A on MI |

Tiers come straight from canon §2. The SAFE-AUTO line (incl. guarded `kill_blocker` on by
default, Decision D2) is the canon's. Seeded idempotently in
`sql/Scripts/PostDeploy/Seed.RemediationEngine.sql` via `MERGE … WHEN NOT MATCHED BY TARGET`
— an operator's edits to an existing row are **never overwritten** on re-publish.

## Parameter contract (worker ↔ template)

`adba.usp_remediation_worker` reads a small JSON descriptor off the action queue
(`dbo.sqlwatch_meta_action_queue`, `action_exec_type='ADBA_REMEDIATE'`) and executes the
catalog `script_template` via `sys.sp_executesql` against a **fixed, typed parameter
contract** — the worker **never concatenates a value into the template**:

```
@sql_instance varchar(32), @database_name sysname, @schema_name sysname,
@object_name sysname, @index_name sysname, @file_name sysname, @job_name sysname,
@new_size_mb int, @blocker_spid int, @blocker_login_time datetime, @plan_handle varbinary(64),
@before_snapshot nvarchar(max) OUTPUT, @after_snapshot nvarchar(max) OUTPUT
```

Per-action targets come from the dispatcher's descriptor `$.params` object (sourced from the
trigger context), parsed with `JSON_VALUE` into typed local variables and **bound** as
parameters. A template ignores params it does not use.

## Injection safety

Defense in depth — there is no path from an untrusted value to executable SQL:

1. **Scalars are bound, never concatenated.** `@new_size_mb`, `@blocker_spid`, `@plan_handle`
   etc. are strongly typed (`int`, `varbinary(64)`) and passed as `sp_executesql` parameters.
   `@plan_handle` is parsed from a hex string with `TRY_CONVERT(varbinary(64), …, 1)` — no
   string is ever built from it.
2. **Identifiers are `QUOTENAME()`'d** before any dynamic use (`update_statistics`,
   `index_rebuild`, `grow_file`, and `adba.usp_run_backup`). Cross-database execution uses the
   parameterised `QUOTENAME(@database_name) + N'.sys.sp_executesql'` form, with the inner
   call itself parameterised. `UPDATE STATISTICS` and `ALTER INDEX` run there as `dbo`, so a DDL
   trigger in that database cannot use the rights of the worker job's owner.
3. **`KILL` uses a validated integer only.** `kill_blocker` range-checks `@blocker_spid > 50`
   and re-confirms it is a user session with the login time that was reported (SQL Server reuses
   session numbers) and still blocks another, then builds `KILL <int>` from
   the typed integer (a `CAST` of an `int`, never a string) — it cannot inject.
4. **`clear_single_plan` can never go instance-wide.** It THROWs if `@plan_handle IS NULL`,
   and `DBCC FREEPROCCACHE(@plan_handle)` takes the handle as a parameter — there is no code
   path to a cache-wide flush.
5. **Backup paths are bound, not built as code.** `run_backup` reads the destination from
   `adba.config` (operator-set, config-as-data — *not* a check value) and passes it as a bound
   `@f` parameter; the database name is `QUOTENAME`'d. Missing destination =>
   THROW (fail safe, never guesses a path).

The tSQLt suite asserts these heuristics (`test templates are injection safe`).

## Reversibility

Reversible actions write their **undo payload into `@before_snapshot` (OUTPUT)** so the
append-only `adba.remediation_audit.before_snapshot` carries the rollback evidence:

- `update_statistics` — captures the prior stats `modification_counter`/`rows`/`last_updated`
  JSON (a stats refresh has no destructive undo; the snapshot is the audit record).
- `index_rebuild` — captures the **pre-DDL index definition** (name, type_desc, fill_factor,
  is_disabled) before the rebuild.
- `grow_file` — captures the **prior file size (MB)**; the action is **grow-only** (a shrink
  back is a *separate* approval, never automatic) and THROWs if asked to shrink.
- `kill_blocker` — captures the blocker's `session_id`, `login_name`, `program_name`,
  `host_name`, status and open-tran count before the `KILL` (session-level only: the victims
  resume; the killed session's own transaction rolls back).

Non-reversible/additive actions (`cycle_errorlog`, `run_backup`, `run_checkdb`, `retry_job`,
`clear_single_plan`) record an after-snapshot but capture no undo; `repair_corruption` is
never run unattended at all. `is_reversible` + `rollback_capture` on each row document this,
and the worker seeds `before_snapshot` with `{"is_reversible": …}` linkage as a fallback.

## Guards (kill_blocker)

The full canon guard set is **authored** in `adba.usp_guard_evaluate` (previously only
`small_rollback` was worked). Each reads live facts from the dispatcher `@context` JSON and
tunables from `adba.guard_definition.config_json`:

| guard | passes when | fails safe when |
|---|---|---|
| `app_allowlist` | `$.blocker_app` ∈ config `allowed_apps` | app unknown **or allowlist empty** |
| `not_system` | not flagged system, spid > 50, app not in `deny_programs` | app unknown / system spid / denied program |
| `victim_count` | `$.victim_count ≥ min_victims` **and** `$.block_seconds ≥ min_block_seconds` | either fact missing or below threshold |
| `small_rollback` | open-tran `$.log_bytes ≤ max_rollback_log_bytes` | bytes/threshold unknown |

**Any** guard fail (or any uncertainty) makes `usp_guard_evaluate` return `@all_passed = 0`,
and the dispatcher **downgrades the action to APPROVAL** — it never runs `kill_blocker`
unattended on incomplete evidence. Disabled or unregistered guards also fail safe.

## Platform availability (ADR-011)

- `run_backup` is available on **box/EC2/MI**; `adba.usp_run_backup` branches on
  `SERVERPROPERTY('EngineEdition') = 8` (Azure SQL MI) to use `BACKUP … TO URL COPY_ONLY`
  instead of `TO DISK` — the `backup` provider abstraction from ADR-011 §(b)4.
- `grow_file` is **unavailable on MI** (`available_mi = 0`): MI storage is platform-managed,
  files auto-grow within the managed reserve.
- `repair_corruption` is **unavailable on MI** (`available_mi = 0`): corruption auto-repair is
  structurally impossible on PaaS — reinforcing "corruption = APPROVAL + page a human"
  everywhere (ADR-011 §(d) ADR-005 amendment).
- `index_rebuild` **is** available on MI (`ALTER INDEX` is supported there) — corrected from
  the placeholder which had it disabled on MI.

An action whose platform flag is 0 is never dispatched to that platform.

## Tests

`tests/sql/TestClass.aDBA.sql` (tSQLt) adds, alongside the existing engine tests:

- `test action_catalog has every canon action at correct tier` — completeness: all 10 canon
  §2 actions present at the right tier; every `check_meta.action_code` resolves.
- `test action_catalog window gating matches canon` — in-window actions flagged; `kill_blocker`
  is not window-gated.
- `test kill_blocker carries full guard set` — all four guards present and registered.
- `test action_catalog reversibility capture is coherent` — reversible ⇒ has `rollback_capture`;
  `index_rebuild`/`grow_file` reversible; `repair_corruption` not.
- `test repair_corruption is approval and never auto` — APPROVAL tier, template THROWs, MI-disabled.
- `test action_catalog platform availability matches ADR011` — backup branches for MI;
  grow_file MI-off; index_rebuild MI-on.
- `test templates are injection safe` — no instance-wide FREEPROCCACHE; single-plan guard;
  QUOTENAME on identifier-touching templates; spid range check.
- `test guard bodies pass and fail safe` — all four guards pass on good context and fail on
  bad/missing facts.
- `test worker binds params and captures snapshots` — the worker binds `$.params` and records
  before/after snapshots.

Validated locally against SQL Server 2019 (LocalDB): DACPAC publishes (post-deploy seed runs),
every template executes against real objects, every safety refusal fires, and the full tSQLt
suite is **40/40 green**.
