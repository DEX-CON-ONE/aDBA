# ADR-007 — Notification fabric: channel-neutral queue + per-channel adapters

- Status: **Accepted** (implemented, see [notification-fabric-impl.md](../notification-fabric-impl.md); the queue shipped as `adba.outbound_message`)
- Date: 2026-06-27
- Source: D4, [R3](../research/R3-delivery-mechanics.md) §3

## Context
v1 ships Email, Microsoft Teams, Slack, Discord (D4). Transport is the signed PowerShell sender (ADR-004). The fabric must keep the alert content channel-neutral and render per-channel JSON in small adapters, with templating for both **detailed** notifications and **digests**.

## Decision

### Queue (`adba.outbound_queue`)
A new aDBA table (not bolted onto SQLWATCH's `action_exec` varchar). Columns: `outbound_id`, `sql_instance`, `channel` (`EMAIL|TEAMS|SLACK|DISCORD|ROLLUP|PAGER`), `severity`, **channel-neutral core** (`subject`, `body_md`, `instance`, `check`, `object`, `links` incl. magic-links), **`rendered_payload`** (the per-channel JSON the sender posts verbatim), `exec_status`, `retry_count`, `time_queued`, `dedup_key`. The sender is a **dumb dispatcher** — all rendering happens at enqueue time.

### Adapters (per channel — R3 §3)
- **Email:** Database Mail (`sp_send_dbmail`) default when a mail profile exists (no egress code); SMTP-via-PowerShell fallback. HTML + plain-text body.
- **Teams:** **Power Automate "Workflows" webhook + Adaptive Card** (schema 1.4+). **Do NOT use legacy O365 connectors — Microsoft is retiring them.** Emit MessageCard only as a degraded fallback for un-migrated tenants.
- **Slack:** Incoming webhook + Block Kit; **`url` (magic-link) buttons in v1** (native interactive buttons need a full Slack app → later).
- **Discord:** Webhook + embed; magic-link inline in the embed (non-application webhooks can't send interactive components → no native buttons in v1).
- **Pager (SHOULD):** PagerDuty/Opsgenie incoming webhook — just another channel on the same path.

### Templating (`adba.notification_template`)
Two families:
1. **Detailed notification** (ADR-006): what detected / why / evidence / what done-or-proposed / before-after / reversibility / next review.
2. **Digest**: Info-tier roll-up (daily), grouping unchanged items; per-instance grouping for storm suppression.
Templates render the channel-neutral core; each adapter wraps it in channel JSON.

## Consequences
- One enqueue → many channels; secrets stay in the sender vault (ADR-010); the queue gives durable retry/dedup (`dedup_key`).
- Carries notifications, actionable approval cards, **and** rollup pushes (channel `ROLLUP`, ADR-003) on one path.
- Teams built on the supported (Workflows) mechanism from day one.
