# ADR-002 — Drop list: what we strip from SQLWATCH

- Status: **Accepted**, implemented
- Date: 2026-06-27
- Source: [R1](../research/R1-sqlwatch-componentisation.md) §2 (KEEP/DROP table)

## Context
Embedding is "remove objects, respecting intra-schema dependencies" (R1 §0). We drop what aDBA doesn't need, while never breaking the 95 FK chains (logger facts → meta dims → snapshot header → config).

## Decision — DROP
| Object / module | Why |
|---|---|
| **CLR proc `StreamPerformanceCounters`** (+ db-level `Trustworthy=True`, `PermissionSet=UNSAFE`) | Empty placeholder doing nothing, yet forces a privilege-escalation posture. Dropping it → `Trustworthy=OFF`, no UNSAFE assembly. Free security win. **Remove the CLR proc and the DB-level settings together.** |
| **Central repository** (`usp_sqlwatch_repository_*`, `usp_sqlwatch_config_repository_*`, repo agent jobs, `sqlwatch_meta_repository_*`, `sqlwatch_stage_repository_*`, the `trg_..._central_repository` trigger) | Replaced by aDBA's fresh push-based rollup (ADR-003). The SQLWATCH design relies on linked servers + **DB-stored credentials** (`sql_user`/`sql_secret`) — violates "no secrets in DB". |
| **`Project.SqlWatchImport`** (C# console importer) | Only used by central repository. Removes a compiled binary from the product. |
| **`dbachecks*` tables** (`dbachecksChecks`, `dbachecksResults`) | Legacy dbatools-checks integration. **Verify nothing references before removing.** |
| **Azure Monitor report** (`REPORT-AZMONITOR` job, `Azure Workbook.json`) | Azure-specific; out of aDBA's on-prem-first scope. |
| **Power BI dashboard** (`SqlWatch.Dashboard` `.pbit`) | aDBA ships its own HTML reports. Not included in the product. |
| **`sql_user` / `sql_secret` / `linked_server_name` columns** on the instance registry | Secrets-in-DB; superseded by `adba.instance` (ADR-003/010). |

## Decision — KEEP (for completeness; full list in R1 §2)
Collectors (perf/wait/file/disk/errorlog/sysconfig/XE; heavyweight ones default-OFF via config), check engine, **action engine + `sqlwatch_meta_action_queue`** (the remediation seam), report engine (trimmed to email/HTML), config-as-data, **all `sqlwatch_meta_*`/`sqlwatch_stage_*`** (FK-required), retention/self-maintenance, Service Broker `sqlwatch_exec` (Express fallback + async). `whoisactive` collector KEEP-but-make-optional (external `sp_WhoIsActive` dependency).

## Consequences
- Publishing aDBA with **`DropObjectsNotInSource=true`** over a database that already holds a full SQLWATCH install will drop these objects. The shipped publish profile leaves the option off. If you turn it on, run a **DeployReport** first (R1 §3).
- Removing the CLR object is the trigger to flip `Trustworthy=OFF` in the project (ADR-001/010).
- Publishing over an older SQLWATCH install effectively upgrades it to the curated 4.11 subset, so treat that as a migration and review the DeployReport.
