# aDBA — System Architecture

> This is the design blueprint for aDBA. It ties together the decision records in [`docs/adr/`](adr/): component map, data flow, schema strategy, the **fleet-first multi-instance model**, the **remediation engine**, the **proactive performance loop**, and the **security model**. Background research is in [`docs/research/`](research/).
>
> **It describes the target design, and not all of it has shipped.** The next section says what is in the product today. Decision codes such as D2 and research codes such as R1 are explained in [`docs/README.md`](README.md#codes-used-in-these-documents).

Target platform: **SQL Server 2019 and later**, tested on 2019, 2022 and 2025. Security mandate: least-privilege; **secrets NEVER in the database**.

---

## Implementation status

| Area | In the product today | Still design only |
|---|---|---|
| Collection and checks | Embedded SQLWATCH collectors, 37 checks in 14 domains, 13 baselined metrics ([check catalogue](check-catalog-impl.md)) | |
| Failover | Restart, failover, cluster node and availability group checks. Backup and CHECKDB work follows the right replica ([guide](CLUSTERS.md)) | Log-shipping latency |
| Remediation | Action catalogue, tiers, guards, maintenance windows, dispatcher, worker, append-only audit ([remediation engine](remediation-engine-impl.md)) | |
| Performance loop (§6.2) | Delivered through the check catalogue, adaptive thresholds and the remediation engine | Separate `perf_signal` / `perf_finding` objects |
| Notifications and approvals | Email, Teams, Slack, Discord and pager delivery, magic-link approvals, escalation ([notification fabric](notification-fabric-impl.md)) | |
| Fleet (§3.2, §5) | Each instance is self-sufficient. A central node collects signed summaries, shows every server on one page and alerts when one stops reporting ([central view](central-view.md)) | On-demand drill-down from the central node, sending every server's alerts from the central node, enrolment by approval link |
| Install and update | `Install-aDBA.ps1` installs, and upgrades when re-run with a newer DACPAC | Self-update job |
| The app | Health, changes, activity and settings for one server, with named sign-in ([Quick Start](../QUICKSTART.md#5-open-the-app)) | One app for every server; the [central view](central-view.md) is read-only |
| Security (§9) | No secrets in the database, no CLR, `TRUSTWORTHY OFF`, single-use expiring approval links, sign-in and roles for people, database roles, and a limited login for detection jobs with `-LeastPrivilege` | A separate role for the remediation worker, whose job runs as an administrator, and code signing: the design calls the sender "signed", but the scripts in this repository carry no signature, so sign them with your own certificate if your policy needs it |

Some objects shipped under different names from the ones used in the design text below:

| Design name | Shipped as |
|---|---|
| `adba.outbound_queue` | `adba.outbound_message` |
| `adba.audit_action` and `adba.rollback_script` | `adba.remediation_audit` (before and after snapshots in one append-only row) |
| `adba.guard_*` | `adba.guard_definition` |
| `adba.severity_channel_map` | `adba.notification_route` |
| `adba.config_*` | `adba.config` |
| `adba.usp_rollup_ingest` | `adba.usp_rollup_receive` |
| `adba.fleet_incident` | `adba.incident`, and `adba.vw_fleet_finding` for each server's open findings |
| `Install-aDBA -Role` | `Install-aDBA.ps1 -NodeRole` |

Planned work is listed in the [roadmap](ROADMAP.md).

---

## 0. The ten core decisions (ADR index)

| ADR | Title | One-line |
|-----|-------|----------|
| [001](adr/ADR-001-embedding-single-dacpac.md) | Embedding & DACPAC layout | Vendor a curated SQLWATCH subset into one aDBA-owned SSDT project; keep `dbo` names, add `adba` schema; one DACPAC, one version. |
| [002](adr/ADR-002-drop-list.md) | Drop list | Drop central-repository feature, the C# importer, Azure Monitor report, Power BI dashboard, and the CLR proc (→ `Trustworthy=False`). |
| [003](adr/ADR-003-fleet-central-rollup.md) | **Fleet-first multi-instance** | Decentralised self-collection + a **fresh aDBA central rollup** (NOT SQLWATCH's repo): **push** thin summaries over an outbound channel, pull-by-exception for drill-down, central node owns identity/registration and escalation. |
| [004](adr/ADR-004-outbound-transport.md) | Outbound transport | SQL Agent job → signed PowerShell sender draining a queue table. Not `sp_invoke_external_rest_endpoint`. |
| [005](adr/ADR-005-remediation-tiering.md) | Tiered remediation engine | SAFE-AUTO allowlist vs APPROVAL, DB-configured maintenance windows, kill-blocker guards, reversibility capture, full audit. |
| [006](adr/ADR-006-proactive-perf-loop.md) | Proactive perf detect-&-fix | Baseline-aware signal evaluation → safe fixes auto, risky proposed, each with a detailed "what & why" notification. |
| [007](adr/ADR-007-notification-fabric.md) | Notification fabric | Channel-neutral core + per-channel adapters (Email/Teams-Workflows/Slack/Discord); rendered payload in queue; digest + detailed templates. |
| [008](adr/ADR-008-approval-escalation.md) | Approval + escalation | HMAC magic-link → tiny endpoint flips a flag → job executes; 4-tier severity→channel routing with priority human path, dedup, flap-protection. |
| [009](adr/ADR-009-install-autoupdate.md) | Install + auto-update | One-command self-configuring install; declarative schema-compare + append-only version table + idempotent migrations; self-update job watching GitHub Releases. |
| [010](adr/ADR-010-security-model.md) | Security model | Least-privilege login matrix, secrets in OS credential store / sender vault, multi-instance trust boundary, blast-radius controls. |

---

## 1. Topology (fleet-first)

aDBA is **decentralised collection + central aggregation** from day one (D6). Every monitored instance runs a **complete, self-sufficient aDBA database** — it collects, checks, remediates and can notify entirely on its own. A nominated **central (rollup) node** is *the same aDBA build* running with its rollup role switched on; it adds a single-pane view, cross-fleet escalation, and the approval/notification egress for the whole fleet.

> **Key reconciliation of R1 vs D6:** R1 said *drop SQLWATCH's central-repository*. We do — see ADR-002. The central-repo feature pulls **raw fact tables** across **linked servers** using **credentials stored in the database** (`sqlwatch_config_sql_instance.sql_user`/`sql_secret`), which is heavy, brittle on 2022, and a direct violation of "no secrets in the DB". ADR-003 replaces it with a **fresh aDBA rollup**: agents **push thin, pre-aggregated summaries** to the central node over the existing outbound sender; the central node **pulls only on demand** for drill-down. No linked servers, no DB-stored credentials, far smaller surface.

```mermaid
flowchart TB
    subgraph Fleet["Monitored fleet (decentralised — each fully autonomous)"]
        direction LR
        subgraph N1["Instance A — aDBA DB"]
            C1[Collectors] --> CK1[Check engine]
            CK1 --> RM1[Remediation engine]
            CK1 --> NQ1[(outbound queue)]
            RM1 --> NQ1
        end
        subgraph N2["Instance B — aDBA DB"]
            C2[Collectors] --> CK2[Check engine] --> RM2[Remediation] --> NQ2[(outbound queue)]
        end
    end

    S1[[Signed PS sender A]] -. drains .- NQ1
    S2[[Signed PS sender B]] -. drains .- NQ2

    subgraph Central["Central rollup node — aDBA DB (role=central)"]
        RX[(adba.rollup_inbox)] --> AGG[Rollup aggregator] --> FV[Fleet views / single pane]
        AGG --> ESC[Cross-fleet escalation router]
        APP[Approval endpoint + magic-link verifier]
    end

    S1 -- push summary (HTTPS, HMAC) --> RX
    S2 -- push summary (HTTPS, HMAC) --> RX
    ESC --> CH{{Email · Teams · Slack · Discord · Pager}}
    APP -- flips approval flag --> NQ1
    APP -- flips approval flag --> NQ2

    Central -. pull-by-exception (read-only, on demand) .-> N1
    Central -. pull-by-exception .-> N2
```

**Roles** (one DB build, role chosen at install by `adba.config` key `node_role`):
- `standalone` — collects/checks/remediates/notifies locally; no rollup. (Smallest install.)
- `agent` — same, **plus** pushes summaries to a configured central node; can still notify locally for local-only severities.
- `central` — an `agent` (it monitors its own host too) **plus** runs the rollup inbox, fleet views, cross-fleet escalation, the approval endpoint, and is the **single egress** for fleet notifications by default.

A small shop runs one `standalone`. A fleet runs N `agent`s + one `central`. Notification egress can be **centralised** (default — agents push, central notifies) or **per-instance** (each agent notifies directly) — a config switch, see §6 and ADR-008.

---

## 2. Logical component map (inside one aDBA database)

```mermaid
flowchart TB
    subgraph dbo["dbo — embedded curated SQLWATCH subset (names preserved)"]
        COLL["Collectors usp_sqlwatch_logger_*\n→ sqlwatch_logger_* facts + sqlwatch_meta_* dims"]
        CHK["Check engine usp_sqlwatch_internal_process_checks\n← sqlwatch_config_check / baselines"]
        ACTQ["Action engine + sqlwatch_meta_action_queue\n(usp_sqlwatch_internal_process_actions, _action_queue_get_next/_update)"]
        RET["Retention / self-maintenance usp_sqlwatch_internal_retention"]
        BRK["Service Broker sqlwatch_exec (Express fallback + async)"]
        XE["Extended Events sessions (blockers/waits/long-q)"]
        CFG["Config-as-data sqlwatch_config_*"]
        VER["sqlwatch_app_version (embedded-subset version)"]
    end

    subgraph adba["adba — aDBA's own layer (new schema)"]
        REMED["Remediation library + tiers\nadba.remediation, adba.action_catalog"]
        WIN["Maintenance windows adba.maintenance_window"]
        GRD["Guards / allowlists adba.guard_*"]
        AUD["Audit + reversibility adba.audit_action, adba.rollback_script"]
        PERF["Proactive perf loop adba.perf_signal, adba.perf_finding"]
        ROUTE["Severity routing adba.severity_channel_map"]
        APPRV["Approvals adba.approval"]
        ESCAL["Escalation + ack/SLA adba.incident, adba.oncall_rota"]
        OUTQ["Outbound notification queue adba.outbound_queue"]
        TMPL["Templates adba.notification_template"]
        ROLL["Rollup: adba.rollup_inbox / adba.fleet_* (central only)"]
        REG["Fleet registry adba.instance (replaces sql_instance secret cols)"]
        AVER["adba_version (aDBA-layer version)"]
    end

    COLL --> CHK --> ACTQ
    CHK --> PERF --> REMED
    REMED --> GRD
    REMED --> WIN
    REMED --> AUD
    REMED --> ACTQ
    ACTQ --> OUTQ
    PERF --> OUTQ
    REMED --> APPRV --> ESCAL --> ROUTE --> OUTQ
    OUTQ -->|drained by PS sender| EXT[[Signed PowerShell sender]]
    EXT --> ROLL
    REG --> ROLL
```

**Principle (ADR-001):** SQLWATCH objects keep their `dbo.sqlwatch_*` names so the embedded engine stays recognisable and upstream-traceable; everything aDBA owns lives in the **`adba`** schema. The action queue (`dbo.sqlwatch_meta_action_queue`) is the seam: aDBA registers **new `action_exec_type` values** and a **remediation worker** that consumes the same queue rather than re-inventing dispatch (R1 §1.3). The **outbound notification queue is a new `adba.outbound_queue`** so the channel-rendered payload model (ADR-007) is clean and not bolted onto SQLWATCH's `action_exec` varchar.

---

## 3. End-to-end data flow

### 3.1 Detect → decide → act → notify (local, on every agent)
1. **Collect.** SQL Agent jobs (or Broker DialogTimer on Express) run `usp_sqlwatch_logger_*` → snapshots into `sqlwatch_logger_*` facts keyed by `sqlwatch_logger_snapshot_header`.
2. **Check.** `usp_sqlwatch_internal_process_checks` evaluates `sqlwatch_config_check` rows (threshold + **baseline/deviation** via `ufn_sqlwatch_get_check_baseline`), writes status to `sqlwatch_logger_check`, detects NEW/REPEAT/RECOVERY transitions, and emits actions for checks with linked remediation.
3. **Perf findings (D5).** The proactive loop (`adba.usp_perf_evaluate`, ADR-006) reads collected signals (waits, file IO, plan/stats/index DMV snapshots), compares to per-instance baselines, and writes `adba.perf_finding` rows classified `SAFE_FIX` / `PROPOSE`.
4. **Decide tier.** The remediation dispatcher (`adba.usp_remediation_dispatch`, ADR-005) looks up `adba.action_catalog.tier`:
   - **SAFE-AUTO** → check **maintenance window** (`adba.maintenance_window`) and **guards** (`adba.guard_*`); if pass, capture rollback, enqueue the action on `dbo.sqlwatch_meta_action_queue` with `action_exec_type='ADBA_REMEDIATE'`; the remediation worker executes it; result written to `adba.audit_action`.
   - **APPROVAL** → create an `adba.approval` row + `adba.incident`; enqueue an **actionable** notification (magic-link) instead of executing.
5. **Notify.** Outcomes/alerts become `adba.outbound_queue` rows with a **channel-neutral core** (severity, instance, check, object, message, links) plus a **rendered per-channel payload**. The escalation router (ADR-008) sets severity→channel and ack/SLA.
6. **Egress.** The **signed PowerShell sender** (SQL Agent job, least-priv proxy) drains `adba.outbound_queue`, posts to each channel adapter, and updates `exec_status` (OK/RETRYING/FAILED) for durable retry/dedup.

### 3.2 Fleet rollup (agent → central)
- Each `agent` runs `adba.usp_rollup_emit` on a cadence: it builds a **thin summary** (current check states, open incidents, perf findings, version, heartbeat) — *aggregates and identifiers, not raw fact rows* — and enqueues it as an `adba.outbound_queue` row with channel `ROLLUP`.
- The sender posts it (HTTPS + HMAC-signed body, ADR-003/010) to the central node's **push endpoint**, which lands it in `adba.rollup_inbox`. `adba.usp_rollup_ingest` validates the signature + instance identity and upserts into `adba.fleet_instance_state` / `adba.fleet_incident`.
- **Single pane** = `adba.vw_fleet_*` views over the rolled-up state. **Drill-down** = central calls a read-only collector proc on the agent **on demand** (pull-by-exception) — used only when a human opens a specific instance, never for steady-state.
- **Cross-fleet escalation**: central's escalation router dedups identical incidents across the fleet, applies the on-call rota, and is the single notify egress (default).

### 3.3 Approval round-trip
`adba.approval` (token = HMAC, single-use, time-boxed) → magic-link in the alert → click hits the **central approval endpoint** → endpoint validates + flips `adba.approval.status='APPROVED'` (records `decided_by`, `decided_at`) → the **origin agent's** remediation job polls its approvals (or central relays the approved action back via the agent's inbound queue) → executes the allowlisted action within its window → audits + sends a "done" notification. Detail in ADR-008.

---

## 4. Schema strategy

| Concern | Decision |
|---|---|
| **Schemas** | `dbo` = embedded curated SQLWATCH (names preserved, R1-recommended). `adba` = all aDBA-owned objects. Visual + dependency separation; lets security grant per-schema. |
| **One DACPAC, one version** | Single SSDT/SDK-style project → one `aDBA.dacpac`. `sqlpackage /Action:Publish` is the entire install + upgrade for **both** layers (ADR-001/009). |
| **Two version rows** | Keep `dbo.sqlwatch_app_version` (embedded-subset provenance) **and** add `adba.adba_version` (aDBA-layer), both append-only — the console reports both (R1 guardrail). |
| **DB-level options** | Keep `ReadCommittedSnapshot=ON`, `AllowSnapshotIsolation=ON`, `Recovery=SIMPLE`, `ServiceBrokerOption=EnableBroker`. **Set `Trustworthy=OFF`, remove `UNSAFE`** (CLR dropped, ADR-002). Dedicated database mandatory (RCSI/broker side-effects). |
| **Instance key** | Reuse `sql_instance varchar(32)` as the fleet key everywhere (matches `sqlwatch_meta_action_queue` PK and all facts). `adba.instance` carries identity/registration/role; **drops** the `sql_user`/`sql_secret`/`linked_server_name` columns the central-repo needed (ADR-003/010). |
| **Config-as-data** | All aDBA behaviour (windows, guards, allowlists, thresholds, routing, templates, node_role) lives in `adba.config_*` tables seeded idempotently by post-deploy `MERGE`. No hardcoded instance specifics. |
| **Reversibility** | `adba.rollback_script` stores the captured "before" state / undo T-SQL per audited action where reversible; `adba.audit_action` is the append-only who/what/when/before-after ledger. |
| **Provenance** | `VENDORED.md` records the exact upstream tag (4.11.0.576) + the diff vs upstream, so a future manual cherry-pick is auditable (R1). |

---

## 5. The multi-instance model in detail (ADR-003)

This is the most involved decision in the design. Full rationale in ADR-003; summary here.

### 5.1 Why a fresh rollup, not SQLWATCH's central-repository
SQLWATCH's repo (`usp_sqlwatch_repository_*` + the `Project.SqlWatchImport` C# app) **pulls raw fact tables** from each monitored instance into one DB over **linked servers**, authenticating with **credentials held in `sqlwatch_config_sql_instance` (`sql_user`/`sql_secret`)**. Problems for aDBA: (a) secrets in the DB — flat violation of the mandate; (b) linked servers = a large, privileged, firewall-hostile surface; (c) it ships a separate compiled binary we want to drop; (d) it duplicates terabytes of fact data centrally for a product that already collects locally. **Drop it (ADR-002) and build fresh.**

### 5.2 Transport & trust — **push thin summaries; pull only on demand**
- **Push (steady state):** agents send small JSON summaries to central via the **same outbound sender** already trusted for notifications. Body is **HMAC-signed** with a per-instance shared key held in the *sender's* OS credential store (never in the DB). Central verifies signature + that `sql_instance` matches a **registered, approved** `adba.instance` row. This means: no linked servers, no inbound SQL port from agents to central, secrets out of the DB, and reuse of the one egress path we already harden.
- **Pull (exception):** when a human drills into an instance from the single pane, central requests a **read-only** drill-down that the agent's sender answers over outbound HTTPS. This is the only drill-down path: **linked servers are not used anywhere** (ADR-003). No agent ever needs inbound trust to *another agent*.
- **Why not pull-everything:** keeps central lightweight, avoids the linked-server sprawl, and means an agent that loses sight of central still works fully (decentralised resilience).

### 5.3 Identity & registration
- `adba.instance` (central) = the fleet registry: `sql_instance` (PK), `display_name`, `environment`, `node_role`, `hmac_key_id` (reference to the key in the sender vault — *not the key*), `registered_at`, `approved` (bit), `last_heartbeat`, `agent_version`, `adba_version`.
- **Enrolment** is explicit and approval-gated: a new agent's first push lands as `approved=0`; central raises an "instance pending approval" notification; an operator approves (same magic-link mechanism). Unapproved instances can't pollute fleet views or trigger escalation. This blocks rogue-instance spoofing.

### 5.4 Notification / escalation: centralised by default, per-instance optional
- **Default (fleet):** agents push; **central owns escalation + egress** — one on-call rota, one dedup domain, one set of channel secrets. Best for "single pane + priority human path".
- **Per-instance:** each agent notifies directly (its own sender + channels). Used for standalone installs and for severities flagged "always alert locally too" (e.g. Emergency, so a central outage can't silence a page). Controlled by `adba.config` `notify_mode` + per-severity `also_notify_local`.
- **Resilience rule:** **Emergency always alerts locally even in centralised mode** — a paged human must never be silenced by a central-node failure.

### 5.5 What this costs
- Central is a single point for *fleet view + central egress* (not for collection/remediation — those are decentralised and survive central loss). Mitigated by per-instance Emergency fallback + optional secondary central. A highly available central node is **not planned for v1** (ADR-003).
- Push summary schema must be **versioned** (agents and central may be on different aDBA versions during a rolling update) — `rollup_inbox` carries a `payload_schema_version`.

---

## 6. Remediation & proactive-perf engine (ADR-005 + ADR-006)

### 6.1 Tiering, windows, guards (ADR-005)
- **Action catalog** (`adba.action_catalog`): every remediation is a catalog row with `tier` (`SAFE_AUTO` / `APPROVAL`), `is_reversible`, `requires_window`, `guard_set`, and the parameterised script template. Seeded from R4 Catalog 2.
- **SAFE-AUTO allowlist (D2/R4):** update stats; `sp_cycle_errorlog`; clear a **single** plan by `plan_handle`; **run an overdue backup *within a maintenance window***; scheduled CHECKDB; **retry-once** idempotent (allowlisted) Agent jobs; **kill a *confirmed* blocker behind guards**. Everything else = APPROVAL. **Corruption repair = APPROVAL + always pages a human.**
- **Maintenance windows** (`adba.maintenance_window`, DB-configured): per-instance/per-DB weekly windows. Window-gated actions (backup, CHECKDB, index ops once approved) only fire inside an open window; outside, a SAFE-AUTO window action is *deferred*, not skipped, and surfaced if it can't run before its deadline (e.g. backup RPO breach → escalate).
- **Guards** (`adba.guard_*`): pre-execution predicates. The **kill-blocker** guard is the sharpest: positively identify the *lead* blocker; verify it is **not** a system/backup/replication/Agent/HADR session; verify blocking duration + victim count exceed thresholds; verify the rollback-cost estimate is small; require the blocker's login to be on a **safe-app allowlist**. Fail any → downgrade to APPROVAL.
- **Reversibility** (`adba.rollback_script`): before a reversible action, capture the undo (e.g. previous `sp_configure` value, `CREATE INDEX` DDL before a drop, prior stats sample). Non-reversible actions (kill, backup) are logged as such; the audit row records why.
- **Audit** (`adba.audit_action`): append-only — instance, catalog id, tier, trigger (check/finding id), before/after snapshot, window id, guard results, approval id (if any), outcome, error, who (system or approver). This is the compliance + "what did the robot do" record.

### 6.2 Proactive performance detect-and-fix loop (ADR-006)
A loop layered on the collectors:
- **Signals in:** wait-stat deltas, file IO latency (`sys.dm_io_virtual_file_stats` snapshots), plan-cache churn / single-use %, missing-index DMV impact, unused-index usage stats, stats staleness (`sys.dm_db_stats_properties.modification_counter`), PLE vs **per-box baseline** (never the 300 myth).
- **Detect:** `adba.usp_perf_evaluate` compares each signal to its **baseline** (`ufn_sqlwatch_get_check_baseline` + aDBA rolling baselines), producing `adba.perf_finding` rows with a confidence + a classification.
- **Auto-fix (safe):** stale stats → `UPDATE STATISTICS` (concurrency-capped, window-aware); one regressed plan → single-plan eviction; (index reorg/rebuild stays APPROVAL but can be **pre-staged as a 1-click** inside a window). Each safe fix → audited + a **detailed notification** ("detected PAGEIOLATCH on file X rising 3× over 7-day baseline; updated stats on the 4 hottest objects; before/after estimate; next review in N h").
- **Propose (risky):** missing index, file growth, config drift, index rebuild → an APPROVAL card with the exact script, guards, expected impact, and rollback. Never auto-applied.
- **Verify:** after a safe fix, the loop re-samples on the next cycle and notes whether the signal improved — closing the loop.

The **detailed-notification model** (what was done, why, evidence, before/after, reversibility, next step) is a distinct template family in `adba.notification_template` (ADR-007) — it is the product's voice.

---

## 7. Notification, approval & escalation fabric (ADR-004/007/008)

- **Transport (ADR-004):** SQL Agent job → **signed PowerShell sender** draining `adba.outbound_queue`, run under a **least-priv Agent proxy**; secrets in the OS credential store; proxy-aware; durable retry/dedup. **Not** `sp_invoke_external_rest_endpoint` (absent on 2022). Optional tiny external sender service as the FALLBACK and the natural host for the approval endpoint.
- **Adapters (ADR-007):** channel-neutral core + per-channel renderer. Email = Database Mail default / SMTP fallback. Teams = **Power Automate Workflows + Adaptive Card** (Microsoft is retiring the older O365 connectors). Slack = incoming webhook + Block Kit, `url` (magic-link) buttons in v1. Discord = webhook + embed, magic-link inline (no native buttons in v1). Each channel's rendered payload is stored in the queue so the sender is a dumb dispatcher.
- **Approval (ADR-008):** HMAC-signed, single-use, time-boxed magic-link → tiny endpoint validates and flips `adba.approval` → remediation job executes the allowlisted action in-window. No SPA, no auth server.
- **Escalation (ADR-008 + R4 Catalog 3):** 4 tiers — **Info** (daily digest), **Warning** (chat+email, 4h ack), **Critical** (page on-call, 30m ack, re-page), **Emergency** (all channels + primary/secondary page, 15m ack, never throttle first page). SAFE-AUTO success **downgrades** to Info; failure **escalates** a tier. Dedup by `instance+check+object`; flap-protect (N consecutive cycles); priority human path bypasses throttle; ack via the same magic-link endpoint; SLA timer job escalates on no-ack. PagerDuty/Opsgenie = just another webhook (SHOULD).

---

## 8. Install & auto-update (ADR-009)

- **Install:** one command (`Install-aDBA -SqlInstance ... -Database aDBA -Role standalone|agent|central`) → `Publish-DbaDacPackage` (DACPAC) → **post-deploy auto-config probe** (edition/version, Agent presence, Database Mail profile, drive layout, tempdb/CPU/memory for default thresholds, channel secrets present) → seed config idempotently → create Agent jobs (or Task Scheduler on Express). Bare `SqlPackage.exe` path for PowerShell-restricted shops.
- **Update:** declarative schema-compare with **`BlockOnPossibleDataLoss=true`** (never overridden by the auto-updater) + append-only version rows + idempotent pre/post migrations keyed off the version table for data-shape changes DACPAC can't do. Carry the XE drop/recreate scripts (SSDT can't ALTER XE sessions — the one place the declarative model leaks, R1 §3.4).
- **Self-update job:** opt-in Agent job watches GitHub Releases; if newer and inside a window, **auto-publishes additive-only** changes and **approval-gates anything lossy** (same allowlist concept as remediation). Config-table backup taken in pre-deploy before any publish.

---

## 9. Security model (ADR-010)

```mermaid
flowchart LR
    subgraph DB["aDBA database (least privilege)"]
        SVC[adba_service role\ndetection jobs: read + run procs]
        SND[adba_sender role\noutbound messages only]
        APR[adba_approver and adba_operator roles\ndecide, request, change settings]
        RO[adba_reader role\nread-only]
        REM[Remediation worker\nadministrator-owned job, catalog actions only]
    end
    subgraph OS["OS / Agent host"]
        PROXY[SQL Agent proxy\nleast-priv Windows acct]
        VAULT[(OS credential store / DPAPI\nwebhook secrets, HMAC keys, SMTP)]
    end
    SENDER[[Signed PowerShell sender]]
    PROXY --> SENDER --> VAULT
    SENDER -->|reads queue, writes status only| DB
    SENDER -->|HTTPS + HMAC| CHANNELS{{Channels / Central}}
```

- **Least privilege login matrix:** with `-LeastPrivilege`, collectors and checks run as a disabled login that can read and record but not change the server. The sender, the app and report readers each have their own role; changing settings in the app is a role of its own. The worker runs only catalogue actions, as an administrator.
- **Secrets NEVER in the DB:** webhook URLs (bearer-grade), SMTP creds, HMAC keys, GitHub token — all in the **sender's OS credential store / DPAPI / Agent proxy credential**, injected at deploy, never committed, never in `adba.config`. This is why the central-repo's `sql_secret` column is dropped (ADR-002/003).
- **Outbound-only transport** keeps SQL's attack surface small (no inbound HTTP on the engine; the approval endpoint is a separate tiny service).
- **Multi-instance trust boundary:** HMAC-signed pushes + explicit approval-gated registration; no linked servers; central can't be spoofed by an unregistered instance; an agent never trusts another agent.
- **Blast-radius controls:** tiering + guards + windows + reversibility + full audit; corruption never auto-repaired; kill is allowlist+guard-gated; the auto-updater never runs a lossy publish unattended.
- **CLR/Trustworthy removed:** dropping the empty CLR proc lets `Trustworthy=OFF` with no `UNSAFE` assembly — a free posture win (R1 §1.10).

