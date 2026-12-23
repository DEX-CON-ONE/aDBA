# ADR-001 — Embedding: vendor a curated SQLWATCH subset into one aDBA-owned SSDT project (single DACPAC, single version)

- Status: **Accepted**, implemented
- Date: 2026-06-27
- Source: [R1](../research/R1-sqlwatch-componentisation.md) §4

## Context
SQLWATCH ships as **one monolithic SSDT DACPAC** into a single user database; there is no module boundary — every "component" is objects in `dbo` wired by 95 FKs, Service Broker, and Agent jobs (R1 §0). Upstream is effectively frozen (dev moved to commercial sqlwatch.cloud), so the usual benefit of a git submodule (easy upstream merges) is ~zero. aDBA must own a clean **self-update** path for both the embedded subset and its own layer.

## Options
1. **Git submodule of upstream** — pulls the whole project (CLR, central-repo, importer, dashboard), couples our build to upstream layout, can't drop/extend. Worst fit (frozen upstream → no merge benefit).
2. **Vendor the full DACPAC as an opaque binary, deploy aDBA objects separately** — can't drop CLR/repo, can't own `DropObjectsNotInSource`, two publish steps, two version stories.
3. **Vendor the curated subset into one aDBA-owned SSDT/SDK project, keep `dbo` names, add `adba` schema** — chosen.

## Decision
Adopt option 3. Copy only the KEEP objects (ADR-002) of upstream **4.11.0.576** into a new SSDT/SDK-style project `aDBA.Database`. **Preserve SQLWATCH `dbo.sqlwatch_*` object names** (engine stays recognisable + upstream-traceable). Put **all aDBA-owned objects in a new `adba` schema**. Produce **one `aDBA.dacpac`, one version**; `sqlpackage /Action:Publish` is the entire install + upgrade for both layers simultaneously.

## Consequences
- **One publish, one self-update path** — exactly what auto-update needs (ADR-009). No two-train coordination.
- Freedom to **drop** unwanted objects (let `DropObjectsNotInSource=true` enforce convergence) and **extend** the action queue with aDBA action types without forking a binary.
- Keeps SQLWATCH's biggest assets: config-as-data, declarative schema-compare upgrade, Broker/Agent dual invocation.
- **Two version rows:** keep `dbo.sqlwatch_app_version` (embedded-subset provenance) and add `adba.adba_version` (aDBA layer); both append-only.
- **Guardrails:** `VENDORED.md` records the exact upstream tag (4.11.0.576) + documented diff; run a SqlPackage **DeployReport** against a copy of the target database before any drop to prove the set is FK-clean and non-lossy.
- Dedicated database mandatory (RCSI + EnableBroker + SIMPLE are DB-level; can't share a DB).
