# ADR-004 — Outbound transport: SQL Agent job → signed PowerShell sender draining a queue table

- Status: **Accepted** (implemented as `scripts/Send-aDBANotifications.ps1`)
- Date: 2026-06-27
- Source: [R3](../research/R3-delivery-mechanics.md) §4

## Context
aDBA must send to Email/Teams/Slack/Discord and push rollup summaries from **SQL Server 2022**.

## Headline constraint
**`sp_invoke_external_rest_endpoint` does NOT exist on SQL Server 2022** — it is SQL 2025+/Azure only, is disabled-by-default (needs sysadmin to enable, raising attack surface), and its Azure allow-list **excludes Teams/Slack/Discord domains** (R3 §4). The native HTTP path is off the table for a 2022-targeted product.

## Options (R3 §4)
| Option | Verdict |
|---|---|
| **SQL Agent job → signed PowerShell sender draining a queue table** | **DEFAULT** — least-priv proxy, secrets out of DB, proxy/egress-aware, durable retry/dedup; the proven SQLWATCH pattern. |
| Tiny external sender service polling the queue | **FALLBACK / scale-out** — best isolation, SQL needs zero egress; natural host for the approval endpoint. |
| SQLCLR HTTP (`EXTERNAL_ACCESS`/`UNSAFE`) | Avoid — broad scary permission, many shops ban CLR. |
| `xp_cmdshell` → PowerShell | Reject — audit red flag. |
| `sp_invoke_external_rest_endpoint` | N/A on 2022. |

## Decision
**Default = SQL Agent job → signed PowerShell sender draining `adba.outbound_queue`**, run under a **dedicated least-priv Agent proxy/credential**. Secrets (webhook URLs, SMTP, HMAC keys) live in the OS credential store / DPAPI, **never in the DB**. The sender is a **dumb dispatcher**: it reads a row's channel + pre-rendered payload, posts it, and updates `exec_status` (OK/RETRYING/FAILED) for durable retry + dedup.

**Fallback** = a tiny external sender service (Windows Service / container) polling the queue read-only, owning all secrets + egress, also hosting the approval endpoint (ADR-008). Lets SQL have **zero outbound egress** where required.

**Forward-looking:** on 2025+ instances, `sp_invoke_external_rest_endpoint` MAY be used for allow-listed Email/Graph endpoints only; the PowerShell/queue path remains the universal one.

## Consequences
- Single egress path = single secret store, single place to harden (ADR-010), single retry/dedup domain.
- The same path carries notifications **and** rollup pushes (ADR-003) — one transport to operate.
- Express edition (no Agent) falls back to Windows Task Scheduler invoking the sender (ADR-009).
