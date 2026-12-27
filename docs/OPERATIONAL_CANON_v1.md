# aDBA — v1 Operational Canon

> **Purpose:** the authoritative v1 cut of *what aDBA watches, what it auto-fixes, and how it escalates* — distilled from `docs/research/R4-operational-canon.md` and decisions D2 (tiered remediation), D5 (proactive perf), D8 (adaptive thresholds). Scope = v1 platforms (Box / EC2 / Azure SQL MI). It covers domains A to J. Domains K to N were added later and are described in [check-catalog-impl.md](check-catalog-impl.md), which also records the exact values shipped.
>
> Defaults below are *starting points*; per **ADR-012** most are **adaptive** (dynamic per-instance baselines with a static floor/ceiling), so the numbers are guard-rails, not the trigger.

## 1. Health-check catalog (v1 domains)

Legend — Sev: I=Info W=Warning C=Critical E=Emergency · Adaptive: ✅ baseline-driven, ⛳ static threshold only.

| # | Check | Detects | Signal source | Default warn / crit | Sev | Adaptive |
|---|-------|---------|---------------|---------------------|-----|----------|
| A1 | Instance up / responsive | Service down, login storms | heartbeat, `sys.dm_os_sys_info` | n/a / unreachable | E | ⛳ |
| A2 | DB state | Not ONLINE, suspect, RO unexpected | `sys.databases.state_desc` | — / not ONLINE | C | ⛳ |
| A3 | Crash dumps | SQL Server is crashing | dump files in the error log folder | ≥1 / ≥3 in 7 days | C | ⛳ |
| B1 | Full backup age | Recoverability gap | `msdb..backupset` | >25h / >49h | C | ⛳ |
| B2 | Log backup age (FULL recovery) | Log chain / log growth risk | `msdb..backupset` | >2h / >4h | C | ⛳ |
| B3 | Backup verifiable | Untested/failed backups | RESTORE VERIFYONLY / Ola log | any fail | C | ⛳ |
| C1 | CHECKDB age | Undetected corruption | last known good DBCC | >7d / >14d | W→C | ⛳ |
| C2 | Corruption detected | Page/consistency errors | `suspect_pages`, errorlog 823/824/825 | any | **E** | ⛳ |
| D1 | Data/log free space | Out-of-space outage | `sys.dm_db_file_space_usage`, file size | <20% / <10% | C | ✅ |
| D2 | Disk/volume free | Volume full | DMV (`dm_os_volume_stats`) / Azure Monitor on MI | <15% / <7% | C | ✅ |
| D3 | tempdb pressure | Contention / runaway | tempdb usage, waits | baseline dev | W | ✅ |
| D4 | Crash dump space | Dumps fill the disk | same files, space that can be freed | >5 GB / >20 GB | W | ⛳ |
| E1 | Wait-stat regression | Emerging perf problem | `dm_os_wait_stats` vs baseline | baseline dev | W | ✅ |
| E2 | Plan regression / bad plans | Query slowdowns | query/procedure stats | baseline dev | W | ✅ |
| E3 | PLE / memory pressure | Memory starvation | perf counters | baseline (not the 300 myth) | W | ✅ |
| F1 | Blocking chains | Lead-blocker stalls | XE blockers, `sp_WhoIsActive` | >30s / >120s | W→C | ✅ |
| F2 | Deadlocks | Aborted transactions | XE deadlock graph | rate vs baseline | W | ✅ |
| G1 | Agent job failures | Maintenance/ETL not running | `msdb` job history | any fail | W→C | ⛳ |
| G2 | Long-running / hung jobs | Stuck maintenance | job activity | >baseline×N | W | ✅ |
| H1 | Config drift (best-practice) | MAXDOP, cost threshold, IFI, page verify, auto-shrink/close, etc. | `sys.configurations`, DB options | any deviation | I→W | ⛳ |
| J1 | Stats staleness | Bad cardinality → slow plans | `sys.dm_db_stats_properties` | baseline / modploys | W | ✅ |
| J2 | Index fragmentation / health | Scans, bloat | index physical stats | >baseline | I→W | ✅ |
| J3 | Missing / unused indexes | Tuning opportunities | missing-index + usage DMVs | advisory | I | ✅ |
| B4 | Test restores | A backup that cannot be restored | `adba.restore_test` | last test failed, or >60 days without a pass | C | ⛳ |
| I1 | Restart or failover | SQL Server restarted, or moved to another server | `adba.availability_event` | in the last hour | W | ⛳ |
| I2 | Cluster member down | Failover may not work | `sys.dm_os_cluster_nodes`, `sys.dm_hadr_cluster_members` | any | C | ⛳ |
| I3 | Availability group health | A copy is disconnected, suspended or not healthy | `sys.dm_hadr_*` | any | C | ⛳ |
| I4 | Availability group lag | A copy is falling behind | `sys.dm_hadr_database_replica_states` | >5 min / >15 min | W | ⛳ |

## 2. Remediation action catalog (tiered)

**SAFE-AUTO** = runs automatically inside a maintenance window, logged + reversible. **APPROVAL** = proposed as a one-click magic-link card. *When in doubt → APPROVAL.*

| Issue | Action | Tier | Guards / pre-checks | Reversible? |
|-------|--------|------|---------------------|-------------|
| Stale stats (J1) | UPDATE STATISTICS | **SAFE-AUTO** | window; sampled | n/a (safe) |
| Bad cached plan (E2) | Clear *single* plan by handle | **SAFE-AUTO** | never instance-wide | n/a |
| Errorlog huge | Cycle errorlog | **SAFE-AUTO** | — | n/a |
| Overdue backup (B1/B2) | Run backup **within configured window** | **SAFE-AUTO** | window; provider per platform (BACKUP T-SQL on Box/EC2/MI-to-URL) | additive/safe |
| CHECKDB overdue (C1) | Run scheduled CHECKDB | **SAFE-AUTO** | window; off-peak | read-only |
| Idempotent maint job failed (G1) | Retry once | **SAFE-AUTO** | idempotent only | n/a |
| Confirmed lead blocker (F1) | **Kill the blocker** | **SAFE-AUTO (guarded)** *(on by default)* | app-allowlist + small-rollback + victim-count guards; fail any guard → APPROVAL | session-level |
| Index fragmentation (J2) | Rebuild/reorg | **APPROVAL** | window; size/log impact | re-runnable |
| Data or log file nearly full (D1) | Grow file | **APPROVAL** | disk headroom check; never offered for a full volume (D2) | shrink = separate approval |
| Config drift (H1) | Change `sp_configure`/DB option | **APPROVAL** | capture prior value | yes (prior value stored) |
| Old crash dumps (D4) | Delete dumps over 7 days old, keep the newest two | **APPROVAL** | only SQL Server's own dump files | no |
| Runaway session | Kill session (non-blocker) | **APPROVAL** | — | session-level |
| Corruption (C2) | Repair | **APPROVAL + ALWAYS pages a human** | never auto-repair | — |
| Any DDL / AG failover / shrink | — | **APPROVAL** | — | varies |

## 3. Escalation matrix

| Tier | Channels | Human-DBA escalation? | Ack / SLA | Dedup / throttle |
|------|----------|-----------------------|-----------|------------------|
| **Info** | daily digest only | no | — | rolled into digest |
| **Warning** | chat (Teams/Slack/Discord) + email | no (business hours) | 4h | dedup by instance+check+object; flap-protect |
| **Critical** | page on-call | **yes** | 30m, re-page if unacked | dedup; suppress repeats |
| **Emergency** | all channels + primary **and** secondary page | **yes (priority human path)** | 15m | **never throttle a first Emergency** |

**Key behaviours:** a successful SAFE-AUTO action **downgrades** the notice to Info ("auto-remediated — what/why/before-after"); a **failed** SAFE-AUTO **escalates** one tier. Emergency always also alerts locally even in centralised mode (a central-node outage must never silence a page).

## 4. Adaptive thresholds (ADR-012)

Checks marked ✅ compute a **dynamic threshold per instance** from rolling baselines (mean/σ bands, percentiles, day-of-week/hour seasonality, EWMA), bounded by a static floor/ceiling and overridable per check. Recoverability/integrity/availability checks (A,B,C, backup ages) stay ⛳ **static** — "no backup in 25h" is wrong everywhere regardless of workload. The method is deterministic; no machine learning is involved.

---

## 5. Shipped defaults, and how to change them

1. **Automatic fixes.** The SAFE-AUTO set above is on by default, including the guarded kill-blocker. Install with `-DetectionOnly` to watch without fixing, or move a single action to APPROVAL in `adba.action_catalog`.
2. **Thresholds.** Static values and adaptive sensitivity are configuration data. Change them per check with `scripts/Set-aDBAConfig.ps1`.
3. **Config drift (H1)** asks for approval, then makes the change in the next maintenance window. It is never automatic.
4. **Maintenance window.** One window ships, `Default nightly`, 01:00 to 05:00 every day in the server's local time. Automatic backups, CHECKDB, statistics updates and the other window-gated actions wait for it. Edit `adba.maintenance_window` to match your own quiet hours.
5. **Severity and routing** live in `adba.check_meta` and `adba.notification_route`.
