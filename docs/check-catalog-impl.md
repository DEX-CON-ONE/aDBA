# v1 Check Catalog — implementation (domains A–N)

> Implements the authoritative catalog in [`docs/OPERATIONAL_CANON_v1.md`](OPERATIONAL_CANON_v1.md) §1,
> extended 2026-07 with domains K–N: security defaults, SQL Server 2025 features, patch currency
> and Fabric mirroring.
> This is aDBA's **detection brain**: 37 health checks across domains A–N, wired to the
> vendored SQLWATCH check engine and (for the adaptive checks) to the ADR-012 dynamic-threshold
> subsystem. See also ADR-005 (remediation), ADR-006 (proactive loop), ADR-012 (adaptive thresholds).

## Architecture (reuse, don't reinvent)

Each check is **two rows** that the engine and aDBA join by `check_id`:

| Layer | Table | Carries |
|-------|-------|---------|
| Vendored engine | `dbo.sqlwatch_config_check` | the detection **query**, static warn/crit guard-rails, frequency, enabled. Evaluated by `dbo.usp_sqlwatch_internal_process_checks` (scheduling, comparison, flapping, action dispatch — all reused). |
| aDBA sidecar | `adba.check_meta` | canon ref/domain, **severity**, **escalation tier** (canon §3), **is_adaptive** + **adaptive_metric_key** (ADR-012), linked **action_code** (canon §2). |

Read surface: **`adba.vw_check_catalog`** joins both and surfaces the current per-instance
dynamic warn/crit (via `adba.vw_metric_threshold`) next to the static guard-rail.

### Reserved negative check_id range
Shipped checks use **negative `check_id`s (-101..-137)** so a future SQLWATCH re-vendor — or an
operator authoring positive-id checks — never collides. `dbo.sqlwatch_config_check.check_id` is an
IDENTITY whose after-insert trigger `trg_sqlwatch_config_check_negative_id` *blocks* manual negative
inserts (an operator guard). The shipped-check seed is the sanctioned exception: it
`DISABLE`s that one guard trigger, `SET IDENTITY_INSERT ON`, MERGEs the reserved ids, then restores
both. The meta-maintenance trigger stays enabled so `dbo.sqlwatch_meta_check` (which the engine
INNER JOINs) is populated for every check.

### Detection-query contract
The engine runs each `check_query` via `sp_executesql … @output decimal(28,5) OUTPUT`, so each query
**assigns one scalar to `@output`**. Queries read **live DMVs / msdb** so the measured value is
real-time and correct on Box / EC2 / Azure SQL MI.

- **Static (⛳)** checks carry the canon static guard-rails directly in `check_threshold_warning/critical`.
- **Adaptive (✅)** checks call `adba.usp_metric_check`, which compares the live value with the
  thresholds in force and returns a **normalized breach score**:
  `1.0` = beyond crit, `0.5` = beyond warn, `0.0` = OK. The vendored comparator then uses the
  fixed thresholds `critical = '>=1'`, `warning = '>=0.5'`. This keeps the dynamic maths in the
  ADR-012 function and the engine comparison trivial. Until a baseline is mature the check
  stays silent, except E3 and F1 (fixed floor) and D1 and D2 (pinned); see
  `adaptive-thresholds-impl.md`.

### Adaptive wiring (ADR-012)
`adba.check_meta.adaptive_metric_key` → a row in `adba.baseline_metric` (seeded by
`Seed.BaselineMetric.sql`). `adba.usp_baseline_refresh` computes rolling baselines into
`adba.metric_baseline`; `adba.ufn_dynamic_threshold` turns a baseline into warn/crit clamped to the
canon **static floor/ceiling guard**; `adba.vw_metric_threshold` is the read surface for reports. Recoverability/integrity/availability checks (A, B, C, jobs, config) stay **static** —
"no backup in 25h" is wrong everywhere regardless of workload.

### Escalation tier
`adba.check_meta.escalation_tier` is set from the canon §3 mapping via the single-source TVF
`adba.ufn_severity_to_tier` (Info→digest, Warning→chat+email, Critical→page, Emergency→dual page),
so a shipped row's tier always equals its severity's canonical tier (a tSQLt test enforces this).

## Catalog table

| Canon | id | Detection query (summary) | Threshold (static / adaptive) | Sev | Tier | Action (canon §2) |
|-------|----|---------------------------|-------------------------------|-----|------|-------------------|
| A1 | -101 | `dm_os_sys_info` reachable? | static `>=1` (unreachable) | Emergency | Emergency | — |
| A2 | -102 | count user DBs `state_desc <> ONLINE` | static `>=1` | Critical | Critical | — |
| B1 | -103 | worst full-backup age (h), `msdb..backupset` D | static `>25` / `>49` | Critical | Critical | run_backup (SAFE_AUTO) |
| B2 | -104 | worst log-backup age (h), FULL recovery, type L | static `>2` / `>4` | Critical | Critical | run_backup (SAFE_AUTO) |
| B3 | -105 | `backupset.is_damaged` in 7d | static `>=1` | Critical | Critical | — |
| C1 | -106 | worst `LastGoodCheckDbTime` age (d) | static `>7` / `>14` | Warning | Warning | run_checkdb (SAFE_AUTO) |
| C2 | -107 | `suspect_pages` (823/824/825) count | static `>=1` | **Emergency** | Emergency | repair_corruption (APPROVAL + page) |
| D1 | -108 | min free-space % in DB files | `db_free_space_pct`, **pinned** 20% / 10% | Critical | Critical | grow_file (APPROVAL) |
| D2 | -109 | min OS-volume free %, `dm_os_volume_stats` | `volume_free_space_pct`, **pinned** 15% / 7% | Critical | Critical | — (growing a file would make it worse) |
| D3 | -110 | tempdb reserved bytes, `dm_db_file_space_usage` | **adaptive** `tempdb_used_bytes` | Warning | Warning | — |
| E1 | -111 | PAGELATCH wait time, `dm_os_wait_stats` | **adaptive** `wait_rate_pagelatch_ms` | Warning | Warning | — |
| E2 | -112 | worst avg query elapsed, `dm_exec_query_stats` | **adaptive** `proc_avg_duration_us` | Warning | Warning | clear_single_plan (SAFE_AUTO) |
| E3 | -113 | Page Life Expectancy, perf counters | **adaptive** `ple_seconds` (floor 300) | Warning | Warning | — |
| F1 | -114 | longest blocked-task wait (ms), `dm_os_waiting_tasks` | **adaptive** `lead_blocker_seconds` (floor 30000ms) | Warning | Warning | kill_blocker (SAFE_AUTO guarded) |
| F2 | -115 | deadlock counter, perf counters | **adaptive** `deadlock_rate` | Warning | Warning | — |
| G1 | -116 | jobs whose last run failed, in the last 24h, `sysjobhistory` | static `>=1` | Warning | Warning | retry_job (SAFE_AUTO) |
| G2 | -117 | longest running job (s), `sysjobactivity` | **adaptive** `job_run_duration_s` | Warning | Warning | — |
| H1 | -118 | best-practice deviations count (MAXDOP, cost threshold, auto-shrink/close, page-verify) | static `>=1` / `>=3` | Warning | Warning | fix_config_drift (APPROVAL) |
| J1 | -119 | worst stats `modification_counter`, `dm_db_stats_properties` | **adaptive** `stats_mod_ratio` | Warning | Warning | update_statistics (SAFE_AUTO) |
| J2 | -120 | worst index frag %, `dm_db_index_physical_stats` | **adaptive** `index_frag_pct` | Warning | Warning | index_rebuild (APPROVAL) |
| J3 | -121 | top missing-index `avg_user_impact` | **adaptive** `missing_index_impact` | Info | Info | — (advisory) |
| K1 | -122 | nearest cert expiry, `master.sys.certificates` | static `>=0.5` / `>=1` (score) | Warning | Warning | — (detection-only) |
| K2 | -123 | Force Encryption off, `adba.usp_network_encryption` | static `>=1` | Warning | Warning | — (detection-only) |
| K3 | -124 | self-signed TLS cert in use, `adba.usp_network_encryption` | static `>=1` | Warning | Warning | — (detection-only) |
| K4 | -125 | weak-auth posture score, SERVERPROPERTY + `sys.sql_logins` | static `>=1` / `>=2` (score) | Warning | Warning | — (detection-only) |
| L1 | -126 | user DBs off optimized locking, `sys.databases` (**ver17+ gated**) | static `>=0.5` / `>=1` | Info | Info | — (advisory) |
| L2 | -127 | tempdb RG limits/violations (**ver17+ gated**) | static `>=0.5` / `>=1` | Warning | Warning | — (detection-only) |
| L3 | -128 | `PREVIEW_FEATURES` on in the current (aDBA connection) DB, `database_scoped_configurations` | static `>=1` (count) | Warning | Warning | — (detection-only) |
| M1 | -129 | CUs behind shipped reference, SERVERPROPERTY + `adba.cu_reference` | static `>=1` / `>=4` (count) | Warning | Warning | — (detection-only) |
| N1 | -130 | Fabric-mirroring change-feed errors, `sys.dm_change_feed_errors` (**ver17+ gated, per mirrored DB**) | static `>=0.5` / `>=1` | Warning | Warning | — (detection-only) |
| B4 | -131 | Days since a test restore passed, `adba.vw_restore_test_status` | static `>60`; a failed test scores 9999 | Critical | Critical | — (detection-only) |
| I1 | -132 | Restart (1) or failover (2) in the last hour, `adba.availability_event` | static `>=1` / `>=2` | Warning | Warning | — (detection-only) |
| I2 | -133 | Cluster nodes and witnesses not up, `adba.vw_cluster_member` | static `>=1` (count) | Critical | Critical | — (detection-only) |
| I3 | -134 | Availability group copies partly healthy (1) or unprotected (2), `adba.vw_replica_database` | static `>=1` / `>=2` | Critical | Critical | — (detection-only) |
| I4 | -135 | Seconds the slowest copy is behind, `adba.vw_replica_database` | static `>300` / `>900` | Warning | Warning | — (detection-only) |
| A3 | -136 | Crash dumps SQL Server wrote in the last 7 days, `adba.usp_crash_dumps` | static `>=1` / `>=3` (count) | Critical | Critical | — (detection-only) |
| D4 | -137 | GB of old crash dumps that can be removed, `adba.usp_crash_dumps` | static `>5` / `>20` | Warning | Warning | remove_crash_dumps (APPROVAL) |

## Test restores (B4)

`adba.usp_test_restore` restores a copy of a database from its newest full backup, whichever tool
took it, runs `DBCC CHECKDB` on the copy, records the result in `adba.restore_test` and drops the
copy. It is **off by default**, because it needs disk space and time. Switch it on with:

```sql
UPDATE adba.config SET config_value = N'true', modified_utc = SYSUTCDATETIME() WHERE config_key = N'restore_test_enabled';
```

The `aDBA - RestoreTest` job then works through the databases each night, longest wait first. To
test one database now: `EXEC adba.usp_test_restore @database_name = N'Sales';`

| `adba.config` key | Default | Meaning |
|---|---|---|
| `restore_test_every_days` | 30 | When a database is due again |
| `restore_test_max_minutes` | 120 | No further test starts after this many minutes in one night |
| `restore_test_max_gb` | 200 | Larger databases are skipped and listed in the report as a gap |
| `restore_test_folder` | empty | Where the copy goes; empty = the default data folder |
| `job_restoretest_daily_time` | 0230 | Start time; run the installer again after changing it |

Limits: only full backups on disk or a share are tested. Differential and log backups are not
replayed. Azure SQL Managed Instance is not supported. The copy is always named
`aDBA_restore_test`; if a database with that name exists that aDBA did not make, it is left alone
and the run stops.

## Crash dumps (A3 and D4)

SQL Server writes a dump each time it crashes or hits a serious internal error, and never removes
one. On Linux a single dump can be several GB, so repeated crashes fill the disk. A3 reports new
dumps: read the error log around the time of each. D4 reports the space old ones use and asks for
approval to delete them. The clean-up keeps every dump from the last 7 days and the newest two
of any age. Only `SQLDump<number>.mdmp/.txt/.log` files and, on Linux, `core.sqlservr.<date and
time>.<process number>` directly in the error log folder count. Dumps sent to another folder are not seen. Managed Instance reads 0.

## Failover checks (I1 to I4)

They read 0 on a stand-alone server, apart from I1, which also reports restarts there. See
[Failover clusters and availability groups](CLUSTERS.md).

## Catalog extension (2026-07): domains K–N

**All nine new checks are static (no adaptive baseline),
detection-only (`action_code` NULL) — none has an automatic fix.** Each
detection query was verified against a named, documented DMV/catalog surface (Microsoft Learn,
checked 2026-07) before being seeded; nothing here is guessed or invented. Two things were
left out because SQL Server offers no reliable way to detect them — see "Cut / not shipped" below.

### Domain K — security defaults

- **K1 Certificate expiry** — `master.sys.certificates.expiry_date`, cross-applied through
  `adba.ufn_cert_expiry_score` (unit-tested breach/warn/OK/NULL paths). Scoped to certificates
  bound to an actual endpoint (mirroring/service-broker) or non-`##`-system certs, so it doesn't
  flag internal SQL Server machine certs nobody manages.
- **K2 Forced encryption off** and **K3 Self-signed TLS certificate** — both read
  `adba.usp_network_encryption`. On Windows that is `SuperSocketNetLib` in `sys.dm_server_registry`.
  On Linux that view has no network rows, so it reads `forceencryption` and `tlscert` from
  `/var/opt/mssql/mssql.conf`. K3 fires when no certificate is set, because SQL Server then uses the
  self-signed one it made itself. Both run on box and EC2 editions only: Managed Instance enforces
  TLS at the platform layer. If the settings cannot be read, neither check makes a claim.
- **K4 Weak authentication mode** — `SERVERPROPERTY('IsIntegratedSecurityOnly')` (mixed-mode) +
  `sys.sql_logins` (built-in `sa`, `principal_id = 1`, enabled), scored via
  `adba.ufn_auth_mode_score` (unit-tested 0/1/2 paths). **Deliberately NOT scored**: `sa`
  merely renamed-but-disabled (cosmetic CIS check, would flag every instance forever) and
  per-login password-policy posture (login-count-dependent noise) — both out of the
  deterministic v1 cut.

### Domain L — modern-features posture (version-gated, SQL Server 2025 / ver17+)

Every detection query nests its ver17-only DMV/column read
inside `sys.sp_executesql` behind a `TRY_CONVERT(int, SERVERPROPERTY('ProductMajorVersion')) >= 17`
gate, so the OUTER batch always compiles and parses on SQL Server 2016–2022 — an older instance
takes the `IF` false branch and returns a clean `0` (OK/not-applicable), never a check error
(verified: `tests/sql/TestClass.aDBA.sql` `[test version and edition gated checks never error pre gate]`).

- **L1 Optimized locking not enabled** — `sys.databases.is_optimized_locking_on` (confirmed
  real ver17+ column). Advisory-only (`Info` severity): optimized locking requires ADR +
  RCSI + compat level 160/170 as prerequisites, so "not enabled" can be a deliberate choice,
  not a defect — the check surfaces the opportunity, it does not judge.
- **L2 tempdb Resource Governor space governance** — `sys.dm_resource_governor_workload_groups
  .total_tempdb_data_limit_violation_count` (actual error-1138 violations since restart/stats
  reset → critical) and `sys.resource_governor_workload_groups.group_max_tempdb_data_mb` /
  `group_max_tempdb_data_percent` plus `sys.resource_governor_configuration.is_enabled` (no
  limits configured at all → warning, as the feature is off by default).
- **L3 Preview features enabled (current database)** — `sys.database_scoped_configurations` row
  `PREVIEW_FEATURES = ON` in the CURRENT (aDBA connection) database (gates vector/DiskANN indexes,
  AI functions, Change Event Streaming — Microsoft: "not supported for production"). A plain,
  non-dynamic, same-database read — no cross-DB access at all.

  **Found the hard way, via CI bisection across seven throwaway draft PRs:** an earlier draft
  answered this per-DB across the whole instance (cursoring `sys.databases`, reading each
  database's `sys.database_scoped_configurations` via the same
  `QUOTENAME(@db) + N'.sys.sp_executesql'` cross-DB pattern that works for D1/J1/J2/N1). CI's
  tSQLt run kept failing on an unrelated-looking test
  (`usp_sqlwatch_internal_process_checks` doomed-transaction, error 3930/3931, "cannot support
  operations that write to the log file") no matter how the cross-DB mechanism was simplified —
  even a *current-database-only, fully non-dynamic* rewrite of L3 still failed identically.
  The actual cause: **`sys.database_scoped_configurations.value` is `sql_variant`** and mixes
  ints (`MAXDOP`), bits (`PARAMETER_SNIFFING`, `IDENTITY_CACHE`, …) and other types across its
  rows. `CONVERT(int, value)` inside a `WHERE name = 'PREVIEW_FEATURES' AND CONVERT(int,
  value) = 1` is **not guaranteed to short-circuit** after the `name` predicate — the optimizer
  can apply the `CONVERT` to every row — so it can throw on an unrelated row's non-numeric
  value. Under `XACT_ABORT ON` (tSQLt's per-test transaction wrapper) that throw **dooms the
  whole transaction even though L3's own `TRY/CATCH` caught it**, and the doom persists for
  every later statement in the batch. Fixed with `TRY_CONVERT` (never throws) applied only to
  the single `sql_variant` value resolved for the `PREVIEW_FEATURES` key via a scalar subquery —
  no other row's value is ever converted. **Cross-DB access was never actually the problem**
  (the bisection's early conclusion was wrong); L3 stays scoped to the current database anyway
  as the simpler, still-honest design (it was never part of the D1/J1/J2 per-DB fan-out system).

### Domain M — CU currency

- **M1 Cumulative Update currency** — `SERVERPROPERTY('ProductMajorVersion')` +
  `SERVERPROPERTY('ProductUpdateLevel')` compared against `adba.cu_reference`
  (`sql/Tables/adba.cu_reference.sql`) via `adba.ufn_cu_lag`. **Honest-data contract**: this is a
  **static seed refreshed with every aDBA release** (`Seed.CuReference.sql`) — aDBA never calls
  home and makes no claim about CUs shipped after the seed's `reference_date`. A major version
  with no row (uncatalogued, or a future major released between aDBA releases) always reads
  `0` — no guess. `ProductUpdateLevel` strings (`'CU25'`, `'RTM'`) are the comparison key,
  deliberately not exact build numbers (stable, human-readable, avoids a fragile build matrix).

### Domain N — Arc / Fabric-mirroring health

- **N1 Change-feed / Fabric-mirroring errors** — gated on `ProductMajorVersion >= 17`.
  `sys.databases.is_data_lake_replication_enabled` (the enablement flag) and
  `sys.dm_change_feed_errors` are both **SQL Server 2025 (ver17)** surfaces — confirmed the hard
  way: an earlier revision of this check gated on `>= 16` (SQL Server 2022), and the CI tSQLt run
  against a real SQL Server 2022 container failed with `Invalid column name
  'is_data_lake_replication_enabled'` even though the read sat inside an `IF @major >= ...`
  runtime branch, because a **direct (non-dynamic) reference to a real catalog view/DMV binds
  its column list at PARSE time**, before the branch is ever evaluated — the same class of
  pitfall L1/L2 already avoid by nesting their ver17+ reads inside a string literal passed to
  `sys.sp_executesql` (deferred parsing). N1 now does the same: both the enablement scan and the
  per-DB change-feed read run through `sp_executesql`, and the gate was corrected to `>= 17`.
  Enablement signal is `sys.databases.is_data_lake_replication_enabled = 1` (the only
  *documented* enablement column found on Microsoft Learn — the earlier draft also referenced a
  plausible-sounding `is_change_feed_enabled` column that **does not exist**; a regression test,
  `[test N1 evaluates OK with no mirrored database]`, asserts the query never references it).
  `sys.dm_change_feed_errors` is additionally a **database-scoped DMV**, so — same cross-DB
  lesson as D1/J1/J2 (`docs/check-catalog-impl.md` "Detection-query contract") — it cannot be
  read from the product-DB context via a 3-part name; the check cursors the mirrored databases
  (via a table variable populated by the dynamic enablement scan) and executes inside each one's
  own context via `QUOTENAME(@db) + N'.sys.sp_executesql'`, fail-quiet per DB on `TRY/CATCH` (an
  unreadable/mid-drop database cannot false-breach the whole instance). No mirrored database
  present, or pre-ver17 → clean OK.

### Cut / not shipped (verified undetectable or already covered)

- **Arc agent presence/licensing (PAYG vs SA)** — Arc connectivity is a **host/OS-level**
  fact (the `azcmagent`/extension state lives outside SQL Server entirely) with no SQL Server
  DMV or catalog-view surface. Per the source-only, engine-side constraint this catalog operates
  under, there is **no honest way to detect Arc enrolment from T-SQL alone** — shipping a check
  here would mean guessing from indirect signals (e.g. presence of Arc-created logins), which is
  not deterministic. **Cut, not placeholder-shipped**: no `N2` row exists. Revisit only if/when
  aDBA gains a host-side agent component (a materially different architecture, out of scope here).
- **TLS 1.3 protocol-version detection** — the negotiated TLS version of a connection is exposed
  per-session via `sys.dm_exec_connections.protocol_type`/`encrypt_option`, but **not the TLS
  *version***; there is no documented DMV column reporting the protocol version negotiated
  (TLS 1.0/1.1/1.2/1.3). K2 (Force Encryption) and K3 (self-signed cert) are shipped instead —
  the two TLS-adjacent facts that genuinely are DMV/registry-exposed. A dedicated TLS-1.3-vs-legacy
  check is **not shipped** rather than approximated.

## Domain L / N applicability note

L1/L2/L3 and N1 are **version-gated advisories**, not defects on ineligible instances: a SQL
Server 2019/2022 box legitimately has no optimized-locking/tempdb-RG/PREVIEW_FEATURES/change-feed
surface to report on, and the shipped queries reflect that as OK rather than "not applicable" text
(the vendored engine's check contract returns one numeric scalar, not a status enum).

## Remediation links (canon §2)

`adba.check_meta.action_code` references `adba.action_catalog` (seeded by `Seed.RemediationEngine.sql`).
The dispatcher `adba.usp_remediation_dispatch` resolves tier, window, and guards. SAFE-AUTO actions
run unattended inside a maintenance window behind their guard set; a guard failure **downgrades** to
APPROVAL. The kill-blocker guard set is `app_allowlist, small_rollback, victim_count, not_system`
(Decision D2: guarded kill-blocker on by default). The list of allowed programs ships empty, so
aDBA asks a person until you add one. `repair_corruption` is APPROVAL-only and always
pages a human (never auto-repair).

## Adaptive baseline metrics

`Seed.BaselineMetric.sql` registers the metrics the ✅ checks consume. Each carries a canon static
floor/ceiling guard so a sparse/young baseline can never emit an absurd threshold. The baseline and
the check use the same formula (`adba.usp_metric_value`), so they always hold the same unit.

## Idempotency & operator safety

Both seeds are MERGE-based and run on every publish. They refresh the **shipped** definition but
**never overwrite an operator-edited row** (`user_modified = 1` on either side). No secrets, no
instance-specific environment values, no CLR, TRUSTWORTHY OFF — every detection query is read-only.

## Tests (`tests/sql/TestClass.aDBA.sql`)

- catalog completeness vs canon (exactly the A1..N1 set, all in the negative-id range, count 30);
- every shipped check has a vendored `sqlwatch_meta_check` row (else the engine skips it);
- adaptive checks reference a registered `baseline_metric` and resolve through `ufn_dynamic_threshold`; static checks carry a static critical guard-rail;
- stored `escalation_tier` matches the canon §3 `ufn_severity_to_tier` mapping (+ C2=Emergency, J3=Info endpoints);
- `check_meta.action_code` resolves to a real `action_catalog` row (+ J1→update_statistics, F1→kill_blocker, C2→repair_corruption);
- a representative check (A2) **evaluates** through the engine contract (`sp_executesql @output OUTPUT`) to a non-null scalar;
- `vw_check_catalog` exposes a row per shipped check.

### Catalog-extension tests (K–N)

- `[test K1 cert expiry score breach and OK paths]` — `ufn_cert_expiry_score` expired/≤30d/≤90d/OK/NULL;
- `[test K4 auth mode score breach and OK paths]` — `ufn_auth_mode_score` 0/1/2 combinations;
- `[test M1 cu lag breach current and unknown version paths]` — `ufn_cu_lag` behind/current/ahead-of-seed/RTM/uncatalogued-major;
- `[test version and edition gated checks never error pre gate]` — K2/K3 shipped query text gates on `EngineEdition`, L1/L2/N1 gate on `ProductMajorVersion` (L3 is exempt — its surface degrades to an empty result pre-2025 rather than an invalid reference), and L1 (representative) evaluates to a non-null scalar on the test instance regardless of its real version;
- `[test N1 evaluates OK with no mirrored database]` — evaluates the shipped N1 query end-to-end, asserts it never references the non-existent `is_change_feed_enabled` column, and reads OK (0) with no Fabric-mirrored database present.
