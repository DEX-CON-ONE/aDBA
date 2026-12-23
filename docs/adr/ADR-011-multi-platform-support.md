# ADR-011 — Multi-platform support (Azure SQL DB/MI, AWS RDS/EC2) via capability flags + provider abstractions

- Status: **Accepted** for direction and phasing (§e). Partly implemented: the code has Managed Instance paths, and the RDS and Azure SQL Database phases have not started. See the open questions at the end
- Date: 2026-06-27
- Source: [R5](../research/R5-platform-support.md); supersedes the single-platform assumption baked into `docs/ARCHITECTURE.md` §0–§9 and ADR-001..010.

## Context

The baseline design (`ARCHITECTURE.md`, ADR-001..010) was written for **box / on-prem SQL Server 2022**. It assumes, as universally available: SQL Agent (scheduling), Service Broker (async worker), Database Mail (email), `BACKUP DATABASE` we issue ourselves, a `sysadmin`-grade login, a **host-resident signed PowerShell sender** with an OS credential store, host/OS metrics via DMV+WMI, and a single DACPAC that **bakes DB-level options** (`RECOVERY SIMPLE`, RCSI, `ENABLE_BROKER`, `TRUSTWORTHY OFF`).

aDBA should also run on **Azure SQL Managed Instance**, **AWS EC2-hosted SQL Server**, **AWS RDS for SQL Server**, and **Azure SQL Database** (single/elastic). R5 establishes that several baseline assumptions are *illegal or impossible* on the PaaS targets. The hardest is **Azure SQL Database**: it simultaneously removes SQL Agent, Service Broker, Database Mail, `BACKUP`, linked servers/cross-DB, server-scoped DMVs, `xp_cmdshell`/CLR, the OS host, **and** `sysadmin` — it removes the *instance* as a thing aDBA can act on. AWS RDS is second-hardest (no `BACKUP DATABASE`, no `sysadmin`, no OS, RDS-specific backup procs) but keeps SQL Agent and a real instance.

This ADR establishes the **strategy** for multi-platform support: keep **one schema + one engine**, introduce **platform capability flags + provider abstractions** at the load-bearing seams, and make **agent-runtime location (in-host vs external)** the primary fork. It is the umbrella decision; it **lists** the existing ADRs that must be amended but does **not** rewrite them here (each is a separate follow-up).

## Decision

Adopt a **single-schema, capability-driven, provider-abstracted** architecture:

1. A **platform-capability probe** at install/runtime writes a detected platform + capability set into `adba.config`.
2. Six **abstraction seams** select a provider implementation per capability, keyed off that config.
3. **DB-level options become conditional/per-platform** so the model publishes cleanly everywhere (esp. Azure SQL DB).
4. The **remediation catalog gains per-platform availability flags** so unsupported actions are catalog-disabled rather than failing at runtime.
5. A **recommended phasing** ships the low-adaptation targets first and defers Azure SQL DB (a distinct topology) to a later phase.

---

## (a) Platform-capability matrix

Legend: ✅ native · ⚠️ yes-with-caveats · ❌ unavailable/rejected · n/a not applicable.

| Capability (axis) | Box / on-prem | AWS EC2 SQL | Azure SQL MI | AWS RDS SQL | Azure SQL DB |
|---|---|---|---|---|---|
| **Scheduler** | SQL Agent ✅ (Express → Task Scheduler) | SQL Agent ✅ | SQL Agent ✅ (single mail profile; Entra-login caveat) | SQL Agent ✅ (not Express; not auto-synced Multi-AZ) | ❌ → **Elastic Jobs** / Automation / Function-timer |
| **Async dispatch** (remediation worker) | Service Broker ✅ | Service Broker ✅ | Service Broker ✅ (intra-instance) | ⚠️ intra-DB Broker only (**endpoints ❌**) | ❌ → **external queue-table poller** |
| **Backups** (self-run) | `BACKUP DATABASE`/`LOG` ✅ | `BACKUP DATABASE`/`LOG` ✅ | ⚠️ `BACKUP ... TO URL` **COPY_ONLY** to Blob only | ❌ `BACKUP` rejected → **`rds_backup_database`** to S3 (full/diff; **no log**; 2022-S3 caveat) | ❌ platform-managed (PITR/LTR) → **verify-only** |
| **Permission ceiling** | `sysadmin` available | `sysadmin` available | high-priv login, **no box `sysadmin`** | **RDS master user** (no server roles; `rds_*` procs) | db-scoped roles + logical-server admin |
| **Host metrics** | DMV + WMI/perfmon ✅ | DMV + WMI/CloudWatch ✅ | Azure Monitor (no WMI/volume) | CloudWatch / Perf Insights (no WMI) | `sys.dm_db_resource_stats` / Azure Monitor; **no volume/free-space** |
| **Settable DB options** | RECOVERY/RCSI/ALLOW_SNAPSHOT/ENABLE_BROKER/TRUSTWORTHY all ✅ | all ✅ | RCSI/ALLOW_SNAPSHOT ✅; **RECOVERY FULL-only**; **don't set TRUSTWORTHY** | RCSI/ALLOW_SNAPSHOT ✅; RECOVERY FULL (managed); **can't set TRUSTWORTHY**; Broker intra-DB | RCSI on-by-default; ALLOW_SNAPSHOT ✅; **RECOVERY FULL-only**; **no ENABLE_BROKER**; TRUSTWORTHY n/a |
| **Deploy** (DACPAC / sqlpackage) | Publish ✅ | Publish ✅ | Publish ✅ | Publish ✅ | Publish ✅ **(DB-only constructs — constrained variant)** |
| **xp_cmdshell / CLR** | ✅ (policy-banned / ADR-002) | ✅ (policy-banned) | ❌ / ⚠️ | ❌ / ⚠️ | ❌ / ❌ |
| **Linked servers** (platform support only; aDBA does not use them) | ✅ | ✅ | ⚠️ SQL targets, no DTC | ⚠️ limited | ❌ (push-only HTTPS) |
| **Email** | Database Mail ✅ | Database Mail ✅ (port 25→relay) | Database Mail ✅ (fixed profile) | Database Mail ✅ (no Agent-operator email; port 25→relay) | ❌ → external sender |
| **Agent-runtime host** | on-host ✅ | on-host ✅ | ❌ externalise (Function/Automation/Container, Key Vault) | ❌ externalise (EC2/Lambda/Container, Secrets Manager) | ❌ externalise (Function/Automation, Key Vault) |
| **Wait stats DMV** | `sys.dm_os_wait_stats` | `sys.dm_os_wait_stats` | `sys.dm_os_wait_stats` | `sys.dm_os_wait_stats` | **`sys.dm_db_wait_stats`** |

`sys.dm_io_virtual_file_stats`, plan/stats/index DMVs and the DACPAC publish path survive on **all five** — the engine half of monitoring is portable; the **host/instance** half is what forks.

---

## (b) Abstraction seams

aDBA introduces **provider abstractions** at six seams. Each is a contract resolved at runtime from the detected platform; collectors/checks/remediations are written against the contract, not the backend.

1. **Scheduling abstraction** — `scheduler` provider. Collectors/checks/jobs are defined **declaratively** (in `adba.config`) and *bound* to whichever scheduler exists:
   - `SQL_AGENT` — box / EC2 / MI / RDS.
   - `ELASTIC_JOBS` — Azure SQL DB (prefer Entra **user-assigned managed identity** on the job agent; DB-scoped credentials are legacy).
   - `EXTERNAL_RUNNER` — Azure Automation / Function-timer (Azure SQL DB), or the existing **Task Scheduler** fallback (Express).
   No collector definition references SQL Agent directly.

2. **Async-dispatch abstraction** — `work_queue` provider for the remediation worker (ADR-005 dispatch). Backends:
   - `SERVICE_BROKER` — box / EC2 / MI / RDS (intra-DB dialogs only; **never** Broker endpoints).
   - `QUEUE_TABLE_POLL` — Azure SQL DB: an external runner (Function/Container) polls `dbo.sqlwatch_meta_action_queue` over a SQL connection and executes/audits, since there is no in-DB Broker. The action-queue table stays the universal seam; only the *consumer* changes.

3. **Platform-aware DB-options model** — the baked-in `RECOVERY SIMPLE` / `ENABLE_BROKER` / `TRUSTWORTHY OFF` mandate becomes **conditional**. One schema, but DB-level options move out of the model into a **per-platform publish profile** (or a guarded post-deploy `ALTER DATABASE` that no-ops on PaaS):
   - Box/EC2: full set as today.
   - MI / Azure SQL DB: **omit `RECOVERY SIMPLE` (FULL-only)** and **never attempt `TRUSTWORTHY`**.
   - Azure SQL DB additionally: **no `ENABLE_BROKER`**, RCSI on-by-default, and a **SQL-DB-constrained DACPAC variant** that excludes Agent/Broker/cross-DB objects so `Publish` succeeds.

4. **Platform-aware remediation catalog** — `adba.action_catalog` gains per-platform availability. The clearest case is **backups** (ADR-005 SAFE-AUTO "run an overdue backup in a window"), which becomes a `backup` provider:
   - `BACKUP_TSQL` — `BACKUP DATABASE/LOG` (box/EC2); MI uses `BACKUP ... TO URL COPY_ONLY`.
   - `RDS_PROC` — `msdb.dbo.rds_backup_database` to S3 (RDS; **full/diff only, no log backup**; verify SQL-2022 S3 support before relying on it).
   - `VERIFY_ONLY` — Azure SQL DB: no self-backup; downgrade the remediation to a **PITR/LTR config-verification check** via the Azure API and alert on misconfiguration.
   Actions that need `xp_cmdshell`, CLR, or `sysadmin` (e.g. OS-touching fixes, corruption auto-repair) are **catalog-flagged unavailable** on the PaaS platforms — reinforcing "corruption = APPROVAL + page a human" everywhere.

5. **Host-metrics abstraction** — `host_metrics` provider for the perf loop (ADR-006). Engine signals stay; host/OS signals fork:
   - DMV + WMI/perfmon (box/EC2).
   - Azure Monitor (MI / Azure SQL DB) and CloudWatch / Performance Insights (RDS).
   - **Wait stats:** `sys.dm_os_wait_stats` (box/EC2/MI/RDS) vs **`sys.dm_db_wait_stats`** (Azure SQL DB) — the box scripts will not run there.
   - **Drive free-space / `sys.dm_os_volume_stats` checks are N/A on Azure SQL DB** (no volume) and reflect a managed host elsewhere.

6. **Least-privilege model without `sysadmin`** — ADR-010's matrix becomes **per-platform**. The ceiling is `sysadmin` (box/EC2), the **RDS master user** + `rds_*` procs (no server roles), or **Azure roles** (MI / SQL DB). The remediator elevation is re-expressed against each ceiling, and remediations requiring privilege the platform does not grant are catalog-disabled (seam 4) rather than attempted-and-failed. Secrets move from OS credential store / DPAPI to **Key Vault** (Azure) / **Secrets Manager** (AWS) when the runtime is external.

> **Email** (ADR-007 adapter) and **fleet drill-down** (ADR-003) are existing pluggable seams that simply gain platform-aware backends (Database Mail or external sender; HTTPS drill-down everywhere). They do not need new abstractions, only capability flags — see the amendments in §(d).

---

## (c) Platform-detection capability probe

Add a probe to the install + runtime path (extends the ADR-009 post-deploy auto-config probe). It detects the platform and the capability set, and persists them as `adba.config` keys so every seam and the catalog can read them deterministically:

- **`platform`** ∈ `{ BOX, EC2, AZURE_MI, AWS_RDS, AZURE_SQLDB }`. Detected from `SERVERPROPERTY('EngineEdition')` (5 = Azure SQL DB, 8 = Managed Instance, 3/2 = box/EC2), presence of the `rdsadmin` database / `rds_*` procs (RDS), and `SERVERPROPERTY('IsExternalAuthenticationOnly')` / DNS-suffix heuristics to separate EC2 from box where needed.
- **Capability keys** (booleans/enums, one per matrix axis): `cap.scheduler`, `cap.async`, `cap.backup`, `cap.perm_ceiling`, `cap.host_metrics`, `cap.db_options_profile`, `cap.email`, `cap.runtime_location` (`IN_HOST` | `EXTERNAL`), `cap.waitstats_dmv`.
- The probe is **idempotent** and **re-runs on upgrade** (a platform can change tier, e.g. MI scale, or an instance migrates). Where detection is ambiguous, it records `platform=UNKNOWN` and **fails closed**: schedules nothing, runs no remediation, and raises an "unverified platform" notification for an operator to set `platform` explicitly. No remediation ever runs against an undetermined platform.

This makes `platform` + `cap.*` the **single source of truth** the abstraction seams branch on — no platform logic scattered in collector/remediation scripts.

---

## (d) Existing ADRs that must be amended (list only — not rewritten here)

These are follow-up changes; this ADR is the umbrella.

> **v1.0 scope (D7):** because Azure SQL MI is now in v1.0, the **MI-relevant slices** of **ADR-001** (per-platform DB-options), **ADR-004** (off-host sender only — MI keeps native Database Mail/Agent; *partial*), **ADR-006** (host-metrics seam: DMV + Azure Monitor, no WMI), and **ADR-010** (Azure-role permission/secret handling) must land **in v1**. The remaining amendments — and the **full** ADR-004 externalisation (Elastic Jobs + external runner + external sender replacing Agent/Broker/Mail) — stay later-phase (RDS / Azure SQL DB v2.0).

- **ADR-001 (Embedding / single DACPAC + DB options).** Amend: keep **one schema**, but make DB-level options **per-platform** (publish profile / guarded post-deploy), and add a **SQL-DB-constrained DACPAC variant** (no Agent/Broker/cross-DB objects). Drop the universal `RECOVERY SIMPLE` + `TRUSTWORTHY OFF` baking; "dedicated database mandatory" reasoning (RCSI/Broker/SIMPLE) no longer holds on PaaS.
- **ADR-003 (Fleet rollup).** No change needed: drill-down is HTTPS only on every platform, and linked servers are not used.
- **ADR-004 (Outbound transport / agent runtime).** Amend (largest change): the host-resident PowerShell sender exists **only on box/EC2**. On MI/RDS/SQL DB the sender + approval endpoint must run as an **external runner** (Azure Function/Automation/Container or EC2/Lambda/Container) with secrets in **Key Vault / Secrets Manager**. Introduce `cap.runtime_location` and the `EXTERNAL_RUNNER` topology. (This is the spine of ADR-011.)
- **ADR-005 (Remediation tiering).** Amend: SAFE-AUTO **backup** becomes the `backup` provider (`BACKUP_TSQL` | `RDS_PROC` | `VERIFY_ONLY`); add **per-platform availability flags** to `adba.action_catalog`; `xp_cmdshell`/CLR/`sysadmin`-gated and corruption-repair actions are catalog-disabled on PaaS.
- **ADR-006 (Proactive perf loop).** Amend: add the `host_metrics` provider abstraction and the **`sys.dm_os_wait_stats` → `sys.dm_db_wait_stats`** fork; mark drive-free-space checks N/A on Azure SQL DB.
- **ADR-007 (Notification fabric).** Amend: Email becomes a **two-backend adapter** — Database Mail (box/EC2/MI/RDS, with MI fixed-profile-name and RDS/EC2 port-25→authenticated-relay handling) and **external sender** (Azure SQL DB).
- **ADR-009 (Install / auto-update).** Amend: fold in the **platform-detection capability probe** (§c); the installer binds collectors to the detected scheduler and provisions the external runtime where `cap.runtime_location=EXTERNAL`.
- **ADR-010 (Security model).** Amend: least-privilege matrix becomes **per-platform** (sysadmin / RDS master user + `rds_*` / Azure roles); secrets store becomes **Key Vault / Secrets Manager** for external runtimes.
- **Cross-cutting (scheduling + Broker).** ADR-004/005/009 collectively must reflect the `scheduler` and `work_queue` abstractions (SQL Agent | Elastic Jobs | external runner; Service Broker | queue-table poll).

> **No amendment needed:** ADR-002 (drop list — CLR already dropped, which *helps* PaaS), ADR-008 (magic-link approval — transport-neutral; only its *host* moves with ADR-004/the external runner).

---

## (e) Phasing (D7, accepted 2026-06-27)

Ship the high-value, low-adaptation targets first; defer the platform that needs a different control plane. **Azure SQL Managed Instance is in the v1 target set**: MI keeps **SQL Agent, Service Broker, and Database Mail natively**, so scheduling, async dispatch, and email work essentially as on box — the smallest PaaS delta, and worth shipping at v1.

- **Phase 1 (v1.0) — Box / on-prem + AWS EC2 SQL Server + Azure SQL Managed Instance.**
  - **Box / EC2:** zero/near-zero deviation from baseline; EC2 is a **baseline-equivalent customer-managed host** (only deltas: default SMTP to an authenticated relay; customer owns patching). Ships ADR-001..010 **as designed**.
  - **Azure SQL MI:** in-v1 because it **retains SQL Agent + Service Broker + Database Mail natively** — scheduling/async/email need no externalisation. MI's deltas are *narrow and surgical*, pulling only these amendments forward into v1:
    - **ADR-001** — conditional DB-options: MI is **FULL-recovery-only** and **rejects `TRUSTWORTHY`**, so the baked `RECOVERY SIMPLE` / `TRUSTWORTHY OFF` must become **per-platform** (publish profile / guarded post-deploy that no-ops on MI). One schema, conditional options.
    - **ADR-004 (PARTIAL)** — the **signed PowerShell sender runs OFF the MI host** (MI has no OS host / credential store to run it on), but it still uses **MI's native Database Mail + SQL Agent** for delivery/scheduling. This is *not* the full external control-plane externalisation — only the sender's execution host moves.
    - **ADR-006** — host/disk metrics via **DMV + Azure Monitor (no WMI)**; wait-stats stay `sys.dm_os_wait_stats` (MI), so the perf loop reuses the box scripts apart from the host-metrics seam.
    - **ADR-010** — MI **permission/secret handling** (Azure roles instead of box `sysadmin`; secrets in Key Vault for the off-host sender).
- **Phase 2 (v1.x) — AWS RDS for SQL Server.** Reuses MI's off-host sender pattern; adds the **RDS backup model** (`rds_backup_database`/`rds_restore_database`, no log backups, verify SQL-2022 S3 support), **RDS permission matrix**, Multi-AZ job-sync, CloudWatch metrics, Secrets Manager. Remediation catalog gains per-platform availability flags.
- **Phase 3 (v2.0) — Azure SQL Database (single/elastic).** A **distinct topology**: thin in-DB schema + **mandatory external control plane**. This is where the **FULL externalisation** lives, because Azure SQL DB has **no SQL Agent, no Service Broker, no Database Mail** → Elastic Jobs (scheduler) + external queue-table poller (async) + external Function/Automation sender (email); DB-scoped DMVs, **no self-backup** (verify-only PITR/LTR), push-only rollup, **SQL-DB-constrained DACPAC variant**. **Must not block v1.**

> **MI vs Azure SQL DB — the key distinction.** MI's in-v1 inclusion does **not** pull the full external control plane forward. The **complete externalisation** (no Agent/Broker/Mail → Elastic Jobs + external runner + external sender, queue-table poller) remains **Azure SQL DB / v2.0 only**. MI needs only the four surgical amendments above because it keeps Agent, Broker, and Database Mail natively.

**Guiding principle:** one schema + one engine; introduce **platform capability flags + provider abstractions** at the six seams; let **agent-runtime location** (in-host vs external) be the primary fork. Box/EC2/MI share an engine and the native Agent/Broker/Mail substrate; **Azure SQL DB shares the schema but forks the runtime.**

---

## Consequences

- One schema and one check/remediation engine across all five platforms; platform logic is **isolated to the probe + the six providers**, not scattered through collectors.
- `BlockOnPossibleDataLoss` and the additive-only auto-update discipline (ADR-009) are unaffected; the SQL-DB-constrained DACPAC is an additional build profile, not a fork of the source.
- Some remediations are **structurally impossible** on PaaS (OS-touching, corruption auto-repair). Catalog-flagging them per platform makes that explicit and auditable rather than a runtime failure.
- The full external-runtime requirement (RDS/Azure SQL DB) means aDBA grows a small **deploy-target-specific control-plane component** (Function/Automation/Container/Lambda) — operationally heavier than the box install, and the reason the later phases are sequenced after v1.0. **MI is the exception:** it keeps Agent/Broker/Mail natively, so MI in v1.0 needs only the off-host sender plus four surgical ADR amendments (§e), not the full control plane.

## Open questions

These belong to later phases and do not affect the current release. Views and experience are welcome in an issue.

1. **External runtime substrate per cloud.** Standardise on a single substrate (e.g. **Container App / ECS** everywhere) for the externalised sender, or use the native-cheapest per cloud (Azure Function/Automation vs AWS Lambda)? Affects build + ops cost.
2. **Azure SQL DB data home (Phase 3).** Do collectors write `adba.*` **into each monitored database**, or into a **dedicated aDBA utility database** per logical server? (Trade-off: footprint-in-customer-DB vs an extra managed DB + cross-DB read constraints.)
3. **RDS SQL Server 2022 backup to S3.** R5 flags that RDS for SQL Server 2022 lost S3 object-store backup. For an instance on RDS for SQL Server 2022, is **verify-only (no self-backup, rely on RDS PITR)** acceptable for Phase 2, or must Phase 2 gate on an engine version that supports `rds_backup_database` to S3?
4. **EC2 email default.** Ship EC2 with **Database Mail via authenticated relay (port 587)** as the out-of-box default (port 25 is throttled), or leave email opt-in/configured-by-operator on EC2?

## Changelog
- 2026-06-27: Capability matrix, six abstraction seams, platform-detection probe, list of affected ADRs and phasing recorded.
- 2026-06-27: Phasing decided (D7): Box, EC2 and Azure SQL MI in v1.0, then AWS RDS, then Azure SQL Database (v2.0).
- 2026-12-23: Linked-server drill-down removed, to match ADR-003.
