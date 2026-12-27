# aDBA documentation

New here? Read the [project README](../README.md), then the [Quick Start](../QUICKSTART.md).

## Using aDBA

- [The app](../QUICKSTART.md#5-open-the-app): health, changes, activity and settings in one place, and [how to keep it running](notification-fabric-impl.md#5-operational-install)
- [What aDBA checks](check-catalog-impl.md): all 37 checks, their thresholds and why they exist
- [What aDBA can fix](action-catalog-impl.md): each action, its safety tier and its guards
- [Notifications and approvals](notification-fabric-impl.md): email, Teams, Slack, Discord, paging, and Linux or Managed Instance setups
- [Central view](central-view.md): every server on one page, and an alert when one stops reporting
- [Failover clusters and availability groups](CLUSTERS.md): how to install there, and what is reported
- [How the parts run together](operability-impl.md): the jobs and what each one does
- [Operational canon](OPERATIONAL_CANON_v1.md): the agreed list of checks, automatic fixes and escalation rules
- [Demo runbook](../demo/RUNBOOK.md): a scripted end-to-end run on a separate database

## How it is designed

- [Architecture](ARCHITECTURE.md): the whole design, with a table of what has shipped and what has not
- [Remediation engine](remediation-engine-impl.md) and [adaptive thresholds](adaptive-thresholds-impl.md)
- [Change management](CHANGE_MANAGEMENT.md): fitting aDBA into formal change control
- [Roadmap](ROADMAP.md)

### Decision records

| ADR | Subject |
|---|---|
| [001](adr/ADR-001-embedding-single-dacpac.md) | Embedding SQLWATCH in one DACPAC |
| [002](adr/ADR-002-drop-list.md) | What is left out of SQLWATCH |
| [003](adr/ADR-003-fleet-central-rollup.md) | Several instances and a central view |
| [004](adr/ADR-004-outbound-transport.md) | How messages leave the server |
| [005](adr/ADR-005-remediation-tiering.md) | Automatic and approved fixes |
| [006](adr/ADR-006-proactive-perf-loop.md) | The performance loop |
| [007](adr/ADR-007-notification-fabric.md) | Notifications |
| [008](adr/ADR-008-approval-escalation.md) | Approvals and escalation |
| [009](adr/ADR-009-install-autoupdate.md) | Install and update |
| [010](adr/ADR-010-security-model.md) | Security model |
| [011](adr/ADR-011-multi-platform-support.md) | Azure and AWS platforms |
| [012](adr/ADR-012-adaptive-thresholds.md) | Adaptive thresholds |
| [013](adr/ADR-013-change-management.md) | Change management |

## Working on aDBA

- [Contributing](../CONTRIBUTING.md) and [house conventions](../AGENTS.md)
- [Building the DACPAC](BUILD.md) and [CI](CI.md), including the browser tests

## Background research

Written in June 2026, before the product was built, and kept to explain the decisions:
[SQLWATCH internals (R1)](research/R1-sqlwatch-componentisation.md),
[delivery mechanics (R3)](research/R3-delivery-mechanics.md),
[operational practice (R4)](research/R4-operational-canon.md) and
[platform support (R5)](research/R5-platform-support.md).

## Codes used in these documents

The design documents and code comments use short codes for the decisions behind them.

| Code | Meaning |
|---|---|
| D1 | aDBA is for the SQL Server community, and escalation to a human DBA is part of the product |
| D2 | Fixes are tiered: a short safe list runs automatically, everything else needs approval |
| D3 | No AI in the engine. Rules and statistics only |
| D4 | Email, Teams, Slack and Discord from the first version |
| D5 | Find performance problems early, fix the safe ones and explain what was done |
| D6 | Designed for many instances, with a central view |
| D7 | Platform order: on-premises, EC2 and Azure SQL Managed Instance, then RDS, then Azure SQL Database |
| D8 | Thresholds learn each server's normal |
| D9 | Fits into formal change management |
| D-1 to D-10 | The change-management decisions in [CHANGE_MANAGEMENT.md](CHANGE_MANAGEMENT.md) §10 |
| R1, R3, R4, R5 | The research papers above |
| CM-0 to CM-7 | Build steps of the change-management design |
| Canon | [OPERATIONAL_CANON_v1.md](OPERATIONAL_CANON_v1.md) |

**Check ids look similar.** In the check catalogue, and wherever a check is being discussed, A1,
B1, D1, D2 and so on name health checks: D1 is data and log free space. In
[DROP_LIST.md](../DROP_LIST.md), D1 to D7 number the sections of that file.
