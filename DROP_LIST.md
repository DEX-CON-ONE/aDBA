# DROP_LIST — SQLWATCH objects intentionally excluded from aDBA

> Living document. Authoritative policy: **ADR-002 (Drop list)**. This file is the
> concrete, object-level ledger of what the curated vendoring **excludes** and why.
> It explains what is missing if you compare aDBA with a full SQLWATCH install.
>
> Upstream baseline: **SQLWATCH 4.11.0.576**, source tree at
> `SqlWatch.Monitor/Project.SqlWatch.Database/dbo/`. Companion: **/VENDORED.md** (the KEEP closure).

## Status

Applied. None of the objects listed here is in the aDBA DACPAC. The kept objects are listed in
/VENDORED.md, and §Ripples records how references to dropped objects were resolved.

## Curation policy

- **Drop, don't disable.** Excluded objects are not copied into the project at all.
  Heavyweight collectors that we *keep* are instead defaulted OFF via config — that is
  *keep-but-disable*, not a drop (see /VENDORED.md).
- **Never break references.** SQLWATCH has ~95 FK chains plus inline triggers and views
  that reach across modules. A drop must not orphan a kept object or leave an unresolved
  reference (SSDT build error SQL71501). Every cross-module reference from a kept object
  into a dropped object is resolved in §Ripples.
- **Security first.** Anything that stores secrets in the DB or forces a privilege
  escalation posture is dropped.

---

## DROP set (exact objects)

### D1 — CLR proc + assembly + DB-level security posture
| Object | Type | File |
|---|---|---|
| `StreamPerformanceCounters` | CLR proc (C#) | `dbo/Procedures/CLR/StreamPerformanceCounters.cs` |
| `dbo.GetPerformnaceCounterData` | CLR TVF (from the assembly) | (assembly-defined; not a `.sql` file) |
| The CLR assembly + `PERMISSION_SET = UNSAFE` | assembly | (project-level) |
| DB option `Trustworthy = True` | db setting | `aDBA.Database.sqlproj` |
| DB option `PermissionSet = UNSAFE` | db setting | `aDBA.Database.sqlproj` |

**Why:** the CLR proc body is an empty placeholder ("THIS IS TO DO") doing nothing, yet its
presence forces `Trustworthy=True` + an `UNSAFE` assembly at db level — a privilege-escalation
surface for zero benefit. Dropping it lets aDBA ship `Trustworthy=False`, no CLR (ADR-002/010).
**Set in the project.** See ripple R-CLR.

### D2 — Central repository (multi-instance import)
Procedures (`dbo/Procedures/`):
- `usp_sqlwatch_repository_get_remote_data`
- `usp_sqlwatch_repository_populate_tables_to_import`
- `usp_sqlwatch_repository_remote_table_enqueue`
- `usp_sqlwatch_repository_remote_table_dequeue`
- `usp_sqlwatch_repository_remote_table_import`
- `usp_sqlwatch_repository_remote_table_import_worker`
- `usp_sqlwatch_config_repository_add_remote_instance`
- `usp_sqlwatch_config_repository_create_linked_server`
- `usp_sqlwatch_config_repository_create_agent_jobs`

Tables (`dbo/Tables/`):
- `sqlwatch_meta_repository_import_queue`
- `sqlwatch_meta_repository_import_status`
- `sqlwatch_meta_repository_import_thread`
- `sqlwatch_stage_repository_tables_to_import`

Triggers (inline in **kept** table files — to be **excised**, not whole-file dropped):
- `trg_sqlwatch_config_sql_instance_central_repository` (in `sqlwatch_config_sql_instance.sql`)
- `trg_sqlwatch_meta_server_delete_import_status` (in `sqlwatch_meta_server.sql`)

**Why:** aDBA is per-instance; the central-repository pull model relies on linked servers +
**DB-stored credentials** (violates "no secrets in DB"). Replaced by aDBA's HMAC push rollup
(ADR-003). See ripples R-INST, R-SRV, R-DIAG.

### D3 — `Project.SqlWatchImport` (C# console importer)
Whole external project `Project.SqlWatchImport/` (not under `dbo/`). Only used by the central
repository → not vendored, not referenced by the DACPAC. No ripple inside the DB project.

### D4 — `dbachecks*` integration tables
| Object | File |
|---|---|
| `dbachecksChecks` | `dbo/Tables/dbachecksChecks.sql` |
| `dbachecksResults` | `dbo/Tables/dbachecksResults.sql` |

**Why:** legacy dbatools-checks integration. **Verified FK-clean:** a repo-wide grep for
`dbachecks` matches only these two files — no FK, proc, view, or trigger in the kept set
references them. Safe to drop with no ripple.

### D5 — Azure Monitor report
- SQL Agent job `SQLWATCH-[db]-REPORT-AZMONITOR` (created by `usp_sqlwatch_config_create_default_agent_jobs`)
- `Azure Workbook.json` (external asset)

**Why:** Azure-specific; out of aDBA's on-prem-first scope. Ripple R-JOBS (trim the job-creation proc).

### D6 — Power BI dashboard
- `SqlWatch.Dashboard/` (`.pbit`) — external asset, **not** in the DACPAC. No DB-project ripple.

### D7 — Secrets-in-DB columns on the instance registry
On **kept** table `sqlwatch_config_sql_instance` (`dbo/Tables/sqlwatch_config_sql_instance.sql`):
- column `linked_server_name nvarchar(255)`
- column `sql_user varchar(50)`
- column `sql_secret varchar(255)`

**Why:** secrets-in-DB; superseded by `adba.instance` (ADR-003/010). The table itself is **kept**
(retention + meta join to it). See ripple R-INST.

---

## Ripples (cross-module references from KEPT objects into DROPPED objects)

> These are the exact edits the vendor must make to kept files so the build resolves.
> Each was found by grepping the source tree for references to the dropped objects.

| ID | Kept file (edit) | What references a dropped object | Required action |
|---|---|---|---|
| **R-INST** | `Tables/sqlwatch_config_sql_instance.sql` | (a) cols `linked_server_name`,`sql_user`,`sql_secret` [D7]; (b) inline trigger `trg_sqlwatch_config_sql_instance_central_repository` reads `sqlwatch_stage_repository_tables_to_import` and EXECs `usp_sqlwatch_repository_populate_tables_to_import` [D2] | Drop the 3 columns. **Excise** the `..._central_repository` trigger entirely. **KEEP** the sibling `trg_sqlwatch_config_sql_instance_sanitise` trigger (no repo dependency). |
| **R-SRV** | `Tables/sqlwatch_meta_server.sql` | inline trigger `trg_sqlwatch_meta_server_delete_import_status` deletes from `sqlwatch_meta_repository_import_status` [D2] | **Excise** that trigger. **KEEP** the sibling `trg_sqlwatch_meta_server_delete_header` trigger (references kept snapshot header). |
| **R-DIAG** | `Views/vw_sqlwatch_help_diagnostics.sql` | SELECT branch reads `sqlwatch_meta_repository_import_status` [D2] | **Trim** the repository-import diagnostics branch (the UNION/subquery sourcing `sqlwatch_meta_repository_import_status`). Keep the rest of the view. |
| **R-JOBS** | `Procedures/usp_sqlwatch_config_create_default_agent_jobs.sql` | builds `REPORT-AZMONITOR` [D5] and the repository agent jobs [D2] | **Remove** the `REPORT-AZMONITOR` job row and any repository job rows from the `##sqlwatch_jobs` build. Leave the LOGGER/INTERNAL jobs. (Behaviour-only; not a build-break, but required so a fresh deploy doesn't recreate dropped surface.) |
| **R-CLR** | `aDBA.Database.sqlproj` + dynamic-SQL collectors | `usp_sqlwatch_logger_performance` and `usp_sqlwatch_internal_add_performance_counter` gate a CLR path behind `ufn_sqlwatch_get_clr_collector_status()` and call `dbo.GetPerformnaceCounterData` **inside `sp_executesql` string literals** [D1] | **No build break:** the CLR TVF is only named inside dynamic-SQL strings (SSDT does not validate those), and the path is gated OFF by config id 21 (default 0). **KEEP** both status functions `ufn_sqlwatch_get_clr_status` (reads `sys.configurations`) and `ufn_sqlwatch_get_clr_collector_status` (reads config) — they are pure T-SQL, have **no** assembly dependency, and are called by kept collectors. Just ensure config id 21 stays default-OFF and set `Trustworthy=False`, no assembly, in the sqlproj. |

### Why these are the *only* ripples
A repo-wide grep over `dbo/` for each dropped family returned references **only** from:
- the repository procs themselves (dropped as a set, internally consistent),
- the four kept files above (R-INST/R-SRV/R-DIAG/R-JOBS),
- the two CLR-status functions (kept; R-CLR).

`dbachecks*` [D4] is referenced **nowhere** outside its own two files → zero ripple.
No kept FK constraint targets any `*_repository_*` table (grep for `references ... repository`
returned nothing outside the dropped set). The 95 FK chains bind logger facts → meta dims →
snapshot header → config, **none** of which are in the drop set, so the FK graph stays intact.

---

## Convergence note
The shipped publish profile leaves `DropObjectsNotInSource` off. If you turn it on and publish over
a database that holds a full SQLWATCH install, the CLR proc, repository objects, dbachecks tables
and secret columns are dropped. Run a SqlPackage **DeployReport** first and read it.

## Per-object drop ledger
The DROP set above (D1–D7) plus the Ripples table is the authoritative per-object ledger.
Each *kept* object's provenance is in /VENDORED.md.
