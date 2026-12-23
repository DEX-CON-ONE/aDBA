# R5 — Multi-Platform Constraints Dossier (aDBA)

> Background research from June 2026, before the product was built. It is kept to explain why decisions were made. Where it differs from the code or an ADR, the code and the ADR are right.
>
> The decision that came from it is [ADR-011](../adr/ADR-011-multi-platform-support.md), which changed the phasing in §9: Azure SQL Managed Instance moved into v1.0.

**Date:** 2026-06-27
**Scope:** What it takes to run the **aDBA automated-DBA workload** (decentralised collectors + check engine + tiered remediation + a host-side notification/rollup *agent runtime*) on each target platform, and which design assumptions in `docs/ARCHITECTURE.md` + `ADR-001..010` hold or break per platform.

> **Why this dossier exists.** The baseline design was written against **box / on-prem SQL Server 2022**. It assumes: SQL Agent for scheduling, Service Broker for the async worker, Database Mail for email, `BACKUP DATABASE` we issue ourselves, a `sysadmin`-grade login, a **host-resident signed PowerShell sender** with an OS credential store, host/OS metrics via DMVs, and a single DACPAC that bakes DB-level options (`RECOVERY SIMPLE`, RCSI, `ENABLE_BROKER`, `TRUSTWORTHY OFF`). This document looks at Azure SQL MI, AWS EC2 SQL Server, AWS RDS for SQL Server, and Azure SQL Database. **Several of those assumptions are illegal or impossible on the PaaS targets.** This document is the authoritative per-platform constraint set so the architect can decide what aDBA must abstract.

Constraints verified against vendor docs current as of June 2026; citations inline and in **Sources**.

---

## TL;DR — the five platforms ranked by how much of aDBA "just works"

| Rank | Platform | One-line | aDBA fit |
|---|---|---|---|
| 1 | **Box / on-prem SQL Server** (baseline) | Full control; everything the baseline assumes is available. | **Native.** Reference target. |
| 2 | **AWS EC2-hosted SQL Server** | You own the OS + a full SQL Server. Effectively "on-prem in someone else's data centre". | **Native** (one caveat: you patch/own it). |
| 3 | **Azure SQL Managed Instance** | ~Full surface: SQL Agent, Service Broker, Database Mail, CLR, linked servers — but **no OS**, FULL recovery only, no `xp_cmdshell`, no `TRUSTWORTHY ON`. | **Strong with adaptation** — the runtime must move off the host. |
| 4 | **AWS RDS for SQL Server** | SQL Agent + Database Mail yes; but **no `sysadmin`**, no `xp_cmdshell`, no Service Broker endpoints, **`BACKUP DATABASE` rejected** (use `rds_*` procs), no OS, limited linked servers. | **Adaptation-heavy** — RDS-specific backup + permission model. |
| 5 | **Azure SQL Database** (single/elastic) | **No SQL Agent, no Service Broker, no Database Mail, no `BACKUP`, no linked servers, no cross-DB, no server-scoped DMVs, no `xp_cmdshell`/CLR.** Database-scoped everything. | **Hardest** — almost the entire host/instance layer of aDBA is absent; needs an externalised control plane. |

**Hardest platform = Azure SQL Database** by a wide margin (§6). It removes the *instance* as a concept aDBA can act on.

---

## 0. Cross-cutting axes (read the comparison table first, §7)

For each platform we capture the same axes:

- **Scheduling**: SQL Agent? If not, what (Elastic Jobs / Azure Automation / external runner / EventBridge)?
- **Service Broker**: present? → does the ADR-001/004 async remediation worker survive?
- **Database Mail**: present? → email-without-egress-code or not?
- **Self-backup**: can aDBA run its own backups (`BACKUP DATABASE`), and how (native-to-S3 `rds_backup_database` / `COPY_ONLY` to Blob / platform-managed only)?
- **Permission model**: `sysadmin` vs a bounded custom admin role (RDS master user, Azure roles).
- **`xp_cmdshell` / CLR**: available for OS-touching remediation?
- **Linked servers**: available for fleet/drill-down?
- **Host/OS metrics**: `sys.dm_os_volume_stats`, host CPU/mem, WMI — visible or hidden?
- **DACPAC / sqlpackage**: deploy supported? Which **DB-level options** are settable vs rejected?
- **DMV/DBCC restrictions** that affect monitoring.
- **Agent runtime**: where do the *sender* + *scheduled collectors* actually run?

---

## 1. Box / on-prem SQL Server (BASELINE)

This is the target `docs/ARCHITECTURE.md` was written against; it is the reference, included so deltas are visible.

| Axis | Box / on-prem |
|---|---|
| **Scheduling** | **SQL Server Agent** (Standard/Enterprise/Web). Express has no Agent → fall back to Windows Task Scheduler (ADR-009 already covers this). |
| **Service Broker** | **Full**, incl. endpoints. The Broker-backed async remediation worker (ARCHITECTURE §2 `BRK`) runs as designed. |
| **Database Mail** | **Full** (`msdb.dbo.sp_send_dbmail`). Email needs no egress code. |
| **Self-backup** | **Full** `BACKUP DATABASE`/`BACKUP LOG` to disk/UNC/URL. SAFE-AUTO "overdue backup in a window" (ADR-005) works natively. |
| **Permission model** | You can grant `sysadmin`. aDBA *chooses* least-privilege (ADR-010) — but the privileged paths it needs (Agent, proxy, config) are all grantable. |
| **`xp_cmdshell` / CLR** | Both available (CLR dropped by ADR-002 anyway; `xp_cmdshell` rejected by ADR-010 policy, not platform). |
| **Linked servers** | Full. (ADR-003 *bans* them by policy for the fleet, but the platform allows them — relevant only as the opt-in drill path.) |
| **Host/OS metrics** | Full: `sys.dm_os_volume_stats`, `sys.dm_os_sys_info`, `sys.dm_os_sys_memory`, perfmon, WMI, error log on disk. The proactive perf loop (ADR-006) has every signal. |
| **DACPAC / DB options** | `sqlpackage /Action:Publish` deploys the single DACPAC. **All** baseline DB-level options settable: `RECOVERY SIMPLE`, `READ_COMMITTED_SNAPSHOT ON`, `ALLOW_SNAPSHOT_ISOLATION ON`, `ENABLE_BROKER`, `TRUSTWORTHY OFF`. |
| **DMV/DBCC** | No restrictions. `DBCC CHECKDB`, traceflags, all server-scoped DMVs. |
| **Agent runtime** | **Host-resident**: the signed PowerShell sender runs under a SQL Agent proxy on the SQL host; OS credential store / DPAPI holds secrets (ADR-004/010). |

**Verdict:** the baseline. Everything in ADR-001..010 is satisfiable as written.

---

## 2. AWS EC2-hosted SQL Server

EC2 = a VM you own, running a normal SQL Server you installed (licence-included AMI or BYOL). **AWS does not restrict the database engine** — it restricts nothing beyond what the OS/network policy you set does. This is on-prem semantics with a cloud bill and cloud-shaped operational duties.

| Axis | EC2-hosted SQL Server |
|---|---|
| **Scheduling** | **SQL Server Agent** — full, identical to box. |
| **Service Broker** | **Full**, incl. endpoints. Async worker unaffected. |
| **Database Mail** | **Full.** (Note: EC2 outbound port 25 is throttled by AWS by default for anti-spam; use an authenticated relay / SES on 587. Operational, not a SQL limit.) |
| **Self-backup** | **Full** `BACKUP DATABASE`/`LOG` to EBS/`BACKUP ... TO URL` (S3-via-SQL is on-prem T-SQL, fully yours). |
| **Permission model** | You can be `sysadmin`. No vendor-imposed ceiling. |
| **`xp_cmdshell` / CLR** | Available (you own the box). Still governed by ADR-002/010 policy. |
| **Linked servers** | Full. |
| **Host/OS metrics** | **Full** — it's your OS. `sys.dm_os_volume_stats`, WMI, perfmon, error log files, plus CloudWatch agent if wanted. Perf loop has everything. |
| **DACPAC / DB options** | Full `sqlpackage` publish; **all** baseline DB-level options settable. |
| **DMV/DBCC** | No restrictions. |
| **Agent runtime** | **Host-resident, exactly like box.** Sender + proxy + credential store all live on the EC2 instance. |

**Verdict:** Treat EC2 as **box/on-prem** for aDBA purposes. The *only* deltas are operational, not capability: (a) **you** are responsible for OS/SQL patching (so aDBA's self-update + maintenance-window logic still matters and there is no managed-platform safety net); (b) SMTP port-25 egress throttling means Database Mail should default to an authenticated relay; (c) cost/instance metadata differs. **No ADR changes required.** Document EC2 as "baseline-equivalent, customer-managed host."

---

## 3. Azure SQL Managed Instance (MI)

MI is the PaaS that deliberately preserves *instance-level* surface for lift-and-shift. Most of aDBA's engine-side design survives; what breaks is the **host** (there is no OS you can put the sender on) and a few **DB-option** mandates.

### What works (the good news)
- **SQL Server Agent: YES.** Collectors/checks/remediation scheduling works. *Caveat:* MI Agent supports **only one Database Mail profile and it must be named `AzureManagedInstance_dbmail_profile`**; and Agent job management requires the operator be mapped **directly** to a Microsoft Entra server login (members of an Entra *group* can't manage jobs due to MI impersonation/`EXECUTE AS` limits). ([MI T-SQL differences](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/transact-sql-tsql-differences-sql-server?view=azuresql))
- **Service Broker: YES**, but **within the instance only** (cross-instance Broker / endpoints are constrained). The ADR-001/004 *intra-DB* async remediation worker is fine. ([Features comparison](https://learn.microsoft.com/en-us/azure/azure-sql/database/features-comparison?view=azuresql))
- **Database Mail: YES** (subject to the single-profile-name rule above).
- **Linked servers: YES** — but only to SQL Server / SQL Database and **without distributed transactions**. So the opt-in drill linked-server (ADR-003) is *possible* on MI.
- **CLR: YES**, but no file-system access in `CREATE ASSEMBLY` (moot — CLR dropped by ADR-002).
- **Native backup/restore: YES** — `BACKUP DATABASE ... TO URL` **COPY_ONLY** to Azure Blob, and `RESTORE ... FROM URL`. So aDBA *can* run its own copy-only backups (good for the "ad-hoc safety backup before a risky change" pattern), though **automatic system backups are platform-managed and can't be user-initiated**. ([Features comparison](https://learn.microsoft.com/en-us/azure/azure-sql/database/features-comparison?view=azuresql))

### What breaks / must change
- **NO operating system.** There is **no host to run the signed PowerShell sender on**, no Windows Credential Manager/DPAPI, no SQL Agent *proxy* to an OS account, no local file egress. **ADR-004's host-resident sender does not exist on MI.** The agent runtime must move to an **external runner** (Azure Automation / Azure Function / container) holding the secrets in **Azure Key Vault**, draining `adba.outbound_queue` over a SQL connection. (MI Agent can *trigger* a job step, but the step can only run T-SQL/SSIS — not arbitrary host PowerShell with an OS cred store.)
- **`xp_cmdshell`: NO.** Any OS-touching remediation (file moves, OS-level checks) is impossible from inside MI.
- **Recovery model: FULL ONLY.** **`RECOVERY SIMPLE` and `BULK_LOGGED` are rejected** — MI guarantees HA and forces FULL. **This directly contradicts the ARCHITECTURE §4 / ADR-001 mandate to bake `Recovery=SIMPLE` into the DACPAC.** ([Features comparison — Recovery models](https://learn.microsoft.com/en-us/azure/azure-sql/database/features-comparison?view=azuresql))
- **`TRUSTWORTHY ON`: NO** (requires sysadmin / not honoured). Fine — ADR-002 wants `TRUSTWORTHY OFF` anyway, but the DACPAC must **not attempt to set it** as a deploy step.
- **No `sysadmin`.** MI gives a high-privilege login but **not** box `sysadmin`; some server-scoped operations and DMVs are gated. Server-level config (`sp_configure` for many options, Resource Governor — *MI supports Resource Governor*, but several server settings are managed by Azure) is partially locked.
- **Host metrics shape differs.** `sys.dm_os_volume_stats` and `sys.dm_os_sys_info` exist but reflect the **managed** host, not a box you can correlate to OS perfmon/WMI. No WMI, no error-log-on-disk. The perf loop (ADR-006) keeps its **engine** signals (waits, file IO, plans, stats, indexes) but loses true OS-level signals → use Azure Monitor metrics for host CPU/mem instead.
- **DB-option settability via DACPAC:** RCSI/ALLOW_SNAPSHOT/ENABLE_BROKER are settable; **RECOVERY must stay FULL** (omit/override); **TRUSTWORTHY must not be set**. The single-DACPAC ADR-001 needs a **per-platform DB-options profile** (see §8).

### Agent runtime on MI
**Move it off-host:** MI SQL Agent schedules the *collectors/checks* (T-SQL) in-engine; the **sender + approval endpoint run in Azure Automation / Function / container**, secrets in **Key Vault**, connecting to MI over the private endpoint to drain `adba.outbound_queue`. Email *can* alternatively go via MI Database Mail (no external sender needed for email-only deployments).

**Verdict:** **Strong fit with a defined adaptation layer.** The engine design is ~intact; the two real changes are (1) **externalise the agent runtime** (no host) and (2) **drop the `RECOVERY SIMPLE` / `TRUSTWORTHY` DACPAC mandates** for MI.

---

## 4. AWS RDS for SQL Server

RDS is managed SQL Server **without OS access and without `sysadmin`**. The master user is a **bounded custom admin** (`processadmin`, `setupadmin`, plus db-level + curated `rds_*` procs). More engine surface than Azure SQL DB, but the **backup model and permission model are RDS-specific** and several baseline assumptions are rejected.

### What works
- **SQL Server Agent: YES** (Std/Ent/Web; **not** Express). aDBA scheduling works. *Caveat:* in Multi-AZ, Agent jobs are **not auto-replicated** to the standby — aDBA must call `rds_set_system_database_sync_objects` / re-create jobs on failover. ([Using SQL Server Agent for RDS](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.SQLServer.CommonDBATasks.Agent.html))
- **Database Mail: YES** (Web/Std/Ent; **not** Express). *Caveats:* SMTP port 25 outbound is **blocked by default** by AWS (anti-spam) → use an authenticated relay/SES; and configuring Agent **operators / job-failure email** is **not supported** (so the Agent-native "email on job failure" path is out — aDBA must alert via its own queue). ([Using Database Mail on RDS](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.DBMail.html))
- **CLR:** SAFE-mode only on ≤2016; **not supported on 2017+** (moot — dropped by ADR-002).
- **Linked servers:** **limited** — supported with caveats; you lack `sysadmin` to configure freely, and cross-RDS-instance links are constrained. Usable for the opt-in drill path only with effort. ([Implement linked servers with RDS](https://aws.amazon.com/blogs/database/implement-linked-servers-with-amazon-rds-for-microsoft-sql-server/))

### What breaks / must change
- **`BACKUP DATABASE` / `BACKUP LOG` T-SQL is REJECTED.** RDS errors on the standard statement. **You must use `exec msdb.dbo.rds_backup_database` / `rds_restore_database`**, which write **full or differential `.bak` to an S3 bucket** (status via `rds_task_status`). ([RDS native backup/restore](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.Procedural.Importing.Native.Using.html)) Implications for ADR-005's SAFE-AUTO "run an overdue backup in a window":
  - No T-SQL `BACKUP`; the remediation must call the `rds_backup_database` proc instead.
  - **No native transaction-log backup** via these procs (full + differential only) — log backups are platform-managed; aDBA can't take an ad-hoc log backup.
  - **Same-Region S3 only**; **differential breaks if a DB snapshot was taken since the last full**; max 10 files; can't restore over an existing DB name. ([RDS native backup/restore](https://repost.aws/knowledge-center/native-backup-rds-sql-server))
  - **RDS for SQL Server 2022 specifically lost S3 object-store backup / external data source** — verify the engine version before relying on native-to-S3 at all on 2022. ([Features not supported on RDS with SQL Server 2022](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.Concepts.General.FeatureNonSupport.html))
- **`xp_cmdshell` / extended stored procedures: NO.** Plus **server-level triggers, `CREATE ENDPOINT`/T-SQL endpoints, Service Broker *endpoints*** are all unsupported. ([Features not supported on RDS](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.Concepts.General.FeatureNonSupport.html))
  - **Service Broker note:** Broker *endpoints* are unsupported (those are for **cross-instance** Broker). **Intra-database** Broker dialogs are generally usable, but treat cross-instance Broker as unavailable. The ADR-004 *intra-DB* async worker is the only safe assumption.
- **`TRUSTWORTHY` property: NO** (requires `sysadmin`). DACPAC must not set it.
- **No `sysadmin` / server roles.** `bulkadmin, dbcreator, diskadmin, securityadmin, serveradmin, sysadmin` are **not available**; you get the RDS **master user** (custom bounded admin) + `rds_*` procs for privileged tasks (e.g. `rdsadmin.dbo.rds_*`). aDBA's least-privilege matrix (ADR-010) must be re-expressed against RDS roles; some elevated remediations simply can't be performed.
- **No OS.** Same as MI: **no host for the PowerShell sender**, no Windows credential store, no SQL Agent OS proxy, no perfmon/WMI/error-log-files. Agent runtime must externalise (EC2/Lambda/container + Secrets Manager).
- **Host/OS metrics limited.** `sys.dm_os_volume_stats` returns the managed volume; no WMI; use **CloudWatch / Enhanced Monitoring / Performance Insights** for host CPU/mem/IO. Engine DMVs (waits, file stats, plans) are available — perf loop keeps its engine signals.
- **Maintenance plans, Performance Data Collector, Policy-Based Management, Replication, FILESTREAM, database snapshots** are unsupported (mostly irrelevant to aDBA, but note Performance Data Collector is gone).
- **`DBCC CHECKDB`:** runnable, but corruption *repair* options that need `sysadmin`/single-user are constrained → ADR-005's "corruption = APPROVAL + page a human" is even more firmly the only option (you often *cannot* auto-repair on RDS anyway).
- **Recovery model:** RDS DBs run in FULL (RDS manages backups/PITR); don't set SIMPLE.

### Agent runtime on RDS
SQL Agent schedules in-engine collectors/checks. The **sender + approval endpoint run externally** (small EC2 / Lambda / container) with secrets in **AWS Secrets Manager**, draining `adba.outbound_queue` over a SQL connection in the VPC. Email may instead use RDS Database Mail via an authenticated relay (port 25 blocked).

**Verdict:** **Adaptation-heavy but viable.** The two structural rewrites are (1) **backup via `rds_*` procs, not `BACKUP DATABASE`** (and accept no ad-hoc log backups; verify 2022 S3 support), and (2) **RDS permission model + external runtime**. Most monitoring works; remediation blast-radius is *smaller* (no `xp_cmdshell`, can't auto-repair corruption — arguably safer).

---

## 5. Azure SQL Database (single / elastic pool) — THE HARD ONE

Azure SQL DB is a **single logical database**, not an instance. It removes essentially every *instance/host* concept aDBA was built on. This is where the architecture needs a genuinely different control plane.

### What is GONE (vs baseline)
- **SQL Server Agent: NO.** Replacement = **Elastic Jobs** (a job *agent* + job database, T-SQL on a schedule, fan-out across DBs) or **Azure Automation** runbooks / **Azure Functions** on a timer. ([Features comparison](https://learn.microsoft.com/en-us/azure/azure-sql/database/features-comparison?view=azuresql), [Elastic Jobs overview](https://learn.microsoft.com/en-us/azure/azure-sql/database/elastic-jobs-overview?view=azuresql))
- **Service Broker: NO.** The Broker-backed async remediation worker (ADR-001/004) **cannot exist in-DB**. Async work must be done by the **external runner** (Elastic Job / Function / queue).
- **Database Mail: NO.** Email **must** go through an external sender (Function + SendGrid/Graph/SES, or Logic App). No `sp_send_dbmail`.
- **`BACKUP DATABASE`: NO.** Backups are **fully platform-managed** (automatic full/diff/log + PITR + LTR up to 10 yrs). aDBA **cannot run its own backup at all**; the ADR-005 "overdue backup" remediation is **N/A** — instead aDBA *verifies* PITR/LTR config via the Azure API. ([Features comparison — BACKUP](https://learn.microsoft.com/en-us/azure/azure-sql/database/features-comparison?view=azuresql))
- **Linked servers / cross-database / three-part names: NO.** Use **Elastic Query** (preview) for cross-DB reads. The fleet rollup (ADR-003) **must** be push-only over HTTPS (it already is) — there is no linked-server drill path at all here.
- **`xp_cmdshell` / CLR / extended procs: NO.**
- **`TRUSTWORTHY`, `ENABLE_BROKER`: NO/irrelevant** (no Broker). RCSI is **on by default and can't be turned off** the way you would on box; `ALLOW_SNAPSHOT_ISOLATION` is settable.
- **Recovery model: FULL ONLY** (SIMPLE/BULK_LOGGED rejected — same as MI).
- **Server-scoped DMVs: NO.** Monitoring must use **database-scoped** equivalents:
  - `sys.dm_os_wait_stats` → **`sys.dm_db_wait_stats`** (the box DMV's scripts won't run). ([DMV monitoring](https://learn.microsoft.com/en-us/azure/azure-sql/database/monitoring-with-dmvs?view=azuresql))
  - Resource usage → **`sys.dm_db_resource_stats`** (15-sec granularity) and `sys.resource_stats` (catalog, ~5-min, 14-day history) for CPU/IO/memory %.
  - `sys.dm_io_virtual_file_stats` **is** available (file-level IO). Good — a key perf-loop signal survives.
  - `sys.dm_os_performance_counters` available (subset).
  - **`sys.dm_os_volume_stats` / `sys.dm_os_sys_info` / `sys.dm_os_sys_memory`: not meaningful** — no host visibility; there is no "volume" or "box". Free-space/drive checks are **N/A**; size is governed by the **service tier max size**, queried differently.
  - Querying DMVs needs `VIEW DATABASE STATE` (and for some, `VIEW SERVER PERFORMANCE STATE` on the *logical server*).
- **DBCC:** "most" statements supported; `DBCC CHECKDB` largely managed by the platform; many traceflags unavailable.
- **No `sysadmin`.** You get db-scoped roles + the logical-server admin; there is no instance to administer.

### What still works
- **DACPAC / sqlpackage: YES** — `Publish` deploys the schema to Azure SQL DB (this is the *normal* deploy path for the platform). But the project must compile with **Azure SQL DB-only constructs** (no Agent objects, no Broker objects, no cross-DB, no unsupported DB options) — i.e. a **different DACPAC variant / build profile** (see §8).
- **Engine perf signals** survive in db-scoped form: `sys.dm_db_wait_stats`, `sys.dm_io_virtual_file_stats`, missing/unused index DMVs, `sys.dm_db_stats_properties`, query store. The perf loop's *engine* half is intact; its *host* half is replaced by Azure Monitor / `sys.dm_db_resource_stats`.
- **Elastic Jobs auth (current):** prefer **Microsoft Entra + user-assigned managed identity (UMI)** on the job agent (DB-scoped credentials are the legacy path). Secrets-light scheduling. ([Elastic Jobs auth](https://learn.microsoft.com/en-us/azure/azure-sql/database/elastic-jobs-overview?view=azuresql))

### Agent runtime on Azure SQL DB
**Everything moves out of the database.** There is no Agent, no Broker, no Mail, no host. The aDBA runtime becomes an **external control plane**:
- **Scheduling/collection:** Elastic Jobs (T-SQL collectors writing to `adba.*` in the monitored DB or a dedicated aDBA utility DB) **or** an Azure Function/Automation runbook.
- **Async remediation worker + sender + approval endpoint:** an **Azure Function / Container App**, identity = managed identity, secrets in **Key Vault**, draining `adba.outbound_queue` over the connection.
- **Backups:** not aDBA's job — verify PITR/LTR via the **Azure management API** and alert on misconfiguration.
- **Fleet rollup:** push-only HTTPS (already the design) — fits perfectly.

**Verdict:** **The hardest platform.** aDBA on Azure SQL DB is effectively a **separate deployment topology**: a thin in-DB schema (collectors + `adba.*` tables) plus a **mandatory external control plane**. It is closer to a SaaS-monitoring shape than to the in-engine agent the baseline assumes. Recommend it as a **later phase** with its own ADR.

---

## 6. The single hardest platform — and why

**Azure SQL Database (single/elastic).** Every other platform keeps the *instance* as something aDBA can schedule on (Agent or rds-Agent) and act through. Azure SQL DB removes, simultaneously: **SQL Agent, Service Broker, Database Mail, `BACKUP`, linked servers/cross-DB, server-scoped DMVs, `xp_cmdshell`/CLR, the OS, and `sysadmin`.** Four of aDBA's *load-bearing* ADRs assume at least one of these (ADR-001 in-DB Broker worker + baked DB options; ADR-004 host PowerShell sender + Database Mail; ADR-005 self-run backups; ADR-003 optional linked-server drill). On Azure SQL DB **all four must be re-expressed** and the runtime fully externalised. RDS is second-hardest (backup procs + no sysadmin + no OS) but still has Agent and an instance to reason about.

---

## 7. Comparison table

Legend: ✅ yes / native · ⚠️ yes-with-caveats · ❌ no / rejected · n/a not applicable.

| Capability | Box / on-prem | EC2 SQL Server | Azure SQL MI | AWS RDS SQL | Azure SQL DB |
|---|---|---|---|---|---|
| **SQL Server Agent** | ✅ | ✅ | ✅ (1 mail profile; Entra-login caveat) | ✅ (not Express; not auto-synced Multi-AZ) | ❌ → **Elastic Jobs** / Automation / Function |
| **Service Broker (intra-DB worker)** | ✅ | ✅ | ✅ (in-instance) | ⚠️ (intra-DB ok; **endpoints ❌**) | ❌ → external runner |
| **Service Broker endpoints (cross-instance)** | ✅ | ✅ | ⚠️ constrained | ❌ | ❌ |
| **Database Mail** | ✅ | ✅ (port 25 throttled→relay) | ✅ (fixed profile name) | ✅ (no Agent-operator email; port 25 blocked→relay) | ❌ → external sender |
| **Run own `BACKUP DATABASE`** | ✅ disk/URL | ✅ disk/URL | ⚠️ COPY_ONLY → Blob URL only | ❌ **`rds_backup_database` to S3** (full/diff; no log; 2022 S3 caveat) | ❌ platform-managed only |
| **`BACKUP LOG` ad-hoc** | ✅ | ✅ | ⚠️ COPY_ONLY semantics | ❌ | ❌ |
| **Permission model** | `sysadmin` available | `sysadmin` available | high-priv, **no box sysadmin** | **RDS master user** (no sysadmin/server roles) | db-scoped + logical-server admin |
| **`xp_cmdshell`** | ✅ (policy-banned) | ✅ (policy-banned) | ❌ | ❌ | ❌ |
| **CLR** | ✅ (dropped ADR-002) | ✅ | ⚠️ no FS access | ⚠️ ≤2016 SAFE only; **2017+ ❌** | ❌ |
| **Linked servers (drill path)** | ✅ | ✅ | ⚠️ SQL targets, no DTC | ⚠️ limited | ❌ → Elastic Query (preview) |
| **Cross-database / 3-part names** | ✅ | ✅ | ✅ | ✅ | ❌ |
| **`sys.dm_os_volume_stats` / drive free-space** | ✅ | ✅ | ⚠️ managed host | ⚠️ managed vol; use CloudWatch | ❌ n/a (no volume) |
| **Host CPU/mem source** | DMV + WMI/perfmon | DMV + WMI/CloudWatch | Azure Monitor | CloudWatch / Perf Insights | `sys.dm_db_resource_stats` / Azure Monitor |
| **Server-scoped wait stats** | `sys.dm_os_wait_stats` | same | `sys.dm_os_wait_stats` | `sys.dm_os_wait_stats` | ❌ → **`sys.dm_db_wait_stats`** |
| **`sys.dm_io_virtual_file_stats`** | ✅ | ✅ | ✅ | ✅ | ✅ |
| **`DBCC CHECKDB`** | ✅ full | ✅ full | ✅ (repair limited) | ⚠️ run yes; auto-repair ❌ | ⚠️ platform-managed |
| **DACPAC / sqlpackage publish** | ✅ | ✅ | ✅ | ✅ | ✅ (DB-only constructs) |
| **DB option `RECOVERY SIMPLE`** | ✅ | ✅ | ❌ **FULL only** | ❌ FULL (RDS-managed) | ❌ **FULL only** |
| **DB option RCSI / ALLOW_SNAPSHOT** | ✅ | ✅ | ✅ | ✅ | RCSI on by default; ALLOW_SNAPSHOT ✅ |
| **DB option `ENABLE_BROKER`** | ✅ | ✅ | ✅ | ⚠️ intra-DB | ❌ n/a |
| **DB option `TRUSTWORTHY OFF`** | ✅ set | ✅ set | ⚠️ **don't set** (OFF anyway) | ⚠️ **can't set** (OFF anyway) | n/a |
| **OS / host for the sender** | ✅ on host | ✅ on host | ❌ **externalise** | ❌ **externalise** | ❌ **externalise** |
| **Secrets store for runtime** | OS cred / DPAPI | OS cred / DPAPI | **Key Vault** | **Secrets Manager** | **Key Vault** |
| **Fleet drill mechanism** | push + opt-in LS | push + opt-in LS | push + opt-in LS (SQL) | push (LS limited) | **push only** |

---

## 8. What aDBA must abstract (cross-cutting headline constraints)

aDBA needs **platform-aware abstractions** at these seams. Each is a concrete, load-bearing constraint, not a nice-to-have:

1. **Scheduler abstraction.** `SQL Agent` is not universal. Need a `scheduler` provider with backends: **SQL Agent** (box/EC2/MI/RDS) and **Elastic Jobs / Azure Automation / Function-timer** (Azure SQL DB), plus the existing **Task Scheduler** fallback (Express). Collectors/checks must be defined declaratively and *bound* to whichever scheduler exists.

2. **Agent-runtime location.** ADR-004's **host-resident** signed PowerShell sender only exists on box/EC2. On **MI/RDS/SQL DB there is no host** → the sender + approval endpoint must run as an **external runner** (Azure Function/Automation/Container or EC2/Lambda/Container) with secrets in **Key Vault / Secrets Manager** instead of OS cred store/DPAPI. This is the biggest single change and should get its own ADR ("ADR-011: agent-runtime topology per platform").

3. **Async-worker abstraction.** The Service-Broker remediation worker (ADR-001) is unavailable on Azure SQL DB and endpoint-limited on RDS. Need a `work_queue` abstraction: **Broker** where present (box/EC2/MI/RDS intra-DB), **external poller** (Function/runner draining a table) on Azure SQL DB.

4. **Backup-capability abstraction.** "Run an overdue backup" (ADR-005 SAFE-AUTO) is **three different things**: `BACKUP DATABASE` (box/EC2/MI-COPY_ONLY), **`rds_backup_database` to S3** (RDS, full/diff only, no log, 2022-S3 caveat), and **N/A — verify PITR/LTR config instead** (Azure SQL DB; RDS automated PITR). aDBA must *detect platform* and either pick the right backup verb or downgrade the remediation to a **config-verification check**.

5. **Notification-email abstraction.** Database Mail exists on box/EC2/MI/RDS but **not** Azure SQL DB, and the RDS/EC2 variants need an authenticated relay (port 25 blocked). Email must be a channel adapter with a **Database-Mail backend** *and* an **external-sender backend**.

6. **Permission/role abstraction.** ADR-010's least-privilege login matrix assumes box `sysadmin` is the ceiling you voluntarily avoid. On **RDS** the ceiling is the *master user* (no server roles, `rds_*` procs for privileged ops); on **MI/SQL DB** it's Azure roles. The matrix must be expressed per platform, and some elevated remediations are simply **unavailable** (and should be catalog-flagged as such per platform).

7. **DB-options profile per platform (breaks the "one DACPAC, one set of options" mandate).** ARCHITECTURE §4 / ADR-001 bake `RECOVERY SIMPLE` + `TRUSTWORTHY OFF` into the model. **MI and Azure SQL DB reject `RECOVERY SIMPLE` (FULL only); MI/RDS reject setting `TRUSTWORTHY`; Azure SQL DB has no `ENABLE_BROKER`.** Keep **one schema** but split **DB-level options into a per-platform publish profile** (or a post-deploy guarded `ALTER DATABASE` that no-ops on PaaS), and produce an **Azure-SQL-DB DACPAC variant** that excludes Agent/Broker/cross-DB objects. *ADR-001 needs an amendment to say "one schema, platform-scoped DB-options + a SQL-DB-constrained variant."*

8. **Host-metrics abstraction for the perf loop (ADR-006).** Engine signals (`sys.dm_io_virtual_file_stats`, plan/stats/index DMVs, waits) survive everywhere — **but wait stats are server-scoped on box/EC2/MI/RDS and db-scoped (`sys.dm_db_wait_stats`) on Azure SQL DB**, and **host CPU/mem/volume** comes from DMV+WMI (box/EC2), Azure Monitor (MI/SQL DB), or CloudWatch (RDS/EC2). The collector layer needs a `host_metrics` provider per platform; drive-free-space checks are **N/A on Azure SQL DB**.

9. **Fleet drill-down abstraction.** Push rollup (ADR-003) works everywhere. The *opt-in linked-server drill* is available on box/EC2/MI, limited on RDS, **impossible on Azure SQL DB** → on PaaS the only drill path is **outbound-answered HTTPS** (which ADR-003 already prefers). Make linked-server drill a box/EC2/MI-only capability flag.

---

## 9. Recommended v1 phasing

Optimise for "ship the high-value, low-adaptation targets first; defer the platform that needs a different control plane."

- **Phase 1 (v1.0) — Box / on-prem + AWS EC2 SQL Server.** Zero/near-zero deviation from the baseline; EC2 is baseline-equivalent (document the SMTP-relay + customer-patching notes). Ships the whole ADR-001..010 design as designed.
- **Phase 2 (v1.1) — Azure SQL Managed Instance.** Highest-value PaaS with the smallest delta. Deliverables: externalised agent runtime (ADR-011), per-platform DB-options profile (drop SIMPLE/TRUSTWORTHY mandates), MI Database-Mail-profile handling, COPY_ONLY-to-Blob backup verb. Engine + remediation engine largely reused.
- **Phase 3 (v1.2) — AWS RDS for SQL Server.** Reuses the externalised runtime from Phase 2; adds the **RDS backup model** (`rds_backup_database`/`rds_restore_database`, no log backups, 2022-S3 caveat), the **RDS permission matrix**, Multi-AZ job-sync, CloudWatch host metrics, and Secrets Manager. Remediation catalog gains per-platform availability flags.
- **Phase 4 (v2.0) — Azure SQL Database (single/elastic).** Treat as a **distinct topology with its own ADR**: thin in-DB schema + mandatory external control plane (Elastic Jobs + Function/Automation sender), db-scoped DMVs, no self-backup (verify-only), push-only rollup, SQL-DB-constrained DACPAC variant. Don't let this block v1.

**Guiding principle:** keep **one schema + one engine**, introduce **platform capability flags + provider abstractions** at the nine seams in §8, and let the **agent runtime location** (in-host vs external) be the primary fork. Phases 1–3 share an engine; Phase 4 shares the schema but forks the runtime.

---

## Sources

- [Compare SQL Database engine features — Azure SQL Database vs Managed Instance (Microsoft Learn, updated 2026-05-26)](https://learn.microsoft.com/en-us/azure/azure-sql/database/features-comparison?view=azuresql)
- [T-SQL differences between SQL Server & Azure SQL Managed Instance (Microsoft Learn)](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/transact-sql-tsql-differences-sql-server?view=azuresql)
- [Monitor performance using DMVs — Azure SQL Database (Microsoft Learn)](https://learn.microsoft.com/en-us/azure/azure-sql/database/monitoring-with-dmvs?view=azuresql)
- [Elastic Jobs overview — Azure SQL Database (Microsoft Learn)](https://learn.microsoft.com/en-us/azure/azure-sql/database/elastic-jobs-overview?view=azuresql)
- [Automation in Azure SQL overview (Elastic Jobs vs Azure Automation) (Microsoft Learn)](https://learn.microsoft.com/en-us/azure/azure-sql/database/job-automation-overview?view=azuresql)
- [sys.dm_db_resource_stats — Azure SQL Database (Microsoft Learn)](https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-db-resource-stats-azure-sql-database?view=azuresqldb-current)
- [Features not supported and features with limited support — Amazon RDS for SQL Server (AWS docs)](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.Concepts.General.FeatureNonSupport.html)
- [Using SQL Server Agent for Amazon RDS (AWS docs)](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.SQLServer.CommonDBATasks.Agent.html)
- [Using Database Mail on Amazon RDS for SQL Server (AWS docs)](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.DBMail.html)
- [Importing/exporting SQL Server databases using native backup and restore — `rds_backup_database`/`rds_restore_database` (AWS docs)](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.Procedural.Importing.Native.Using.html)
- [Backup SQL Server to RDS and restore from Amazon S3 — limitations (AWS re:Post)](https://repost.aws/knowledge-center/native-backup-rds-sql-server)
- [Implement linked servers with Amazon RDS for Microsoft SQL Server (AWS Database Blog)](https://aws.amazon.com/blogs/database/implement-linked-servers-with-amazon-rds-for-microsoft-sql-server/)
- [Leveraging SQLAgentOperatorRole in RDS SQL Server (AWS Database Blog)](https://aws.amazon.com/blogs/database/leveraging-sqlagentoperatorrole-in-rds-sql-server/)
- [SqlPackage (DACPAC Extract/Publish) (Microsoft Learn)](https://learn.microsoft.com/en-us/sql/tools/sqlpackage/sqlpackage?view=sql-server-ver17)

**Related design documents:** `docs/ARCHITECTURE.md`, `docs/adr/ADR-001-embedding-single-dacpac.md`, `ADR-003-fleet-central-rollup.md`, `ADR-004-outbound-transport.md`, `ADR-005-remediation-tiering.md`, `ADR-006-proactive-perf-loop.md`, `ADR-010-security-model.md`, `docs/research/R3-delivery-mechanics.md`.
