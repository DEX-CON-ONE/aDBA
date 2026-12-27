# ADR-013 — Enterprise Change Management (D9): native RFC, app/environment awareness, impact-classed scheduling, ITSM adapters

- **Status:** Accepted 2026-07-04. **Partly implemented:** the schema, impact classes, application
  registry, scoped windows, blackouts and metric views have shipped. A change request is
  written for every change, and people can raise their own. The `change_managed` mode, validation and
  the ITSM connectors have not shipped (see `CHANGE_MANAGEMENT.md`, "Implementation status")
- **Date:** 2026-07-04
- **Drives:** requirement D9 (enterprise change management)
- **Depends on:** ADR-003 (fleet topology, HMAC push, linked-server ban), ADR-004/ADR-011 (external-runner seam), ADR-005 (remediation tiering, defer-not-skip, deadline-escalate), ADR-006 (verify re-sample loop), ADR-007 (notification fabric), ADR-008 (approval/magic-link), ADR-010 (no secrets in DB)

---

## Context

D9 requires aDBA to integrate into enterprises that run formal change control (ITIL 4 change
enablement, or Agile/DevOps change flows). Concretely: (a) awareness of applications and their
environments; (b) validation of changes on non-production first; (c) RFCs that wait for approval;
(d) approved changes scheduled appropriately — app-specific maintenance schedule for
service-affecting changes, immediate execution for non-impacting ones.

### What we already have (verified against the repo 2026-07-04)

The remediation engine is, unknowingly, most of an ITIL change engine:

| aDBA today | ITIL 4 concept |
|---|---|
| `adba.action_catalog` row (committed, parameterised, guarded) | Change **model** (pre-defined, risk-assessed procedure) |
| `tier = SAFE_AUTO` (guards + window + audit) | Pre-authorised **STANDARD change** executed by an automated change authority |
| `tier = APPROVAL` + `adba.incident` + `adba.approval` magic-link | **NORMAL change** with a delegated change authority (ADR-008 stores `approver`/`decided_utc` = the authorisation evidence) |
| `kill_blocker` under live blocking; corruption path | **EMERGENCY change** (act, then document; mandatory review) |
| `adba.maintenance_window` | Change window (partial — see gaps) |
| `adba.remediation_audit` (before/after snapshots, `guard_results`, `window_id`, `approval_id`, `actor`, outcome) | Implementation record + ~70% of the auditor evidence pack |
| ADR-006 verify re-sample | Post-implementation review (perf findings only today) |
| `rollback_capture` / `is_reversible` | Backout plan |
| Notification fabric: `adba.outbound_message` + `adba.notification_route` + signed dumb sender | The adapter pattern to copy for ITSM connectors |
| In-flight `remediation_mode` ladder (`detect_only → approval → auto_within_windows`) | Governance posture dial |

### What is structurally missing

1. **No application/environment entity at all.** Nothing maps databases → applications →
   environments (prod/non-prod). D9(a) is unimplementable without a new registry.
2. **`adba.maintenance_window` is instance-wide, weekly-recurring only** — no per-app scope, no
   one-off dated windows, no blackout/freeze type. D9(d) per-app scheduling is blocked, and
   `auto_within_windows` would happily mutate during a customer's Black-Friday change freeze.
3. **No service-impact classification.** `action_catalog` has `tier`/`requires_window` but nothing
   distinguishing "service-affecting" from "non-impacting", and no per-app variance.
4. **No RFC record.** `adba.incident` (`open|closed` only) is the de-facto container; there is no
   change record with a lifecycle, planned window, test evidence, or PIR outcome — the ONE table
   an auditor asks for ("show me every change, who approved it, when it was approved to run vs
   when it ran, the test evidence, the backout plan, and the verification").
5. **No governance of the SAFE_AUTO list itself.** `action_catalog` edits carry only
   `modified_by/modified_utc`. For auditors, the pre-authorisation of a standard change *model*
   (who approved putting this action on the auto list, and periodic re-attestation) is precisely
   the evidence they target — today it does not exist.
6. **A latent audit bug:** `usp_remediation_dispatch` records `window_id` as
   `SELECT TOP(1) … ORDER BY window_id` over *enabled* windows (lines 156–161), i.e. the first
   enabled window, not necessarily the one that matched `ufn_window_is_open`. Harmless with one
   window; a mis-audit the moment there are several. Must be fixed as part of this work.

### External evidence shaping the decision

- **ITIL 4** explicitly allows the change authority to be "a person, team, or automated
  mechanism" — a central CAB is not mandatory. SAFE_AUTO *is* an automated change authority.
- **DORA** (2019, dora.dev): external CABs correlate 2.6× with low performers and do not reduce
  change-fail rate; recommended posture is peer review + automated gates with auditability. So we
  must serve both heavyweight ITIL *and* lightweight DevOps postures **from one engine via
  config**, not a forked product.
- **IIA GTAG (IT Change Management)**: auditors want per-change what/why/who-authorised/when
  (approved vs ran)/test evidence/backout plan/verification, plus a detective control reconciling
  actual changes against approved records, plus pre-authorisation + periodic re-review evidence
  for automated standard changes.
- **ITSM API ground truth:** ServiceNow has a dedicated Change Management API (`sn_chg_rest`) but
  **no native webhooks** — polling is the only return path aDBA can guarantee unilaterally. JSM's
  approval REST endpoints are formally *experimental*. Azure DevOps has no change-approval object
  on work items at all. State models are customer-customised → all mappings must be config data.
- **SQL Server impact reality:** ONLINE index rebuild still takes a SCH-M lock at completion and
  has a documented bug where an "online" rowstore clustered rebuild silently runs offline —
  rebuild can never default to non-impacting. Impact is edition/size/mode-dependent, so a static
  per-action constant is insufficient; classification must be resolvable at dispatch time.

### Constraints carried in

Config-as-data; no secrets in DB (ADR-010); deterministic v1 (D3 — no AI in this path);
reversible + audited mutations; **native RFC must be first-class — the product must not require
an external service to function** (D9 constraint); detection-only stays available as an install option
(`-DetectionOnly`); zero behaviour change for existing installs that configure nothing.
Precisely: on an unmanaged target (zero `adba.application` rows mapping the database) the
impact-class scheduler is INACTIVE — `requires_window` remains the only window gate, for
SAFE_AUTO and approved fixes alike; `resolved_impact` is stamped for audit only (see
`CHANGE_MANAGEMENT.md` §2.3).

---

## Decision

Adopt the change-management layer as **seven additive moves**, all config-as-data, all defaulting
to today's behaviour when unconfigured. Schema detail, state machine, flows, and config keys are
in `CHANGE_MANAGEMENT.md` (the companion design doc).

### 1. App/environment registry (D9a)

New tables `adba.application`, `adba.app_environment` (env_type `prod|preprod|uat|test|dev`,
`sql_instance` + `database_name` mapping, `is_validation_target`, `validates_app_env_id` self-link
non-prod→prod), and `adba.app_action_override`. Per-app `change_posture`
(`itil_normal | devops_lightweight | none`) and change-authority routing live on
`adba.application`. CMDB integration is an **import surface only** (`adba.usp_import_app_registry`,
idempotent MERGE from a documented JSON shape) — never a live CMDB dependency. Unmapped databases
degrade to instance-level behaviour, visibly. `approvals_required` is CHECK-constrained to >= 1;
registry mutations are detective-audited (registry delta section in the quarterly attestation
digest; Warning when a database with open `change_request` rows is unmapped) and write access to
the registry tables is restricted to the `adba_admin` role in the ADR-010 least-privilege matrix.

### 2. Windows evolve, not fork (D9d)

`adba.maintenance_window` gains nullable `application_id` (NULL = instance-wide, preserving
today's rows and seed), `window_type` (`maintenance|blackout`), and optional one-off dated
windows (`active_from_date`/`active_to_date`) alongside the weekly bitmask. Rules: blackout beats
maintenance; a database mapped to N applications schedules into the **intersection** of open
windows; empty intersection ⇒ existing defer-not-skip + deadline-escalate semantics (ADR-005)
plus a loud "unschedulable change" surface. The dispatch `window_id` recording bug is fixed in
the same change (`ufn_window_is_open` returns the **matching** window).

### 3. Impact classification (D9d)

`adba.action_catalog` gains `service_impact` (`SERVICE_AFFECTING | PERFORMANCE_IMPACTING |
NON_IMPACTING | CONDITIONAL`) and `validation_requirement` (`required | advisory |
not_applicable`). `CONDITIONAL` is resolved at dispatch time by a guard probe (edition/size/mode
— e.g. index rebuild ONLINE-capable on Enterprise/MI may downgrade per app; FULLSCAN stats on a
VLDB escalates). Per-app variance via `adba.app_action_override`. Conservative shipped defaults
(index rebuild = SERVICE_AFFECTING always, even ONLINE). The seed table maps the **ten action
codes that exist today** (`update_statistics`, `cycle_errorlog`, `index_rebuild`, `run_backup`,
`run_checkdb`, `retry_job`, `clear_single_plan`, `kill_blocker`, `grow_file`,
`repair_corruption`) to their target state — `update_statistics` classifies honestly as
PERFORMANCE_IMPACTING while the shipped template runs `WITH SAMPLE 100 PERCENT` — and flags
net-new codes (`backup_log`, `index_reorg`, `config_change`) as additions still to come,
not as existing (`CHANGE_MANAGEMENT.md` §2.2). Scheduling rule: approved + NON_IMPACTING ⇒
immediate; approved + SERVICE_AFFECTING ⇒ next open window of the owning app(s).

### 4. First-class native RFC (D9c)

New table `adba.change_request` — **extends, does not replace**, `incident`/`approval`. Lifecycle:
`draft → validating → validated | validation_waived → awaiting_approval → approved → scheduled →
implementing → implemented → verified/closed`, with exits `rejected | cancelled | failed |
rolled_back` and `unschedulable` as a flagged sub-state of `scheduled`. The existing
incident+approval+magic-link round-trip *is* the built-in change authority for
`awaiting_approval` (CAB-by-email; N-approver CAB is a config count, with each approval row
minted bound to a named approver — `adba.approval.approver_ref`, drawn from the application's
CAB member list; advancement requires N **distinct** bound approvers and the endpoint's
`'magic-link'` approver constant is retired — `CHANGE_MANAGEMENT.md` §4.2). SAFE_AUTO executions in a
managed posture auto-create a **standard-change** record born `implementing` (evidence without
ceremony) — giving auditors one table of ALL changes regardless of tier, and making
unauthorised-change count structurally zero. Emergency actions (e.g. `kill_blocker`) create a
**retrospective** emergency change record — locally during central outage, rolled up later.
ADR-006's verify loop is generalised into the PIR: re-sample the triggering signal, stamp
`pir_result` (`improved|no_change|regressed|not_measurable`); `regressed` raises a follow-up
finding proposing the captured rollback.

### 5. Non-prod validate-then-promote (D9b)

Per-action `validation_requirement`, evidence in new `adba.change_validation` (non-prod audit
ref, duration, before/after, blocking observed, log growth, and an **honest comparability
record**: size ratio, edition match, rowcount ratio). Orchestration reuses the approval-relay
pattern: a signed descriptor lands in the **non-prod instance's own**
`dbo.sqlwatch_meta_action_queue` via the external-runner seam (ADR-004/ADR-011); the non-prod
instance executes under its **own** guards/windows/audit; evidence rides the existing HMAC rollup
back. Zero new transports; linked-server ban intact. The runner is the trust boundary
(ADR-011): descriptors are HMAC-signed with the target instance's key and verified by the
runner before queue insert; central accepts validation evidence only from the RFC's designated
non-prod environment, echoing the descriptor nonce, while the RFC is still `validating` —
unsolicited evidence is discarded with a Warning (`CHANGE_MANAGEMENT.md` §5). Waivers on `required` demand a recorded
reason + identity (`validation_waived`); waiver rates surface in the quarterly attestation digest
so the waiver path cannot silently become a rubber stamp. Validation failure parks the RFC
(`validation_failed` flag, alert) — it never proceeds silently.

### 6. ITSM adapter seam — native-first, WEBHOOK-FIRST return path (D-7), one authority

Copy the notification-fabric pattern: `adba.change_connector` (SNOW|JSM|ADO; `field_map` /
`state_map` JSON as config data; `secret_ref` only — credentials live in the sender's local
store per ADR-010) plus a dedicated `adba.change_sync` spool (create → (webhook|poll) → close
lifecycle; deliberately NOT rows in `outbound_message`, whose fire-and-forget CHECK/semantics
don't fit). **Return path (D-7, webhook-first):** the
**primary** mechanism is an **HMAC-authenticated webhook receiver extending the existing
approval endpoint** (`Start-aDBAApprovalEndpoint` pattern, ADR-008) — the customer's ITSM
pushes decision/state transitions to a per-connector route, each call HMAC-verified
(per-connector key by `secret_ref`, timestamp/nonce replay protection) and processed through
the same state-map + decision seam as a poll result. **Polling is retained as a MANDATORY
fallback** — ServiceNow has no native webhooks (outbound REST is a customer-built,
unguaranteed configuration), so the poll loop stays on for every enabled connector as the
correctness backstop and reconciler; the webhook changes latency, never authority. On external
approval (learned via webhook or poll) the existing decision seam is called —
`usp_approval_decide` itself becomes change-aware and is the enforcement point (it never
re-enqueues directly for change-linked approvals; `usp_change_decide` is a convenience wrapper,
not the enforcement point) — reusing the proven flip-and-re-enqueue machinery.
Externally-approved decisions must store the raw external evidence (approval record id,
approver identity, raw state payload, delivery path webhook|poll) on the change record before
the decision seam is called, and connector governance columns are in `catalog_audit` scope
(`CHANGE_MANAGEMENT.md` §7). `change_authority` config (`native | external | dual_mirror`) is
**exclusive per application**, enforced at the decision proc, to prevent split-brain approvals.
The inbound webhook surface goes through ADR-010 threat-model
scope before it ships. Build order: ServiceNow (`sn_chg_rest`) → JSM (experimental API, wrapped
defensively) → ADO (tracking mirror only, never authority). Unconfigured connector ⇒ rows skip,
exactly like a channel with no secret.

### 7. Posture, not product forks + catalog governance

The `remediation_mode` ladder gains a fourth rung: `detect_only → approval → auto_within_windows
→ change_managed`. Three named posture presets (config bundles, not code): **Detect-only**, **DevOps** (`auto_within_windows`, notification-as-peer-review, optional health gate),
**ITIL** (`change_managed`: everything flows through `change_request`, standard changes only
after catalog attestation, optional ITSM mirror/authority). Governance of the standard-change
list itself: `action_catalog` edits to `tier`/`service_impact`/`enabled` route through a
meta-action `catalog_change` (APPROVAL tier) and append to new `adba.catalog_audit`; a quarterly
"re-attest your standard-change list" digest (includes waiver rates) provides the ITGC
re-attestation evidence. DORA/CAB metrics ship as **views over existing tables** (change volume by
type, change-fail rate, lead time, MTTR, unauthorised-change count) — no new collection.

### Sequencing

- **v1 (schema now — cheap now, migration pain later):** `change_request` + states,
  `service_impact`/`validation_requirement` columns, app registry tables, window scoping +
  blackouts, dispatch `window_id` fix, `catalog_audit` + meta-approval, `change_managed` rung,
  metric views.
- **v1.x (optional modules):** ITSM connectors (SNOW → JSM → ADO), registry importer,
  posture presets UX.
- **With the fleet work:** cross-instance non-prod validation (rides rollup/relay transports).

---

## Alternatives considered

1. **Extend `adba.incident` into the RFC** (add states/columns) — rejected. Incident is a clean
   2-state human-attention object referenced by approval/escalation; overloading it couples the
   paging path to a 12-state machine and breaks existing CHECK/consumers. A change can exist with
   no incident (standard changes) and an incident with no change. Keep both; link them.
2. **New per-app window table alongside `maintenance_window`** — rejected. Two window tables ⇒
   two evaluation paths, double the `ufn_window_is_open` surface, and seed/back-compat ambiguity.
   A nullable `application_id` + `window_type` on the existing table keeps one evaluator and makes
   today's rows the instance-wide default by construction.
3. **ITSM sync as a new channel in `adba.outbound_message`** (widen the CHECK) — rejected. The
   fabric is fire-and-forget with rendered-at-enqueue payloads; change sync is a long-lived
   create→poll→close conversation with external state. A dedicated `change_sync` spool keeps the
   fabric contract clean. (The *notification* of "RFC raised/approved" still uses the fabric.)
4. **Polling as the primary external-approval return path** — rejected in favour of an
   HMAC-authenticated webhook receiver that extends the existing approval endpoint, because
   decisions arrive faster. Polling stays as a MANDATORY fallback, since ServiceNow has no
   native webhooks and a customer-built push can be absent or broken. Also rejected: webhook-only
   (RFCs would stall invisibly), and any webhook path that bypasses the state map and the
   decision procedure.
5. **Linked servers / direct cross-instance execution for non-prod validation** — rejected;
   violates the ADR-003 linked-server ban and bypasses the target's local safety envelope. The
   relay descriptor into the target's own queue keeps every mutation under the target's own
   guards/windows/audit.
6. **A separate "aDBA Enterprise" fork for ITIL customers** — rejected. DORA evidence says both
   postures are legitimate; one engine + one schema + posture config serves both, and the
   detect-only mode remains the easy way to start.
7. **AI-assisted risk scoring for impact classification** — rejected for v1 (D3). Guard probes
   are deterministic, so what aDBA does is guard evaluation, and we do not call it risk scoring.

## Consequences

- **Positive:** one auditable change ledger for every mutation at every tier; per-app scheduling
  and blackout compliance; credible (not theatrical) non-prod validation with honest waivers; formal
  change control for organisations that need it, without making the product heavier for a solo
  DBA or a DevOps team; post-implementation review closes ITIL's loop.
- **Negative / accepted costs:** schema grows by ~8 tables; the dispatcher gains window-
  intersection logic; the sender gains a poll loop and the approval endpoint gains an
  HMAC-authenticated inbound webhook route (threat-modelled under ADR-010 before it
  ships); per-customer ITSM field/state mapping effort
  is unavoidable (mitigated: it's config, not code); external-runner blast radius grows for
  validation relay (mitigated: HMAC descriptors, target re-evaluates everything, action must
  exist in target's own catalog).
- **Risks tracked:** JSM API experimental; ServiceNow custom change models; poll-interval vs
  window-open latency (poll faster near open windows); waiver abuse (surfaced in attestation
  digest); multi-app empty window intersections (defer-deadline-escalate + loud console);
  emergency changes during central outage (local retrospective record + rollup, or the ledger
  has holes exactly when auditors care most).

## Decisions

The individual decisions, D-1 to D-10, are listed in `CHANGE_MANAGEMENT.md` §10, and the
return path from external tools is described in §6.3.
