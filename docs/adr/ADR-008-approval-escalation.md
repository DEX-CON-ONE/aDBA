# ADR-008 — Approval (magic-link) + 4-tier escalation

- Status: **Accepted** (implemented)
- Date: 2026-06-27
- Source: D2, D4, [R3](../research/R3-delivery-mechanics.md) §5+§6, [R4](../research/R4-operational-canon.md) Catalog 3

## Context
Risky (APPROVAL-tier) remediations must be approvable *from an alert* without a heavy web app, and serious issues must escalate to a human DBA with priority (D1).

## Decision — Approval round-trip (magic-link)
1. APPROVAL-tier action → `adba.approval` row: `approval_id`, `remediation_id`/`finding_id`, `token` (random + **HMAC-signed**, **single-use**, **time-boxed**), `expires_at`, `status` (`PENDING|APPROVED|DENIED|EXPIRED`), `requested_by`, `decided_by`, `decided_at`, plus `acknowledged_by`/`acknowledged_at`.
2. The alert (any channel) carries plain `Action.OpenUrl` / `url` / inline **magic-links** (Approve / Deny / Ack) — supported on all four channels with no per-platform app.
3. A **tiny endpoint** (the external sender service from ADR-004, or a minimal HTTP listener) validates the token (single-use, TTL, HMAC, bound to one remediation), records the decision, and shows a confirmation page. It does **nothing but flip a flag**. Opening a link only shows what will happen: mail scanners open links, so the decision needs a button press (`POST`).
   The same endpoint is the aDBA app (`scripts/Start-aDBAApp.ps1`): health, changes, activity and settings for one server. People sign in with named local accounts (`scripts/Set-aDBAApprover.ps1`), and decisions and settings record `approver:<name>`. An `admin` may also change settings; every one goes through a stored procedure that checks it.
4. The **origin agent's** remediation job polls its approvals; an `APPROVED` row → wait for a maintenance window if the action has `requires_window` (`adba.ufn_approved_action_wait`) → execute the **allowlisted** action (ADR-005 envelope) → audit → "done" notification. `DENIED`/expiry → log + close.

Richer native buttons (Slack Block Kit `block_actions`, Teams `Action.Http`) are a later enhancement; v1 is uniform magic-links.

## Decision — 4-tier escalation (R4 Catalog 3)
| Tier | Channels | Human priority? | Ack/SLA | Dedup/throttle |
|---|---|---|---|---|
| **Info** | daily digest only | no | none | roll up; suppress if unchanged |
| **Warning** | chat + email (business hours) | no (FYI on-call) | 4 business h | dedup `instance+check+object`; re-alert on state change or every 12h; auto-resolve notice |
| **Critical** | email + chat + @mention on-call; ticket | **yes — page on-call** | ack 30m, work 1h | per-incident dedup; **re-page if unacked 30m**; group storms per-instance |
| **Emergency** | all channels + primary/secondary page; incident bridge | **yes — immediate, primary+secondary** | ack 15m, continuous | **never throttle the first page**; suppress dup pages for same incident; auto-escalate to secondary if unacked 10m |

### Cross-cutting rules
- **SAFE-AUTO success downgrades to Info** ("auto-remediated: X"); **failure escalates one tier**.
- **Priority/Emergency path bypasses the hourly cap** (a paged human must not be throttled into silence) while still deduping identical re-fires.
- **Flap protection:** require N consecutive cycles (default 2) before firing Warning/Critical; auto-resolve after M clear cycles.
- **Ack via the same magic-link endpoint;** an SLA timer job (`adba.usp_escalation_tick`) flags breaches and triggers the next tier.
- **Quiet hours / windows:** Info+Warning → digest; **Critical/Emergency always alert**.
- **Recovery/MTTA/MTTR** fall out of the NEW→RECOVERY state machine SQLWATCH already detects.

### Fleet interaction (ADR-003)
Central owns escalation + the on-call rota + dedup domain by default; **Emergency always also alerts locally** so a central-node failure can't silence a page.

## Consequences
- One small endpoint + a table, pages without JavaScript, no auth server; approver accounts live in a local file, as salted PBKDF2 hashes; tokens are random/single-use/short-TTL/HMAC, bound to one action.
- Reuses SQLWATCH's existing dedup/flap state machine (R3 §6) — minimal new code.
- Optionally require the approval click to come from an authenticated SSO session for highest-risk actions (SHOULD).
