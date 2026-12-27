# ADR-005 — Tiered remediation engine (SAFE-AUTO vs APPROVAL, windows, guards, reversibility, audit)

- Status: **Accepted**, implemented (see [remediation-engine-impl.md](../remediation-engine-impl.md))
- Date: 2026-06-27
- Source: D2, [R4](../research/R4-operational-canon.md) Catalog 2, [R1](../research/R1-sqlwatch-componentisation.md) §1.3 (action-queue seam)

## Context
Privileged auto-remediation has real blast radius. D2 mandates a **tiered** model: a tight SAFE-AUTO allowlist, everything else APPROVAL, all logged + reversible. The existing SQLWATCH action queue (`dbo.sqlwatch_meta_action_queue`) is the natural dispatch seam (R1 §1.3) — extend it, don't reinvent.

## Decision

### Action catalog (`adba.action_catalog`)
Every remediation is a config row: `action_code`, `tier` (`SAFE_AUTO`|`APPROVAL`), `is_reversible`, `requires_window`, `guard_set`, parameterised script template, default thresholds. Seeded idempotently from R4 Catalog 2.

### SAFE-AUTO allowlist (D2/R4 — the *only* things that run unattended)
1. `UPDATE STATISTICS` (concurrency-capped; skip if rebuild pending; sample vs FULLSCAN by size).
2. `sp_cycle_errorlog` / `sp_cycle_agent_errorlog` (ensure ≥6 retained; once/day).
3. Clear a **single** plan by `plan_handle` (never instance-wide).
4. **Run an overdue backup — *only inside a maintenance window*** (`BACKUP DATABASE`/`LOG`, CHECKSUM, COPY_ONLY if it would break a diff chain; never `TRUNCATE_ONLY`).
5. Scheduled **CHECKDB** (off-peak; `PHYSICAL_ONLY` for VLDBs).
6. **Retry-once** an idempotent, allowlisted Agent job (`sp_start_job`).
7. **Kill a *confirmed* lead blocker — behind the full guard set** (see below).

**Everything else = APPROVAL** (index rebuild/reorg, file growth, any DDL, config change, general kill, shrink, AG resume/failover). **Corruption repair = APPROVAL + ALWAYS pages a human; never auto-repair.** When in doubt → APPROVAL.

### Maintenance windows (`adba.maintenance_window`, DB-configured)
Per-instance/per-DB weekly windows. Window-gated actions fire only inside an open window. A SAFE-AUTO window action requested outside a window is **deferred, not skipped**, with a deadline; if it can't run before the deadline (e.g. backup RPO breach) it **escalates** rather than silently lapsing.

### Guards (`adba.guard_*`) — pre-execution predicates
The **kill-blocker** guard is the sharpest and gates SAFE-AUTO #7:
- positively identify the **lead** blocker (head of chain);
- verify it is **NOT** a system / backup / replication / Agent-maintenance / HADR session;
- verify blocking duration **and** victim count exceed thresholds;
- verify a **small rollback-cost estimate** (no large open tran that would trigger a long rollback);
- require the blocker's login to be on a **safe-app allowlist**.
Fail any guard → **downgrade to APPROVAL**, never proceed.

### Reversibility (`adba.rollback_script`)
Before a reversible action, capture the undo: previous `sp_configure` value, the `CREATE INDEX` DDL before a `DROP`, prior stats sample, etc. Non-reversible actions (kill, backup) are recorded as such with the reason.

### Audit (`adba.audit_action`, append-only)
Per action: instance, `action_code`, tier, trigger (check/finding id), before/after snapshot, window id, **every guard result**, approval id (if any), outcome, error text, actor (system | approver login). This is the compliance + "what did the robot do, and why" record, and feeds the detailed notification (ADR-007).

### Dispatch
`adba.usp_remediation_dispatch` resolves tier → window → guards; on pass, captures rollback and enqueues `dbo.sqlwatch_meta_action_queue` with `action_exec_type='ADBA_REMEDIATE'`; the **remediation worker** (a queue consumer, runnable async via Broker `sqlwatch_exec`) executes and audits. APPROVAL items create an `adba.approval` + `adba.incident` and enqueue an actionable notification instead of executing.

## Consequences
- Reuses the proven dispatch queue; adds aDBA's safety envelope around it.
- SAFE-AUTO success **downgrades** the notification to Info; failure **escalates** a tier (ADR-008).
- Tight, auditable blast radius; corruption and DDL never unattended.

## Resolved points (2026-06-27)
- **Kill-blocker default:** ship default = **SAFE-AUTO behind the full guard set** (guarded auto-kill **on** out of the box, unless you install with `-DetectionOnly`). Operators can downgrade to APPROVAL via `adba.config`/the action-catalog `tier` if they want it gated. The full guard set (app-allowlist + small-rollback + victim-count) still applies before any auto-kill. The app allowlist ships empty, so in practice aDBA asks a person until someone lists a program.

## Update: the app (2026-12-27)
- **The mode** is changed only through `adba.usp_set_remediation_mode`, which moves the allowlisted actions between tiers with it. `action_catalog.auto_allowed` marks that allowlist, and no setting, in the app or the scripts, makes any other action automatic.
- **A person may request** a backup, CHECKDB, statistics update, index rebuild or file growth (`adba.usp_change_raise`). It always needs an approval, in every mode, and then takes the same windows, worker and audit. That includes `detect_only`, which switches off what aDBA does by itself; a fix that someone switched off on its own stays off for everybody.
- **Without a window:** the person asking may choose not to wait for a maintenance window (`params.run_now`). Whoever approves is told so. A blackout still holds the change back, and aDBA's own requests can never carry the choice.
- **A change of mode** closes aDBA's own requests that the new setting settles. Requests from people, and those a guard sent to a person, stay.
- **Work already done** is not reported as done: a fix that finds nothing to do closes its change as cancelled by the system, with a note starting `Not needed:`. A full backup that a person asked for is always taken.
- **An approved settings fix** (`fix_config_drift`) changes only the settings its request listed.
- **A refused change** is not proposed again for the same target for `refused_change_pause_days` (7). Other targets are not held up by it.
- **An accepted risk** (`adba.risk_acceptance`) stops alerts, scoring and fixes for one check until a date. Emergency checks cannot be accepted, and a warning that turns critical counts again.
- **File growth** leaves room on the disk: `backup_min_free_mb`, or a tenth of a smaller disk.
