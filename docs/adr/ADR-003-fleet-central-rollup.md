# ADR-003 — Fleet-first multi-instance: fresh aDBA central rollup (push summaries, pull-by-exception)

- Status: **Accepted.** The push rollup, registry, central page and stopped-server alerts have shipped ([central view](../central-view.md)). Drill-down pull, central egress of every server's alerts and enrolment by magic link have not; until then each server sends its own alerts, and new servers are approved by command
- Date: 2026-06-27
- Source: D6, [R1](../research/R1-sqlwatch-componentisation.md) §1.11/§2, [R3](../research/R3-delivery-mechanics.md) §6

## Context
D6 makes a **single view across instances, with a central rollup, a core requirement**. R1 recommended **dropping** SQLWATCH's central-repository feature. These appear to conflict; this ADR reconciles them.

SQLWATCH's central-repository (`usp_sqlwatch_repository_*` + the `Project.SqlWatchImport` C# app) **pulls raw fact tables** from each monitored instance into one repository over **linked servers**, authenticating with **credentials stored in the database** (`sqlwatch_config_sql_instance.sql_user` / `sql_secret`). A trigger silently switches a DB into "repository mode" once >1 instance is registered.

**Why that design is wrong for aDBA:** (a) secrets in the DB, which ADR-010 forbids; (b) linked servers = large, privileged, firewall-hostile surface, brittle on 2022; (c) ships a separate compiled binary we want to drop; (d) duplicates large volumes of fact data centrally though every instance already collects locally; (e) the magic ">1 row = repo mode" trigger is surprising.

## Decision
**Drop SQLWATCH's central-repository (ADR-002) and build a fresh aDBA rollup.** Collection stays **decentralised** (each instance self-collects/checks/remediates/notifies and is fully autonomous). Aggregation is **central** via:

1. **Roles (one DACPAC, role chosen at install via `adba.config.node_role`):** `standalone` | `agent` | `central`. `central` is an `agent` plus the rollup inbox, fleet views, cross-fleet escalation, the approval endpoint, and (by default) the single notification egress.

2. **Transport = push thin summaries; pull only on demand.**
   - **Push (steady state):** each `agent` runs `adba.usp_rollup_emit` on a cadence → builds a **small JSON summary** (current check states, open incidents, perf findings, version, heartbeat — *aggregates + identifiers, NOT raw fact rows*) → enqueues it on `adba.outbound_queue` (channel `ROLLUP`) → the **existing signed PowerShell sender** posts it to central's push endpoint over **HTTPS with an HMAC-signed body**. Lands in `adba.rollup_inbox`; `adba.usp_rollup_ingest` validates signature + registered identity and upserts `adba.fleet_instance_state` / `adba.fleet_incident`.
   - **Pull (exception):** only when a human drills into a specific instance from the single pane does central fetch detail via a **read-only** drill path = **outbound-answered HTTPS only** (the agent's sender answers a signed request — **no inbound trust to the agent**). **Linked servers are banned entirely** — no DB-stored creds, no privileged cross-instance surface.

3. **Identity & registration (`adba.instance`, central):** `sql_instance` (PK, `varchar(32)`, matches all facts + the action-queue PK), `display_name`, `environment`, `node_role`, `hmac_key_id` (*reference* to a key in the sender vault — **not the key**), `registered_at`, `approved bit`, `last_heartbeat`, `agent_version`, `adba_version`, `payload_schema_version`. **Enrolment is explicit + approval-gated:** a new agent's first push lands `approved=0`; central raises "instance pending approval"; an operator approves via the magic-link mechanism (ADR-008). Unapproved instances cannot enter fleet views or trigger escalation → blocks rogue-instance spoofing.

4. **Notification/escalation: centralised by default, per-instance optional.**
   - **Default (fleet):** agents push; **central owns escalation + egress** — one on-call rota, one dedup domain, one channel-secret store.
   - **Per-instance:** each agent notifies directly; used for `standalone` and for severities flagged "always alert locally too".
   - **Resilience rule:** **Emergency always alerts locally even in centralised mode** — a central-node failure must never silence a page.

## Consequences
- **No linked servers, no inbound SQL port from agents, secrets out of the DB**, reuse of the one hardened egress path.
- Central is a single point only for **fleet view + central egress** — collection/remediation are decentralised and survive central loss.
- Push summary schema is **versioned** (`payload_schema_version`) so mixed-version fleets survive rolling updates.
- New code to build (vs reusing SQLWATCH's repo), but far smaller and within the security model.

## Resolved points (2026-06-27)
1. **Central HA** — **single `central` in v1.** Decentralised collection/remediation + local Emergency alerting survive central loss; a secondary central node is a candidate for v2.
2. **Drill-down pull** — **HTTPS only; linked servers banned entirely.** No opt-in linked-server path (see §Decision 2 Pull).
3. **Egress default** — centralised-by-default egress with the per-instance "Emergency always alerts locally" fallback (§Decision 4).
