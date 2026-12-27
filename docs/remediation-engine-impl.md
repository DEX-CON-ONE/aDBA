# Tiered remediation + approval/escalation engine — implementation (ADR-005 / ADR-008)

This is the **engine structure** that turns a triggered remediation into a safe,
audited outcome: resolve its safety **tier**, gate SAFE-AUTO actions behind a
**maintenance window** and a **guard set**, capture reversibility, and either enqueue
the action for the async **worker** or open a magic-link **approval** for a human —
**never executing inline at dispatch**. It implements ADR-005 (tiering / windows /
guards / reversibility / audit) and ADR-008 (approval + incident).

**Scope: the engine structure.** The twelve shipped actions, their guards and their T-SQL
templates are described in [action-catalog-impl.md](action-catalog-impl.md), and the agreed
SAFE-AUTO line is in [OPERATIONAL_CANON_v1.md](OPERATIONAL_CANON_v1.md) §2.

All objects live in schema **`adba`**; vendored SQLWATCH stays in `dbo`. The dispatch
seam reuses **`dbo.sqlwatch_meta_action_queue`** (ARCHITECTURE §2) with new
`action_exec_type` values `ADBA_REMEDIATE` (run an action) and `ADBA_NOTIFY` (raise an
actionable approval notification). No CLR, TRUSTWORTHY OFF. Everything is idempotent
(MERGE seeds; re-publish-safe explicit-OR CHECK form). **No secrets in the DB** (ADR-010).

## Objects added

| Type | Object | Role |
|------|--------|------|
| Table (config) | `adba.action_catalog` | One row per remediation: `tier` (SAFE_AUTO\|APPROVAL), `requires_window`, `guard_set`, `is_reversible`/`rollback_capture`, parameterised `script_template`, `default_thresholds`, per-platform availability (`available_box/ec2/mi`, ADR-011), `enabled`. |
| Table (config) | `adba.maintenance_window` | Weekly windows: `days_of_week` 7-bit mask (Sun=bit0..Sat=bit6), `start_time`/`end_time` (overnight wrap supported), `timezone` note, `enabled`. |
| Table (append-only) | `adba.remediation_audit` | Every attempt: instance, action, tier, `trigger_ref`, before/after snapshot, `window_id`, `guard_results` (JSON), `approval_id`, `outcome` (success\|failed\|deferred\|blocked), `error_text`, `actor`, started/completed UTC. |
| Table | `adba.incident` | Open issue requiring tracking/decision (ADR-008): instance, severity (Info\|Warning\|Critical\|Emergency), summary, open/closed lifecycle. |
| Table | `adba.approval` | Magic-link approval: `token_hash` (one-way **hash reference**, NOT the token), `single_use`, `expires_utc`, status (pending\|approved\|rejected\|expired\|consumed), approver, decided_utc. |
| Table | `adba.change_request` | One row per change, from request to result: who asked and why, target, risk, state, who decided. The app's Changes page. |
| Table (config) | `adba.guard_definition` | Guard registry: `guard_name`, `guard_kind` (scalar_fn\|allowlist\|threshold), `config_json` tunables. Kill-blocker decomposes into `small_rollback` / `app_allowlist` / `victim_count` / `not_system`. |
| Function (scalar) | `adba.ufn_guard_small_rollback` | PASS iff the blocker's open-tran log footprint ≤ threshold; **fail-safe** (returns 0) on any NULL/uncertainty. Deterministic + unit-testable. |
| Function (inline TVF) | `adba.ufn_window_is_open` | Is any enabled window open at a given server-local instant? (same-day + overnight wrap). Instant passed in for testability. |
| Procedure | `adba.usp_guard_evaluate` | Runs an action's `guard_set`; returns `@all_passed` + `@results_json` audit. Any guard that fails or cannot be evaluated routes the action to APPROVAL (**fail-safe**). |
| Procedure | `adba.usp_remediation_dispatch` | The decision point (below). Resolves tier → window → guards; enqueues or opens approval; audits. Never executes inline. |
| Procedure | `adba.usp_change_open` | Turns a dispatch or a person's request into a change: queues it, or opens the incident and approval. |
| Procedure | `adba.usp_change_raise` / `adba.usp_change_cancel` | A person asks for a change (it always needs approval), or cancels one that has not started. `@run_now = 1` lifts the wait for a maintenance window, never a blackout. |
| Procedure | `adba.usp_change_withdraw` | After the mode or a fix is changed: closes aDBA's own waiting requests that the new setting settles. |
| Procedure | `adba.usp_recheck_fixed` | Makes a check due again as soon as a fix for it has finished. |
| Procedure | `adba.usp_remediation_worker` | The async queue consumer (below): claim → resolve template → guarded exec (try/catch) → before/after + outcome audit → close queue item. |
| Seed | `Scripts/PostDeploy/Seed.RemediationEngine.sql` | Idempotent MERGE seeding the actions, their guards and one default window. |

### Three example actions

| action_code | tier | requires_window | guards | notes |
|---|---|---|---|---|
| `update_statistics` | SAFE_AUTO | yes | — | reversible-noted (prior stats sample) |
| `cycle_errorlog` | SAFE_AUTO | yes | — | non-reversible |
| `index_rebuild` | APPROVAL | yes | — | DDL → always human-gated (ADR-005) |

Default window: `Default nightly`, every day 01:00–05:00 server-local.

## Dispatch flow (`adba.usp_remediation_dispatch`)

```
trigger (action_code, sql_instance, trigger_ref, context-json, at_local)
        │
        ▼
1. resolve catalog row ── unknown/disabled ─► audit 'blocked'  (stop)
        │
   tier = catalog.tier
        │
   ┌────┴───────────────── SAFE_AUTO ─────────────────────────────┐
   │                                                               │
2a. requires_window & no window open  ─► audit 'deferred' (stop)   │  (DEFER, not skip;
   │                                                               │   escalation tick
2b. evaluate guard_set                                             │   chases deadline)
   │      any guard FAIL ──────────────────────────────────► downgrade ──┐
   │      all PASS                                                        │
2c. capture rollback note; INSERT audit 'success' (actor=system);        │
   │  enqueue dbo.sqlwatch_meta_action_queue                              │
   │      action_exec_type = 'ADBA_REMEDIATE', action_exec = {descriptor} │
   │  (worker executes later) ─► outcome 'success' (stop)                 │
   │                                                                      ▼
   └──────────────────────────── APPROVAL (native or downgraded) ────────┘
4. open adba.incident (status=open) + adba.approval
        token_hash = NULL  (sender mints + HMAC-signs the link; writes back the HASH)
        single_use = 1, expires_utc = now+24h, status = pending
   INSERT audit 'blocked' (approval_id, guard_results threaded)
   enqueue action_exec_type = 'ADBA_NOTIFY', action_exec = {approval_request descriptor}
   ─► outcome 'blocked' (await human)
```

Key invariants:
- **Never executes inline.** Dispatch only enqueues or opens an approval.
- **Defer ≠ skip.** A window-required SAFE-AUTO action with no open window is audited
  `deferred` and is *not* enqueued — it is retried by the next dispatch cycle, and the
  escalation tick (out of scope here) escalates on deadline breach.
- **Approval says what, the window says when.** An action with `requires_window` stays
  queued until a window opens (`adba.ufn_approved_action_wait`, checked by the worker at pickup).
  After `approved_action_max_wait_days` (8) without one it is closed as failed and audited. This covers automatic
  fixes too, if their window closes before the worker reaches them.
- **Guard fail downgrades, never proceeds.** Any guard fail flips the effective tier to
  APPROVAL; the action becomes a human decision, not an unattended run.
- **Audit row always written** for every terminal path (blocked/deferred/success).
- **Enqueued payload is a JSON descriptor**, not free SQL — the worker resolves the
  committed, parameterised `script_template` from the catalog by `action_code`.

## Guard model (`adba.usp_guard_evaluate` + `adba.ufn_guard_*`)

A SAFE-AUTO action names a comma-separated `guard_set`. `usp_guard_evaluate` splits it,
looks each guard up in `adba.guard_definition`, evaluates by `guard_kind`, and returns
`@all_passed` plus a `@results_json` array (`{guard, kind, passed, reason}`) written
verbatim into `remediation_audit.guard_results`.

**Fail-safe is the design principle.** A guard that is missing from the registry,
disabled, or not-yet-implemented returns `passed = 0` with a reason — uncertainty
**never** passes, so the action routes to APPROVAL rather than running unattended.

The **kill-blocker** guard (ADR-005 SAFE-AUTO #7) decomposes into:
- `small_rollback` — **worked**: `ufn_guard_small_rollback(@log_bytes, @max)` PASS iff
  footprint ≤ threshold; NULL footprint/threshold ⇒ FAIL.
- `app_allowlist` — scaffolded: blocker login/app on the safe-app allowlist (`config_json.allowed_apps`).
- `victim_count` — scaffolded: blocking duration AND victim count exceed thresholds.
- `not_system` — scaffolded: blocker is NOT a system/backup/replication/Agent/HADR session.

The live facts a guard needs (e.g. `log_bytes`, `victim_count`) are passed as the JSON
`@context` from the check/finding that triggered the action, so the guard functions stay
pure and unit-testable (no DMV coupling inside the function).

## Worker (`adba.usp_remediation_worker`)

The async executor — runnable via the vendored Broker service `dbo.sqlwatch_exec`
(activation) **or** a SQL Agent poll job (same body):

1. **Claim** the next `ADBA_REMEDIATE` item by an atomic `UPDATE … OUTPUT` flipping
   `exec_status NULL → 'PROCESSING'` under `READPAST, UPDLOCK, ROWLOCK` — two workers
   never grab the same row.
2. **Resolve** `action_code` from the descriptor → `script_template` from the catalog.
3. **Execute** the parameterised template via `sp_executesql` (binds `@sql_instance`;
   per-action params filled with catalog content later) inside a **per-item try/catch** —
   one failure never aborts the batch.
4. **Audit** a second row (the dispatcher wrote the dispatch row) with before/after
   snapshots and `outcome` success|failed (+ `error_text` on failure).
5. **Close** the queue item to `OK` / `FAILED`.

## Security (ADR-010)

- **No secret in the DB.** `approval.token_hash` is a one-way **hash reference**, left
  NULL at dispatch; the external sender mints the random HMAC-signed magic-link and writes
  back only the hash. A tSQLt test asserts no token is stored at dispatch.
- **No free-text SQL from checks.** `script_template` is committed, code-reviewed catalog
  content executed via `sp_executesql` with bound parameters; the enqueued payload is a
  small JSON descriptor, never SQL.
- **Fail-safe gating.** Window closed ⇒ defer; any guard uncertainty ⇒ downgrade to
  APPROVAL. DDL (`index_rebuild`) is APPROVAL by tier and never auto-runs.

## Tests (`tests/sql/TestClass.aDBA.sql`, class `[aDBATests]`)

Engine coverage appended to the existing suite:
- engine objects exist; representative actions seeded with expected tiers;
- `ufn_guard_small_rollback` pass/fail/fail-safe; `ufn_window_is_open` gating;
- **tier resolution** — SAFE_AUTO enqueues `ADBA_REMEDIATE` + audits success (no approval);
- **window gating defers, not skips** — audited `deferred`, not enqueued;
- **guard fail downgrades to APPROVAL** — opens incident+approval, audits tier=APPROVAL
  with `guard_results`, not enqueued for execution;
- **APPROVAL tier** — opens approval, enqueues `ADBA_NOTIFY` (not REMEDIATE), audits blocked;
- **audit row written** on every path; **no secret in approval** (`token_hash` NULL,
  single_use + time-boxed);
- worker happy-path (marks OK, audits success) and **fault isolation** (failing template
  ⇒ FAILED + audited failed with `error_text`).

## Related parts

- Action catalogue, guard bodies and script templates: [action-catalog-impl.md](action-catalog-impl.md)
- Escalation timers (`adba.usp_escalation_tick`) and the magic-link sender: [notification-fabric-impl.md](notification-fabric-impl.md)
- How detection, dispatch and the worker are scheduled: [operability-impl.md](operability-impl.md)
