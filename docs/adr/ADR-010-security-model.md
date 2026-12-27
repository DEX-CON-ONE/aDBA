# ADR-010 — Security model (least-privilege, secrets out of DB, multi-instance trust, blast radius)

- Status: **Accepted** (see the [implementation status](../ARCHITECTURE.md#implementation-status))
- Date: 2026-06-27
- Source: [R1](../research/R1-sqlwatch-componentisation.md) §1.10/§5, [R3](../research/R3-delivery-mechanics.md) §4+§5, [R4](../research/R4-operational-canon.md) Catalog 2/3, ADR-002/003/004/005/008/009

## Context
aDBA holds privilege and acts on production. The rule: **least-privilege throughout; secrets NEVER in the database.** This ADR is the cross-cutting security contract.

## Decision

### Least-privilege login matrix
The DACPAC ships these database roles (`sql/Security/Roles.adba.sql`). None can write
`adba.action_catalog`, `adba.config` or the action queue, or run the worker.

| Role | For | Can |
|---|---|---|
| `adba_service` | The detection jobs | Read `adba` and `dbo`; run the jobs' procedures; write `adba.metric_baseline` |
| `adba_reader` | Reports and dashboards | Read `adba` and `dbo`; run `adba.usp_health_report`, for which the login also needs `VIEW SERVER STATE` |
| `adba_sender` | `Send-aDBANotifications.ps1` | Read `adba`; update `adba.outbound_message` and the link hash on `adba.approval` |
| `adba_approver` | `Start-aDBAApp.ps1` | Read `adba`; update the link hash; decide, request and cancel changes |
| `adba_operator` | `Start-aDBAApp.ps1`, Settings page | Run the procedures that change settings, windows, routes, checks, the mode and accepted risks. Each one checks its values, and the tables themselves stay read-only |

The app's login needs both, and `adba_reader`. The person's name comes from the app, so whoever
holds that login could write another name; `adba.remediation_audit` therefore also records the SQL
login. Settings that decide where files or links go are not in the app.

`Install-aDBA.ps1 -LeastPrivilege` creates the login `aDBA_jobs`: disabled, with a random password
nobody keeps. It owns the detection jobs, so SQL Server Agent runs them as that login. Besides
`adba_service` it gets `VIEW SERVER STATE`, `VIEW ANY DEFINITION`, `CONNECT ANY DATABASE` (to read
file and index metadata, not table data) and `SELECT` on nine `msdb` history tables.

**The worker keeps an administrator as its job owner.** An `adba_remediator` role was planned and
is not shipped: the worker backs up, checks and rebuilds any database, and the rights for that are
close to sysadmin. What limits it is the catalogue, the guards, the windows and the audit trail.
Housekeeping and RestoreTest also stay with the administrator, because one deletes old backup files
and the other creates and drops databases.

**The owner of a monitored database is not trusted.** Statistics and index fixes run in that database
as `dbo`, so its DDL triggers cannot use the worker's rights. That needs a valid database owner: if
the owner's login is gone, the fix fails and says so (`ALTER AUTHORIZATION ON DATABASE` repairs it).

The switch is opt-in.

### Secrets NEVER in the DB
- Webhook URLs (bearer-grade), SMTP creds, **HMAC keys**, GitHub token → **OS credential store / DPAPI / SQL Agent proxy credential**, injected at deploy, never committed, never in `adba.config`.
- This is the concrete reason the central-repo's `sql_user`/`sql_secret` columns are **dropped** (ADR-002/003). `adba.instance` stores only an `hmac_key_id` *reference*, not the key.

### Transport / surface
- **Outbound-only** from the SQL engine (ADR-004): no inbound HTTP on the engine; the app is a separate small service.
- **CLR/Trustworthy removed** (ADR-002): dropping the empty CLR proc → `Trustworthy=OFF`, no `UNSAFE` assembly. Free posture win.
- Reject `xp_cmdshell` and SQLCLR HTTP.

### Multi-instance trust boundary (ADR-003)
- Agent→central pushes are **HMAC-signed**; central verifies signature **and** that `sql_instance` is a **registered, approved** `adba.instance`.
- **Enrolment is explicit + approval-gated** — unapproved instances can't enter fleet views or trigger escalation → blocks rogue-instance spoofing.
- **No linked servers**, in any configuration (ADR-003). Drill-down is HTTPS only.
- An agent never trusts another agent; central is the only aggregation trust anchor.

### Blast-radius controls (ADR-005/006/009)
- Tiering + guards + maintenance windows + reversibility capture + append-only audit on every action.
- **Corruption never auto-repaired**; kill is allowlist+guard-gated; general kill/DDL/config = APPROVAL.
- Auto-updater never runs a lossy publish unattended (`BlockOnPossibleDataLoss=true`); lossy → approval.
- Magic-link tokens: random, single-use, short-TTL, HMAC-signed, bound to one action; endpoint only flips a flag.

## Consequences
- One hardened egress path + one secret store to audit.
- Clear separation of monitoring vs remediation privilege.
- The trust model survives a hostile/compromised non-registered instance and a central-node outage (decentralised remediation + local Emergency alerting persist).
- Residual single-points (central egress, sender host) are accepted for v1; see ADR-003 for the central node.
