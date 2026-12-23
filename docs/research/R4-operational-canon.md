# R4 — Operational DBA Canon (research)

> Background research from June 2026, before the product was built. It is kept to explain why decisions were made. Where it differs from the code or an ADR, the code and the ADR are right.
>
> The agreed version is [`OPERATIONAL_CANON_v1.md`](../OPERATIONAL_CANON_v1.md).

**Date:** 2026-06-27
**Scope:** Health-check catalog, remediation action catalog, escalation matrix for the aDBA autonomous SQL Server DBA. Target versions through SQL Server 2022.

---

## How to read this

This canon defines **what aDBA detects**, **what it may remediate automatically vs. with approval**, and **how it escalates**. It is deliberately opinionated and grounded in established enterprise practice:

- Microsoft **"Waits and Queues"** methodology and SQL Server product docs.
- **Ola Hallengren** Maintenance Solution (backups, IndexOptimize, integrity checks).
- **Brent Ozar First Responder Kit** — `sp_Blitz` check priorities (priority numbers borrowed below; FRK priority `1` = most urgent / `50` = bad / `200+` = informational), `sp_BlitzBackups`, `sp_BlitzFirst`.
- **Glenn Berry** Diagnostic Information Queries.
- **Paul Randal / SQLskills** wait-stats and tempdb guidance.

**Signal sourcing:** wherever practical, signals map to **SQLWATCH** collectors (decentralised open-source monitor: perf counters, wait stats, file stats, blocking via XE, Agent job history, errorlog). Where SQLWATCH has no native collector, the canon names the DMV/DMF or `sp_*` proc aDBA should run directly. SQLWATCH config tables referenced: `dbo.sqlwatch_config_*`, collector tables `dbo.sqlwatch_logger_*` (e.g. `_performance_counters`, `_wait_stats`, `_index_usage_stats`, `_disk_utilisation`, `_xes_blockers`).

**Decision D2 (remediation autonomy) is tiered:**
- **SAFE-AUTO** — runs automatically, logged + reversible (update stats, cycle errorlog, clear a single plan, kill a *confirmed* blocker behind guards).
- **APPROVAL** — requires a human click (index rebuild, file growth, config change, kill session generally, any DDL).
- When in doubt → **APPROVAL**.

> Thresholds below are **defaults**. Every threshold must be overridable per-instance and per-database in aDBA config, because "normal" is workload-specific (especially PLE, waits, log size). Treat them as starting points, not gospel.

---

# Catalog 1 — HEALTH-CHECK CATALOG

Severity scale used throughout: **Info / Warning / Critical / Emergency** (mapped to escalation in Catalog 3).

## Domain A — Availability & Instance State

| Check | What it detects | Signal source (SQLWATCH / DMV) | Warning | Critical | Severity |
|---|---|---|---|---|---|
| Instance reachable | SQL engine not responding to login/ping | aDBA heartbeat probe (login + `SELECT 1`); SQLWATCH `last_seen` staleness | Probe slow >5s | No response 2 consecutive cycles | Emergency |
| Database state | DB not ONLINE (SUSPECT, RECOVERY_PENDING, EMERGENCY, OFFLINE, RESTORING-stuck) | `sys.databases.state_desc`; SQLWATCH `sqlwatch_meta_database` | Any non-ONLINE user DB | SUSPECT / RECOVERY_PENDING | Critical→Emergency |
| Database read-only/unexpected | DB unexpectedly READ_ONLINE or single-user | `sys.databases.is_read_only`, `user_access_desc` | Unexpected single_user | — | Warning |
| Service account / restart | Unexpected instance restart (uptime reset) | `sys.dm_os_sys_info.sqlserver_start_time` | Uptime <15 min unexpectedly | Repeated restarts | Critical |
| Errorlog severe events | Sev 17–25, 823/824/825 I/O errors, stack dumps | SQLWATCH errorlog collector; `sys.dm_os_ring_buffers`; `xp_readerrorlog` | Sev 17–19 | Sev 20–25, 823/824 | Critical→Emergency |
| Long-running open transaction | Oldest active tran blocking log truncation | `sys.dm_tran_active_transactions`, `DBCC OPENTRAN` | >30 min | >2 h or blocking log reuse | Warning→Critical |

## Domain B — Backups & Recoverability

| Check | What it detects | Signal source | Warning | Critical | Severity |
|---|---|---|---|---|---|
| Full backup recency | No recent FULL/diff backup (FRK P1 "Backups Not Performed Recently") | `msdb.dbo.backupset`; SQLWATCH backup collector | >24 h (per RPO) | >72 h / never | Critical |
| Log backup recency (FULL/BULK recovery) | FULL/BULK_LOGGED DB without log backups (FRK P1 "Full Recovery Mode w/o Log Backups") | `msdb.dbo.backupset` + `sys.databases.recovery_model` | Log backup age > RPO (e.g. 15–60 min) | >4× RPO or none since last full | Critical |
| Backup to same volume as data | Backup target = data/log drive (FRK P1) | `backupmediafamily.physical_device_name` vs `sys.master_files` | Detected | — | Warning |
| Backup to NUL | Log backups discarded to NUL: device (FRK P1) | `backupmediafamily` | Detected | Detected | Critical |
| Backup verification | No `RESTORE VERIFYONLY` / CHECKSUM not used | `backupset.has_backup_checksums` | CHECKSUM off | — | Warning |
| Restore testability / RPO gap | Computed worst-case data loss vs target RPO (`sp_BlitzBackups` style) | `msdb.dbo.backupset` time-series | RPO gap > target | RPO gap > 2× target | Warning→Critical |
| MSDB backup history bloat | `backupset` history never purged (FRK P200) | `msdb` table rowcounts | >6 months retained | — | Info |

## Domain C — Integrity (DBCC CHECKDB)

| Check | What it detects | Signal source | Warning | Critical | Severity |
|---|---|---|---|---|---|
| Last good CHECKDB age | Integrity check stale (FRK P1 ">2 weeks old") | `DBCC DBINFO` `dbi_dbccLastKnownGood`; SQLWATCH/Ola `CommandLog` | >7 days | >14 days | Warning→Critical |
| Corruption detected | CHECKDB / suspect-pages corruption (FRK P1 CheckID 34/89/90) | `msdb.dbo.suspect_pages`; CHECKDB output; errorlog 823/824/825 | suspect_pages rows | CHECKDB reports errors | Emergency |
| CHECKDB never run | DB has no recorded good CHECKDB | `dbi_dbccLastKnownGood = 1900-01-01` | Detected | New restore unverified | Warning |
| Page-level I/O errors | 823/824 (cyclic redundancy / torn), 825 (read-retry) | errorlog collector; `suspect_pages` | 825 retries | 823/824 hard errors | Emergency |

## Domain D — Space & Capacity (data / log / tempdb / disk)

| Check | What it detects | Signal source | Warning | Critical | Severity |
|---|---|---|---|---|---|
| Disk free space (data/log/tempdb volumes) | Volume running out | SQLWATCH `sqlwatch_logger_disk_utilisation`; `sys.dm_os_volume_stats` | <15% or <50 GB | <8% or <20 GB | Warning→Critical |
| Data file % full (autogrow headroom) | File near autogrow / no room to grow | `sys.dm_db_file_space_usage`, `sys.master_files`; SQLWATCH file stats | >85% used | >95% used or autogrow off & full | Warning→Critical |
| Transaction log % used | Log filling; truncation blocked | `sys.dm_db_log_space_usage`; `log_reuse_wait_desc` | >75% used | >90% used | Warning→Critical |
| Log reuse wait | Why log can't truncate (LOG_BACKUP, ACTIVE_TRANSACTION, REPLICATION, AVAILABILITY_REPLICA) | `sys.databases.log_reuse_wait_desc` | Non-NOTHING for >30 min | Log >90% + reuse blocked | Warning→Critical |
| Excessive autogrow events | Frequent small growths (perf hit; IFI for log = zeroing) | SQLWATCH default-trace/file-stat collector | >1 growth/hour | Many growths + IFI off (log) | Warning |
| Log larger than data file | Oversized/runaway log (FRK P50) | `sys.master_files` size compare | Log > data | Log ≫ data + low disk | Info→Warning |
| TempDB file config | 1 data file / uneven sizes / too many (FRK P170) | `tempdb sys.master_files`; `sys.dm_os_sys_info` cores | 1 file or uneven | — | Warning |
| TempDB space pressure | tempdb filling (version store, spills, #temp) | `sys.dm_db_file_space_usage` (tempdb); `sys.dm_db_task_space_usage` | >80% used | >95% or out of space | Warning→Critical |

## Domain E — Performance & Waits (Waits-and-Queues)

| Check | What it detects | Signal source | Warning | Critical | Severity |
|---|---|---|---|---|---|
| Top waits shift | Dominant wait category abnormal vs baseline | SQLWATCH `sqlwatch_logger_wait_stats` (delta); `sys.dm_os_wait_stats` | Wait category >2× baseline | Sustained dominance | Warning |
| PAGEIOLATCH_* | Storage read latency / memory pressure (data not cached) | wait stats + `sys.dm_io_virtual_file_stats` (read latency ms) | avg read latency >20 ms | >50 ms sustained | Warning→Critical |
| WRITELOG | Log write latency (commit stalls) | wait stats + file stats (log write latency) | write latency >5 ms | >15 ms sustained | Warning→Critical |
| RESOURCE_SEMAPHORE | Memory-grant starvation / pressure | wait stats; `sys.dm_exec_query_memory_grants` | Any sustained waits | Pending grants queueing | Warning→Critical |
| CXPACKET / CXCONSUMER | Parallelism — often MAXDOP/CTFP mis-set | wait stats; correlate with MAXDOP/CTFP | High vs baseline | + LATCH access-method waits | Info→Warning |
| SOS_SCHEDULER_YIELD | CPU pressure / runnable queue | wait stats; `sys.dm_os_schedulers` (runnable_tasks) | runnable_tasks >0 sustained | High signal-wait % | Warning |
| Page Life Expectancy | Buffer pool churn (memory pressure) — **baseline per box, NOT 300** | SQLWATCH perf counters `Buffer Manager\PLE` | PLE < instance baseline | PLE collapse w/ PAGEIOLATCH | Warning |
| Buffer cache hit / lazy writes | Memory pressure corroboration | perf counters | — | — | Info |
| Plan cache bloat / single-use plans | Ad-hoc plan churn | `sys.dm_exec_cached_plans`; SQLWATCH | Single-use >40% of cache | — | Info→Warning |
| CPU utilisation (instance) | Sustained high SQL CPU | `sys.dm_os_ring_buffers` (SchedulerMonitor); SQLWATCH perf counter | >80% 15-min avg | >90% sustained | Warning→Critical |
| Signal wait % | CPU pressure ratio (signal vs resource waits) | `sys.dm_os_wait_stats` | >20% | >30% | Warning |

## Domain F — Blocking & Deadlocks

| Check | What it detects | Signal source | Warning | Critical | Severity |
|---|---|---|---|---|---|
| Active blocking chain | Sessions blocked beyond threshold | SQLWATCH XE blocker collector `sqlwatch_logger_xes_blockers`; `sys.dm_exec_requests.blocking_session_id` | Blocked >5 s | Head-blocker blocking >10 sessions or >60 s | Warning→Critical |
| Lead blocker identification | Root blocker session (for kill decision) | `sys.dm_os_waiting_tasks`; blocking XE | Identified | Confirmed + breaching SLA | Critical |
| Deadlocks | Deadlock rate from `system_health` XE | `system_health` ring buffer; SQLWATCH deadlock collector; perf counter `Locks\Number of Deadlocks/sec` | >1/min | Spike vs baseline | Warning |
| Lock waits (LCK_M_*) | Lock contention waits rising | wait stats | LCK category >2× baseline | Sustained, app timeouts | Warning |
| Long blocking + open tran | Blocker holding open transaction | `DBCC OPENTRAN`; `sys.dm_tran_active_transactions` | >1 min | >5 min blocking | Warning→Critical |

## Domain G — SQL Agent Jobs

| Check | What it detects | Signal source | Warning | Critical | Severity |
|---|---|---|---|---|---|
| Job failure | Last run failed | SQLWATCH agent-job collector; `msdb.dbo.sysjobhistory` (run_status=0) | Any failure | Critical job (backup/CHECKDB/Ola) failed | Warning→Critical |
| Job long-running / hung | Job exceeds expected duration | `sysjobactivity`; history avg duration | >2× avg | Hung past window | Warning |
| Job disabled unexpectedly | Maintenance job disabled | `sysjobs.enabled` | Backup/integrity job disabled | — | Warning |
| Jobs without failure alert | Jobs not configured to email on failure (FRK P200) | `sysjobs.notify_*` | Detected | — | Info |
| Agent service stopped | SQL Agent not running | `sys.dm_server_services` | Stopped | Stopped + backups due | Critical |

## Domain H — Security & Configuration Drift

| Check | What it detects | Signal source | Warning | Critical | Severity |
|---|---|---|---|---|---|
| MAXDOP | Default `0` / mis-set (FRK P200) | `sys.configurations`; SQLWATCH config snapshot | =0 on multi-core | — | Warning |
| Cost threshold for parallelism | Left at default `5` (FRK P200) | `sys.configurations` | =5 | — | Warning |
| Instant File Initialization | Not enabled (FRK P50) — slow growth/restore | `sys.dm_server_services.instant_file_initialization_enabled` | Disabled | — | Warning |
| Page verify | Not CHECKSUM (FRK P50) | `sys.databases.page_verify_option_desc` | TORN_PAGE_DETECTION | NONE | Warning→Critical |
| Auto-shrink | Enabled / ran recently (FRK P10) | `sys.databases.is_auto_shrink_on`; default trace | Enabled | Ran recently | Warning |
| Auto-close | Enabled (FRK P10) | `sys.databases.is_auto_close_on` | Enabled | — | Warning |
| Max server memory | Unbounded (default 2 PB) — OS starvation risk | `sys.configurations` | =2147483647 | OS paging | Warning→Critical |
| Optimize for ad hoc workloads | Off on ad-hoc-heavy box | `sys.configurations` | Off + high single-use plans | — | Info |
| Config drift (any) | Tracked setting changed from approved baseline | SQLWATCH config snapshot diff; `sys.configurations` | Drift detected | Security-relevant drift | Info→Warning |
| Sysadmin / CONTROL SERVER sprawl | Excess high-privilege logins (FRK P230) | `sys.server_role_members`, `sys.server_permissions` | New unexpected member | — | Warning |
| `xp_cmdshell` / risky surface | Dangerous features enabled | `sys.configurations` | Enabled | Enabled + public access | Warning→Critical |
| TDE / backup encryption posture | Sensitive DB unencrypted (policy-dependent) | `sys.dm_database_encryption_keys` | Policy violation | — | Info→Warning |

## Domain I — HA/DR (AG / Log Shipping / Mirroring)

| Check | What it detects | Signal source | Warning | Critical | Severity |
|---|---|---|---|---|---|
| AG synchronization health | Replica/DB not HEALTHY / not SYNCHRONIZED (sync-commit) | `sys.dm_hadr_database_replica_states.synchronization_health_desc`, `synchronization_state_desc` | NOT_HEALTHY (PARTIALLY) | NOT_SYNCHRONIZED / NOT_HEALTHY | Critical |
| AG data movement suspended | `is_suspended=1` (FRK P5 "AG Replica Falling Behind") | `dm_hadr_database_replica_states.is_suspended` | Suspended (planned) | Suspended unexpectedly | Critical |
| Log send queue | Primary→secondary backlog | `log_send_queue_size` (KB) | >100 MB sustained | >1 GB | Warning→Critical |
| Redo queue / redo lag | Secondary apply backlog (RPO/RTO risk) | `redo_queue_size`, `redo_rate` → lag seconds | redo lag >30 s or >500 MB | lag >60 s sustained | Warning→Critical |
| Replica connectivity | Replica DISCONNECTED | `dm_hadr_availability_replica_states.connected_state_desc` | — | DISCONNECTED | Critical |
| Failover readiness | Secondary not in expected role / not failover-ready | `dm_hadr_*`; cluster state | Role mismatch | No valid failover target | Critical→Emergency |
| Log shipping latency | Restore/copy lag beyond threshold | `msdb.dbo.log_shipping_monitor_*` | > alert threshold | > out-of-sync threshold | Warning→Critical |

## Domain J — Index & Statistics Health

| Check | What it detects | Signal source | Warning | Critical | Severity |
|---|---|---|---|---|---|
| Stale statistics | Stats outdated vs modification volume | `sys.dm_db_stats_properties` (`modification_counter`); SQLWATCH | mods > ~20% rows or age > N days | Hot table w/ bad estimates | Info→Warning |
| Fragmentation (≥1000 pages) | Index fragmentation (Ola FragLevel1=5% / FragLevel2=30%) | `sys.dm_db_index_physical_stats` (LIMITED); SQLWATCH index stats | 5–30% (reorg) | >30% (rebuild) on large idx | Info→Warning |
| Missing index pressure | High-impact missing index | `sys.dm_db_missing_index_*` DMVs | High improvement_measure | — | Info |
| Unused / duplicate indexes | Write-only or redundant indexes | `sys.dm_db_index_usage_stats`; SQLWATCH `_index_usage_stats` | Writes≫reads, 0 seeks | — | Info |
| Heaps with forwarded records | Heap needing rebuild | `dm_db_index_physical_stats` (forwarded_record_count) | High forwarded fetch | — | Info |
| Auto-update stats async off (hot OLTP) | Stats updates blocking queries | `sys.databases.is_auto_update_stats_async_on` | Policy mismatch | — | Info |

---

# Catalog 2 — REMEDIATION ACTION CATALOG (Decision D2)

> **Default bias: APPROVAL.** SAFE-AUTO is reserved for actions that are low-blast-radius, idempotent or reversible, and unlikely to cause an outage. Every action is **logged** (who/what/when/before-after) and **reversible where possible**.

| # | Issue / trigger | Remediation action | D2 class | Pre-checks / guards | Reversibility / rollback | Notes |
|---|---|---|---|---|---|---|
| 1 | Stale statistics on object | `UPDATE STATISTICS` (or Ola `IndexOptimize @UpdateStatistics='ALL'`) | **SAFE-AUTO** | Skip if rebuild already pending (rebuild updates stats); cap concurrency; avoid peak window if configured; sampled vs FULLSCAN by size | Stats refresh is additive; old stats not recoverable but harmless. Plan churn possible → log plan-cache impact | Low risk and self-correcting |
| 2 | Errorlog huge / unreadable | `sp_cycle_errorlog` (and `sp_cycle_agent_errorlog`) | **SAFE-AUTO** | Ensure >6 retained logs configured first; once/day max | New file started; old retained per log count | Named SAFE-AUTO example. Non-destructive |
| 3 | One bad/bloated plan causing regressions | `DBCC FREEPROCCACHE(plan_handle)` — **single plan only** | **SAFE-AUTO** | Must target a specific `plan_handle` (never instance-wide); confirm plan identified as culprit; rate-limit | Plan recompiles on next exec (self-healing) | Instance-wide `FREEPROCCACHE`/`FREESYSTEMCACHE` is **APPROVAL** |
| 4 | Confirmed lead blocker breaching SLA | `KILL <session_id>` of the **confirmed** head blocker | **SAFE-AUTO (narrow)** | Positively identify lead blocker; verify NOT a system/critical/backup/replication/Agent maintenance session; verify blocking >threshold & >N victims; check no large open tran that will trigger long rollback; allowlist of safe app logins only | **Not reversible** — committed work lost on rollback. Guarded + fully logged. Default may be APPROVAL per site policy | Gareth flagged as *optional* SAFE-AUTO. Recommend: SAFE-AUTO only when blocker matches allowlist + small rollback est.; else APPROVAL |
| 5 | Killing any other session | `KILL <session_id>` (general) | **APPROVAL** | Rollback-cost estimate; identify owner; impact note | Not reversible | Default for all non-allowlisted kills |
| 6 | Log backup overdue (FULL/BULK DB) | Run `BACKUP LOG` (Ola `DatabaseBackup @BackupType='LOG'`) | **SAFE-AUTO** | Only if a backup job exists/intended; valid backup target w/ space; CHECKSUM on; don't break existing chain/tooling | Adds to chain; non-destructive; reversible (delete file) | Backups are additive & safe; strongly recommended auto. Never `WITH TRUNCATE_ONLY`/`NO_LOG` |
| 7 | Full/diff backup overdue | Run `BACKUP DATABASE` (Ola `DatabaseBackup`) | **SAFE-AUTO** | Space check; off-peak if large; CHECKSUM; COPY_ONLY if it would disrupt diff chain | Additive; non-destructive | Same rationale as #6 |
| 8 | CHECKDB stale | Run `DBCC CHECKDB WITH NO_INFOMSGS` (or Ola integrity job) | **SAFE-AUTO (scheduled) / APPROVAL (ad-hoc on prod peak)** | Resource-heavy → schedule off-peak; use `WITH PHYSICAL_ONLY` for VLDBs; snapshot space on busy DB | Read-only check; no data change | Auto-run on schedule is safe; on-demand during peak needs approval due to I/O load |
| 9 | **Corruption detected** | Any repair (`DBCC CHECKDB ... REPAIR_*`) | **APPROVAL (always) + human-DBA escalation** | NEVER auto-repair. Capture full CHECKDB output; prefer restore-from-backup path | `REPAIR_ALLOW_DATA_LOSS` is destructive & irreversible | Emergency escalation; aDBA proposes restore plan, human decides |
| 10 | Data/log file near full | File growth (`ALTER DATABASE ... MODIFY FILE`) | **APPROVAL** | Disk free check; fixed-MB increment; IFI status for data; off-peak for log (zeroing) | Shrinking back is itself risky → not a clean rollback | Config change / capacity action → APPROVAL. Can pre-stage as a 1-click |
| 11 | Disk nearly full | Add file / move file / purge | **APPROVAL** | Human capacity decision | Varies | Never auto-delete data |
| 12 | Index fragmented | `ALTER INDEX REORGANIZE` / `REBUILD` (Ola `IndexOptimize`) | **APPROVAL** | Online vs offline; Enterprise check; log-growth & tempdb (SORT_IN_TEMPDB) impact; AG redo impact; off-peak | Rebuild not cleanly reversible; heavy log | Resource-intensive + can bloat log / stall AG redo → APPROVAL. Schedule via Ola job instead of ad-hoc auto |
| 13 | Missing index recommendation | `CREATE INDEX` | **APPROVAL** | DDL; dedupe vs existing; write-overhead review | `DROP INDEX` (reversible) but disruptive | Any DDL → APPROVAL |
| 14 | Unused/duplicate index | `DROP INDEX` / disable | **APPROVAL** | Confirm truly unused over full cycle (incl. month-end); script `CREATE` for rollback | Recreate from saved DDL | DDL → APPROVAL |
| 15 | Config drift (MAXDOP, CTFP, max memory, IFI, page verify, auto-shrink/close) | `sp_configure` / `ALTER DATABASE SET` | **APPROVAL** | Show before/after; some need restart; respect change window | Re-apply previous value (captured) | Config change → APPROVAL. aDBA can auto-*propose* the exact corrective script |
| 16 | Auto-shrink enabled | `ALTER DATABASE SET AUTO_SHRINK OFF` | **APPROVAL** | — | Reversible (set ON) | Low-risk but still a config change → APPROVAL per D2 |
| 17 | Manual file shrink | `DBCC SHRINKFILE` | **APPROVAL** | Causes fragmentation; rare/justified only | Not cleanly reversible | Almost never auto; APPROVAL + caution note |
| 18 | Failed Agent job (transient) | Retry/restart job (`sp_start_job`) | **SAFE-AUTO (idempotent jobs only)** | Only retry jobs flagged idempotent (e.g. backup/CHECKDB) once; never retry destructive/ETL jobs | Re-runnable | Conservative: retry-once for allowlisted maintenance jobs; otherwise APPROVAL/alert only |
| 19 | AG data movement suspended | `ALTER DATABASE ... SET HADR RESUME` | **APPROVAL** | Confirm cause (disk full / errored); ensure secondary healthy; check it won't mask corruption | Re-suspend possible | HA action → APPROVAL + likely human-DBA escalation |
| 20 | AG failover | Manual/forced failover | **APPROVAL + human-DBA** | Data-loss risk (forced); quorum check | — | Never auto; emergency human decision |
| 21 | Long-running open tran blocking log reuse | Notify owner / (kill = see #4/#5) | **APPROVAL** (kill) | — | — | Prefer alert; kill only via #4 guards |
| 22 | Plan-cache-wide flush | `DBCC FREEPROCCACHE` (instance) | **APPROVAL** | Mass recompile storm risk | Self-heals over time | Distinct from single-plan #3 |

---

# Catalog 3 — ESCALATION MATRIX

Tiers map to the severities used in Catalog 1. Channels assume aDBA can target Email / Teams / Slack / Discord (per the user's fleet, Discord + Email are primary; Teams/Slack optional per deployment).

| Tier | Meaning / examples | Channel(s) | Human-DBA priority escalation? | Ack / SLA (target) | Dedup / throttle guidance |
|---|---|---|---|---|---|
| **Info** | Best-practice drift, tuning suggestions, missing/unused index, MSDB bloat, single-use plan %, CHECKDB scheduled OK | Dashboard + **daily digest email** only | No | None (review in digest) | Roll up into one daily summary; never page. Suppress if unchanged from yesterday |
| **Warning** | Approaching thresholds: disk <15%, log >75%, stats stale, fragmentation, job failed (non-critical), wait-category drift, config drift, blocking >5 s | **Email + Teams/Slack/Discord channel post** (business hours) | No (FYI to on-call DBA) | Acknowledge within **4 business hours** | Dedup by `instance+check+object`; **re-alert only on state change or every 12 h**; auto-resolve notice when cleared |
| **Critical** | Active harm / imminent breach: backup overdue, log >90% & reuse blocked, disk <8%, CHECKDB >14 days, PAGEIOLATCH/WRITELOG sustained high, head-blocker >60 s, AG NOT_SYNCHRONIZED / suspended, critical Agent job (backup/CHECKDB) failed, CPU >90% sustained | **Email + chat channel + @mention on-call**; create ticket | **Yes** — page on-call DBA | Acknowledge within **30 min**; begin work within **1 h** | Dedup per incident; escalate (re-page) if unacked after **30 min**; throttle storms by grouping per-instance into one incident |
| **Emergency** | Outage / data-loss risk: instance down, DB SUSPECT/RECOVERY_PENDING, **corruption / 823/824**, all backups failing, no valid failover target, repeated crashes | **All channels + phone/SMS-equivalent page + immediate ticket**; auto-open incident bridge | **Yes — immediate, primary + secondary on-call** | Acknowledge within **15 min**; continuous until resolved | Never throttle the *first* emergency page; suppress duplicate pages for the *same* incident; auto-escalate to secondary if unacked **10 min** |

### Cross-cutting escalation rules

- **Auto-remediation precedes alerting where SAFE-AUTO applies.** A SAFE-AUTO action that *succeeds* downgrades the notification to **Info** ("auto-remediated: X"); a SAFE-AUTO action that *fails* escalates one tier and notifies.
- **APPROVAL actions** surface as an actionable card (1-click approve/deny) in the chat channel at the issue's tier, with the exact script, guards, and rollback shown. Approval requests for Critical/Emergency also page.
- **Quiet hours / maintenance windows:** Info+Warning suppressed to digest during configured windows; Critical/Emergency always alert.
- **Flap protection:** require N consecutive cycles (default 2) before firing Warning/Critical; auto-resolve after M clear cycles to avoid flapping.
- **Acknowledgement & ownership:** every Critical/Emergency tracks ack owner; unacked → auto-escalate per tier SLA above.
- **Every alert links** to the underlying signal (DMV query / SQLWATCH chart) and the proposed remediation card for traceability.

---

## Sources

- SQLWATCH (open-source SQL Server monitor) — collectors, config & logger tables: https://github.com/marcingminski/sqlwatch , https://sqlwatch.cloud/
- Brent Ozar First Responder Kit — `sp_Blitz` checks by priority: https://github.com/BrentOzarULTD/SQL-Server-First-Responder-Kit/blob/dev/Documentation/sp_Blitz_Checks_by_Priority.md ; `sp_Blitz`: https://www.brentozar.com/blitz/ ; `sp_BlitzBackups` (RPO/RTO): https://github.com/BrentOzarULTD/SQL-Server-First-Responder-Kit/issues/866
- Brent Ozar — Five SQL Server Settings to Change: https://www.brentozar.com/archive/2013/09/five-sql-server-settings-to-change/ ; CXPACKET/MAXDOP: https://www.brentozar.com/archive/2013/08/what-is-the-cxpacket-wait-type-and-how-do-you-reduce-it/ ; TempDB files: https://www.brentozar.com/archive/2014/05/tell-need-tempdb-files/
- Ola Hallengren — Index & Statistics Maintenance (FragLevel1=5 / FragLevel2=30, PageCountLevel=1000): https://ola.hallengren.com/sql-server-index-and-statistics-maintenance.html ; tuning defaults: https://www.brentozar.com/archive/2014/12/tweaking-defaults-ola-hallengrens-maintenance-scripts/
- Microsoft Learn — `sys.dm_os_wait_stats`: https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-os-wait-stats-transact-sql ; Cost threshold for parallelism: https://learn.microsoft.com/en-us/sql/database-engine/configure-windows/configure-the-cost-threshold-for-parallelism-server-configuration-option ; Reduce allocation (tempdb) contention: https://learn.microsoft.com/en-us/troubleshoot/sql/database-engine/performance/recommendations-reduce-allocation-contention ; Autogrow/autoshrink considerations: https://learn.microsoft.com/en-us/troubleshoot/sql/database-engine/database-file-operations/considerations-autogrow-autoshrink
- Microsoft Learn — AG data sync not healthy: https://learn.microsoft.com/en-us/sql/database-engine/availability-groups/windows/data-synchronization-state-of-some-availability-database-is-not-healthy ; AG suspended: https://learn.microsoft.com/en-us/sql/database-engine/availability-groups/windows/availability-database-is-suspended ; Monitor AG performance (send/redo queue): https://github.com/MicrosoftDocs/sql-docs/blob/live/docs/database-engine/availability-groups/windows/monitor-performance-for-always-on-availability-groups.md ; Long send queueing: https://learn.microsoft.com/en-us/troubleshoot/sql/database-engine/availability-groups/troubleshooting-log-send-queuing-in-alwayson-availability-group ; Redo queueing: https://learn.microsoft.com/en-us/troubleshoot/sql/database-engine/availability-groups/troubleshooting-recovery-queuing-in-alwayson-availability-group
- SQLskills (Paul Randal) — Wait Statistics methodology: https://www.sqlskills.com/blogs/paul/wait-statistics-or-please-tell-me-where-it-hurts/ ; RESOURCE_SEMAPHORE: https://www.sqlskills.com/help/waits/resource_semaphore/ ; TempDB contention: https://www.sqlskills.com/blogs/paul/the-accidental-dba-day-27-of-30-troubleshooting-tempdb-contention/ ; Updating stats with Ola's script (Erin Stellato): https://www.sqlskills.com/blogs/erin/updating-statistics-with-ola-hallengrens-script/
- SQLShack — Measuring AG synchronization lag: https://www.sqlshack.com/measuring-availability-group-synchronization-lag/ ; CXPACKET troubleshooting: https://www.sqlshack.com/troubleshooting-the-cxpacket-wait-type-in-sql-server/
- MSSQLTips — Monitor transaction log free space: https://www.mssqltips.com/sqlservertip/3617/monitor-sql-server-transaction-log-file-free-space/
- Erik Darling (Darling Data) — `sp_PerfCheck` / MAXDOP & CTFP guidance: https://erikdarling.com/sp_perfcheck/ , https://erikdarling.com/setting-maxdop-and-cost-threshold-for-parallelism/
