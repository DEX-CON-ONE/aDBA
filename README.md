# aDBA — the automated SQL Server DBA

[![CI](https://github.com/DEX-CON-ONE/aDBA/actions/workflows/ci.yml/badge.svg)](https://github.com/DEX-CON-ONE/aDBA/actions/workflows/ci.yml)
[![License: FSL-1.1-MIT](https://img.shields.io/badge/license-FSL--1.1--MIT-blue)](LICENSE.md)
[![SQL Server 2019+](https://img.shields.io/badge/SQL%20Server-2019%2B-blue?logo=microsoftsqlserver&logoColor=white)](https://www.microsoft.com/en-us/sql-server)
[![GitHub Issues](https://img.shields.io/github/issues/DEX-CON-ONE/aDBA)](https://github.com/DEX-CON-ONE/aDBA/issues)

**Meet aDBA, your automated DBA.**

aDBA checks your SQL Servers every few minutes, fixes the routine problems you allow, and asks
you about the rest. Switch automatic fixes on and it takes overdue backups, runs CHECKDB,
updates stale statistics, retries failed jobs, clears a bad query plan and ends a blocking
session, each behind its own safety rules. Index rebuilds, file growth and corruption always
wait for a person. It records every fix it ran, held back or was refused.

It decides what to do from 37 health checks covering backups, corruption, space, blocking,
failed jobs, indexes, security settings and patching. Start by watching, and hand over more as
you come to trust it.

If you use sp_Blitz, Ola Hallengren's jobs or DBA Dash today, keep them. aDBA works beside
them and handles the next step: propose the fix, get a yes, run it and record it.

It is free for your own servers. See [Licence & contributing](#licence--contributing).

> Tested on SQL Server 2019, 2022 and 2025, on Windows and Linux. Read
> [Before you start](#before-you-start) for what is not covered yet.

---

## Try it in 60 seconds — no install

`scripts/Invoke-aDBAAudit.ps1` is a single, standalone, **strictly read-only** script.
No modules, no DACPAC, no aDBA install, zero writes to the server:

```powershell
./scripts/Invoke-aDBAAudit.ps1 -SqlInstance 'HOST\INSTANCE'                              # Windows auth
./scripts/Invoke-aDBAAudit.ps1 -SqlInstance 'HOST,1433' -SqlCredential (Get-Credential)  # SQL auth
```

It sets `LOCK_TIMEOUT 5000` and `READ UNCOMMITTED` on its session, so it can never block
your workload for more than 5 seconds, and gives you a scored console summary plus a
self-contained HTML report in under a minute:

```
  HEALTH SCORE: 53/100 (D)
  Findings: 0 emergency, 3 critical, 2 warning, 3 info

  FIX FIRST:
    1. [B1] 3 user database(s) have NEVER had a full backup: Payroll, Sales, Stock. ...
    2. [C1] 3 database(s) are overdue an integrity check ...
    3. [B2] 1 FULL-recovery database(s) have overdue (or missing) log backups ...
    4. [S1] The sa login is ENABLED and still named sa ...
    5. [E3] Possible memory pressure: page life expectancy is 136s ...

  Report written: aDBA-Audit-....html
```

(From a sample server, shortened to fit.) To print the 28 audit checks without connecting to
anything, add `-ListChecks`. The script still needs a value for `-SqlInstance`, and any word
will do:

```powershell
./scripts/Invoke-aDBAAudit.ps1 -SqlInstance 'any' -ListChecks
```

---

## 5-minute install

Full walkthrough, prerequisites, and troubleshooting: **[QUICKSTART.md](QUICKSTART.md)**.
The short version: download `adba-<version>.zip` from the
[latest release](https://github.com/DEX-CON-ONE/aDBA/releases/latest), install
[`sqlpackage`](https://aka.ms/sqlpackage), then:

```powershell
Unblock-File ./adba-*.zip
Expand-Archive ./adba-*.zip -DestinationPath ./aDBA
cd ./aDBA/adba-*

# Windows auth
./Install-aDBA.ps1 -SqlInstance 'HOST\INSTANCE' -DetectionOnly

# SQL auth
./Install-aDBA.ps1 -SqlInstance 'HOST,1433' -SqlCredential (Get-Credential) -DetectionOnly
```

**Keep `-DetectionOnly` in the command.** With it, aDBA checks and alerts, and fixes nothing
by itself. Without it, a new install starts in `auto_within_windows`: backups, CHECKDB and
statistics updates can run from 01:00 to 05:00 server time, and retrying a failed aDBA job or
clearing one bad plan can happen at any time, behind safety tests. It ends a blocking session by itself only
for programs you have listed, and otherwise asks.

In watch-only mode, each fix it *would* have made is recorded as `blocked`. When
you're ready, the app's Settings page or `Set-aDBAConfig.ps1 -RemediationMode` moves you up a ladder — `detect_only`
→ `approval` (a human clicks a link before anything runs) → `auto_within_windows` (safe
fixes run unattended, with backups, CHECKDB and statistics kept to your maintenance window).

---

## What it does

**37 health checks across 14 domains** (A to N), each with a severity and, where a safe fix
exists, an action:

| Domain | What it covers |
|---|---|
| A | Instance reachability, database state, SQL Server crashes |
| B | Backup age (full/log), backup verification, test restores (off until you switch them on) |
| C | CHECKDB currency, corruption (823/824/825) |
| D | Database and volume free space, tempdb pressure, space used by crash dumps |
| E | Wait-stat regression, bad cached plans, memory pressure (PLE) |
| F | Blocking chains, deadlocks |
| G | Agent job failures, long-running/hung jobs |
| H | Best-practice config drift (MAXDOP, cost threshold, auto-shrink, page verify) |
| I | Restarts and failovers, cluster nodes down, availability group health and lag ([guide](docs/CLUSTERS.md)) |
| J | Stats staleness, index fragmentation, missing/unused indexes |
| K | **Security defaults** — certificate expiry, forced encryption off, self-signed TLS certs, weak authentication mode |
| L | **Modern-features posture** (SQL Server 2025/ver17+) — optimized locking, tempdb Resource Governor limits, preview features enabled in production |
| M | **CU currency** — cumulative-update lag against a shipped reference table |
| N | Arc/Fabric-mirroring health — change-feed errors on mirrored databases |

Ten checks **learn what is normal for your server** over about 14 days: tempdb, waits, slow
plans, memory, blocking, deadlocks, long-running jobs, statistics, fragmentation and missing
indexes. The other 27 use fixed limits, because "no backup in 25 hours" is wrong everywhere.
Full reference: [`docs/check-catalog-impl.md`](docs/check-catalog-impl.md).

**Every server on one page.** Make one server the central one: the others send it a short signed
summary, and it alerts you when one stops reporting. Setup: [`docs/central-view.md`](docs/central-view.md).

**Tiered remediation**, never a black box:

| Tier | Behaviour |
|---|---|
| **SAFE_AUTO** | Runs automatically once you allow it. Backups, CHECKDB and statistics wait for an open maintenance window; the rest must pass their guards |
| **APPROVAL** | A person approves from an emailed link or in the app before anything runs. Fixes that need a maintenance window, such as an index rebuild, then wait for one |
| **Guarded emergency** | e.g. ending a session that blocks others: guard-governed, never window-gated, always audited. It asks a person until you list the programs it may disconnect |

**One page to run it from.** `scripts/Start-aDBAApp.ps1` starts the aDBA app for one server:

- **Health**: the score, each finding with what aDBA is doing about it, and when every database
  was last backed up and checked for corruption. A finding you can live with can be accepted for
  a while, with a reason.
- **Changes**: what waits for your decision, with the facts it is based on, then what is scheduled
  and what has finished. Decide one request or several together. You can request a change yourself,
  such as a backup or an index rebuild, for the next window or at once, and cancel one that has not started.
- **Activity**: what aDBA did, who decided, and who changed which setting.
- **Settings**: what aDBA may do by itself, maintenance windows, quiet periods, checks, alerts and
  limits.

People sign in by name, and every decision and setting is recorded with that name. Put the app
behind a proxy with TLS before opening it to other machines.
[Start it in two commands](QUICKSTART.md#5-open-the-app).

**Reports as files.** `scripts/Export-aDBAReport.ps1` writes one server's score, findings and
fixes to a single HTML file. `scripts/Export-aDBAFleetReport.ps1` puts every server you list on
one page, worst first, and shows a server it cannot reach instead of hiding it. How to run
both: [QUICKSTART, step 8](QUICKSTART.md#8-day-2-your-daily-picture).

**Notifications** on Email, Microsoft Teams, Slack and Discord (plus PagerDuty for
paging) — each channel is independent; one with no secret configured is skipped, never fatal.

**Quiet periods.** `EXEC adba.usp_quiet_start @minutes = 90, @reason = N'Patching';` holds back
alerts during planned work. Corruption still alerts, and whatever is still wrong afterwards is
reported when the period ends.

**Change windows for formal environments, off by default.** You can register your
applications and environments, and give each one its own maintenance windows and blackout
dates. Every change that needs a decision has a record with its reason, risk, decision and result.
Connecting to ServiceNow, Jira or Azure DevOps is planned and not available yet. Details: [`docs/CHANGE_MANAGEMENT.md`](docs/CHANGE_MANAGEMENT.md).

---

## Before you start

- It needs SQL Server 2019 or later. Every change is tested on SQL Server 2019, 2022 and 2025,
  on Windows and on Linux.
- Availability group support was tested by hand on two SQL Server 2022 servers on Linux.
  Failover cluster support has only been tested with simulated node moves, not on a real
  cluster. Read [the cluster guide](docs/CLUSTERS.md) before you install on either.
- Installing needs a sysadmin login. With `-LeastPrivilege`, detection then runs as a limited one.
- It does not check replication, log shipping, CPU or disk speed. Test restores are off until
  you switch them on.
- The [central view](docs/central-view.md) has one central server and no standby. Each server
  still sends its own alerts, and the page is exported on a schedule.
- On Linux, in a container or on Azure SQL Managed Instance, you must run the alert sender
  yourself. See
  [the steps](docs/notification-fabric-impl.md#5a-linux-containers-and-managed-instance).
- The scripts check the server's certificate. A test server with a self-signed one needs
  `-TrustServerCertificate`.

---

## Trust

- **No AI touches your server.** Detection, thresholds and remediation are 100%
  deterministic — every check is a plain T-SQL query, every fix a reviewed, parameterised
  T-SQL template committed to this repository. No LLM sits in the decision path, and none
  authors or triggers a change to your data. See [SECURITY.md](SECURITY.md).
- **No telemetry, no phone-home — in writing.** Nothing is sent to Dexteritas Consulting
  Ltd/SQLOPTIMISE or anyone else. The only outbound calls it ever makes are the
  notification channels **you** configure, to destinations **you** supply — see
  [TELEMETRY.md](TELEMETRY.md).
- **Self-hosted.** aDBA runs entirely inside your own SQL Server and your own PowerShell;
  there's no hosted service and nothing to sign up for.
- **Secrets never go in the database.** SMTP credentials, webhook URLs and HMAC signing
  keys live in the OS credential store or a local, gitignored secret file on the SQL
  Server host — never in `adba.config`, never in this repository.

---

## Support & services

**Community support is free**, via [GitHub issues](https://github.com/DEX-CON-ONE/aDBA/issues) —
that's the main channel, not a lesser one. If you'd rather have a second pair of eyes, I
offer paid support packages for self-managed installs and a professional review of your
audit results, direct from me (13 years as a DBA consultant). No hard sell — email
[Gareth@SQLOPTIMISE.com](mailto:Gareth@SQLOPTIMISE.com) if that's useful to you.

---

## Licence & contributing

**Licence: [FSL-1.1-MIT](LICENSE.md)** (Functional Source License 1.1, MIT Future
Licence) — licensor **Dexteritas Consulting Ltd (trading as SQLOPTIMISE)**. Source-available.
**Free forever for your own servers** — dev, test and production, commercial or not — and
every release automatically becomes MIT open source two years after it ships. The only
restriction in the meantime: you can't resell aDBA, rehost it, or offer it as a
competing service. Full detail, and the plain-English MSP/consultant FAQ:
[STEWARDSHIP.md](STEWARDSHIP.md).

- Contributing (CLA + CI gates): [CONTRIBUTING.md](CONTRIBUTING.md) / [CLA.md](CLA.md)
- Security policy and posture: [SECURITY.md](SECURITY.md)
- Vendored SQLWATCH engine attribution (MIT): [NOTICE.md](NOTICE.md)

| | |
|--|--|
| **GitHub** | [SQLOPTIMISE](https://github.com/SQLOPTIMISE) |
| **Email** | Gareth@SQLOPTIMISE.com |
| **Website** | [www.sqloptimise.com](https://www.sqloptimise.com) |

---

## Project history

aDBA is built on the excellent open-source work of
**[Brent Ozar's First Responder Kit](https://github.com/BrentOzarULTD/SQL-Server-First-Responder-Kit)**,
**[Ola Hallengren's Maintenance Solution](https://ola.hallengren.com/)**,
**[Adam Mechanic's sp_WhoIsActive](http://whoisactive.com/)**,
**[SQLWATCH](https://sqlwatch.io/)** (vendored collector and check engine, curated subset,
remains MIT — [NOTICE.md](NOTICE.md) / [VENDORED.md](VENDORED.md)), and the
**[dbatools](https://dbatools.io/)** community.

The [documentation index](docs/README.md) lists every guide and design document. To see how
aDBA works inside, start with [the architecture](docs/ARCHITECTURE.md). For what is planned
next, see [the roadmap](docs/ROADMAP.md).
