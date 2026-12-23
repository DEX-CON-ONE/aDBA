# ADR-009 — Install + auto-update

- Status: **Accepted.** Install and upgrade have shipped as `Install-aDBA.ps1`; the self-update job and the `-Role` parameter have not
- Date: 2026-06-27
- Source: [R3](../research/R3-delivery-mechanics.md) §1+§2, [R1](../research/R1-sqlwatch-componentisation.md) §3

## Context
One-command, self-configuring install; auto-update that never silently performs a risky schema change.

## Decision — Install (self-configuring, one command)
`Install-aDBA -SqlInstance <inst> -Database aDBA -Role standalone|agent|central`:
1. Download the release (or `-LocalFile` for air-gapped) → `Publish-DbaDacPackage` (wraps `SqlPackage /Action:Publish`) deploys the DACPAC declaratively (all-or-nothing).
2. **Post-deploy auto-config probe** (embedded in the DACPAC): edition/version (`SERVERPROPERTY`), **Agent presence** (`sys.dm_server_services`; Express → Windows Task Scheduler fallback), **Database Mail** profile (`msdb.sysmail_profile`), **drive layout** (`sys.dm_os_volume_stats`), tempdb/CPU/memory (`sys.dm_os_sys_info`) to **size default thresholds rather than hardcode**, and which **channel secrets** are present (enable only configured channels).
3. Seed config idempotently (`MERGE`/`IF NOT EXISTS`); create Agent jobs (or Task Scheduler tasks); stamp `dbo.sqlwatch_app_version` + `adba.adba_version` + extended properties.
Ship both a **dbatools-compatible PS module** and a **bare `SqlPackage.exe` + post-deploy** path for PowerShell-restricted shops; a helper fetches SqlPackage if missing.

## Decision — Update (declarative, data-loss-safe)
- **Schema (tables/procs/views/jobs):** declarative DACPAC schema-compare — re-publishing the newer DACPAC computes the minimal delta (`DropObjectsNotInSource=true` keeps target converged). **`BlockOnPossibleDataLoss=true` is never overridden by the auto-updater.**
- **Data-shape changes DACPAC can't do** (type conversions, splits, back-fills): explicit **idempotent** pre/post-deploy migration scripts keyed off the **append-only version table** so re-runs are safe.
- **XE caveat (R1 §3.4):** SSDT can't ALTER existing XE sessions — carry the drop/recreate scripts (`PreDeployment2`/`DropXES`) in the DACPAC or the XE collectors silently run against a stale session.
- **Pre-deploy safety:** snapshot config tables (BCP/`SELECT INTO`) before any publish.

## Decision — Self-update job
Opt-in Agent job: (a) read latest tag from the **GitHub Releases API**, (b) compare to the version table, (c) if newer **and** inside a maintenance window → **auto-publish additive-only** changes; **approval-gate anything potentially lossy** (same safe-auto-vs-approval concept as remediation, via ADR-008). Fallback = notify-only. GitHub token lives in the **sender vault, never the DB** (ADR-010).

## Consequences
- One DACPAC = install and upgrade for both layers (ADR-001).
- Append-only version rows give a full upgrade audit + queryable "what's installed when".
- Keeps the "auto-updating" promise without surprise schema changes; lossy changes always gated.
