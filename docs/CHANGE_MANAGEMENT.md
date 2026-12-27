# Change management design (companion to ADR-013)

This document describes how aDBA fits into organisations that run formal change control, from a
solo DBA to a full ITIL process.

## Implementation status

| Part | Status |
|---|---|
| Impact, validation and change classes on every shipped action (§2) | Shipped. Recorded in the audit trail for every dispatch |
| Application and environment registry, scoped windows, blackouts (§1, §3) | Shipped. Per-application action overrides (`adba.app_action_override`) are stored but not read yet |
| `adba.change_request` (§4) | Shipped, in every mode. One row for each change aDBA proposes or queues, and for each one a person requests in the app: who asked and why, risk, decision, result. States in use: `awaiting_approval`, `scheduled`, `implementing`, then `implemented`, `failed`, `rejected` or `cancelled` |
| `adba.catalog_audit` (§11) | Shipped. Every changed setting, window, route, action, check and accepted risk, with who changed it |
| `adba.change_validation` and the metric views (§5, §7) | Tables and views shipped. Nothing writes validations yet |
| `change_managed` mode, validation before approval and post-change review (§4, §5, §8) | Not yet available. Planned for v1.1 |
| Configuration keys starting `change_` (§8) | Present and marked "Reserved", with no effect yet, except `change_retention_days`: how long finished changes are kept (730 days). `change_request_always` is not needed, because rows are always written |
| ITSM connectors: ServiceNow, Jira Service Management, Azure DevOps (§6) | Not yet available. Planned for v1.2 |

SQL shown for unshipped parts is a design sketch in the repository's house style: explicit-OR
CHECKs so a repeat publish is a no-op, logical references instead of enforced foreign keys where
tSQLt.FakeTable would break, `modified_utc`/`modified_by` audit stamps, and unique names that
seeds can MERGE on. Where a shipped table differs from this text, the file under `sql/` is right.

---

## 0. Design invariants

1. **Zero behaviour change when nothing is configured.** No `adba.application` rows ⇒ every
   current flow runs exactly as today ("unmanaged" default). Existing `maintenance_window` rows
   become instance-wide windows by construction (`application_id IS NULL`). The precise
   compatibility rule — including the one existing gap this design documents rather than
   silently fixes — is stated in §2.3.
2. **Native RFC is first-class.** The product performs full change control with no external
   service: the magic-link email round-trip (ADR-008) is the built-in change authority.
   ITSM connectors are optional mirrors/authorities.
3. **Config-as-data, no secrets in DB** (ADR-010), deterministic (D3 — no AI in this path),
   every mutation reversible-where-possible and audited (ADR-005).
4. **Extend, don't replace**: `incident`, `approval`, `remediation_audit`, the dispatch/worker
   procs, and the notification fabric all keep their contracts; the change layer composes them.

---

## 1. App/environment registry (D9a)

### 1.1 `adba.application`

```sql
CREATE TABLE [adba].[application]
(
    [application_id]        INT             IDENTITY (1, 1) NOT NULL,
    [name]                  NVARCHAR (128)  NOT NULL,          -- unique, MERGE key for import
    [business_owner]        NVARCHAR (256)  NULL,              -- display/contact, not an auth principal
    -- Governance posture for THIS app's changes. 'none' = unmanaged (today's behaviour).
    [change_posture]        NVARCHAR (24)   NOT NULL CONSTRAINT [DF_adba_application_posture] DEFAULT (N'none'),
    -- Who decides this app's NORMAL changes. 'native' = magic-link; 'external' = ITSM connector
    -- decision of record; 'dual_mirror' = native decides, connector mirrors. EXCLUSIVE per app.
    [change_authority]      NVARCHAR (16)   NOT NULL CONSTRAINT [DF_adba_application_authority] DEFAULT (N'native'),
    -- Optional adba.change_connector.connector_code when authority is external/dual_mirror.
    [connector_code]        NVARCHAR (16)   NULL,
    -- Optional external CMDB CI/service id (e.g. ServiceNow cmdb_ci sys_id) for RFC correlation.
    [external_service_ref]  NVARCHAR (128)  NULL,
    -- Optional notification route override: RFCs for this app notify this route name instead of
    -- the tier-default route (adba.notification_route).
    [route_override]        NVARCHAR (128)  NULL,
    -- How many distinct approvers a NORMAL change needs (CAB-by-email). Default 1 = today's flow.
    [approvals_required]    TINYINT         NOT NULL CONSTRAINT [DF_adba_application_approvals] DEFAULT ((1)),
    [enabled]               BIT             NOT NULL CONSTRAINT [DF_adba_application_enabled] DEFAULT ((1)),
    [modified_utc]          DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_application_modified_utc] DEFAULT (SYSUTCDATETIME()),
    [modified_by]           SYSNAME         NOT NULL CONSTRAINT [DF_adba_application_modified_by]  DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_application] PRIMARY KEY CLUSTERED ([application_id] ASC),
    CONSTRAINT [CK_adba_application_posture]
        CHECK ([change_posture]=N'none' OR [change_posture]=N'devops_lightweight' OR [change_posture]=N'itil_normal'),
    CONSTRAINT [CK_adba_application_authority]
        CHECK ([change_authority]=N'dual_mirror' OR [change_authority]=N'external' OR [change_authority]=N'native'),
    CONSTRAINT [CK_adba_application_approvals]
        CHECK ([approvals_required] >= 1)
);
CREATE UNIQUE NONCLUSTERED INDEX [UX_adba_application_name] ON [adba].[application] ([name] ASC);
```

### 1.2 `adba.app_environment`

One row per application × environment × database. This is the D9(a) mapping and the
prerequisite for validation targeting and per-app windows.

```sql
CREATE TABLE [adba].[app_environment]
(
    [app_env_id]            INT             IDENTITY (1, 1) NOT NULL,
    [application_id]        INT             NOT NULL,          -- logical ref -> adba.application
    [env_type]              NVARCHAR (16)   NOT NULL,          -- prod|preprod|uat|test|dev
    [sql_instance]          VARCHAR  (32)   NOT NULL,          -- matches remediation_audit.sql_instance convention
    [database_name]         SYSNAME         NOT NULL,
    -- This env is the designated validation target for changes aimed at the env it validates.
    [is_validation_target]  BIT             NOT NULL CONSTRAINT [DF_adba_app_environment_valtarget] DEFAULT ((0)),
    -- Self-link: WHICH prod app_env this non-prod env validates (NULL for prod rows).
    [validates_app_env_id]  INT             NULL,
    -- Comparability metadata, refreshed by collection or the importer; disclosed on evidence.
    [comparability]         NVARCHAR (MAX)  NULL,              -- JSON: {size_gb, edition, rowcount_ratio, last_refreshed_utc}
    [enabled]               BIT             NOT NULL CONSTRAINT [DF_adba_app_environment_enabled] DEFAULT ((1)),
    [modified_utc]          DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_app_environment_modified_utc] DEFAULT (SYSUTCDATETIME()),
    [modified_by]           SYSNAME         NOT NULL CONSTRAINT [DF_adba_app_environment_modified_by]  DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_app_environment] PRIMARY KEY CLUSTERED ([app_env_id] ASC),
    CONSTRAINT [CK_adba_app_environment_env]
        CHECK ([env_type]=N'dev' OR [env_type]=N'test' OR [env_type]=N'uat'
            OR [env_type]=N'preprod' OR [env_type]=N'prod')
);
CREATE UNIQUE NONCLUSTERED INDEX [UX_adba_app_environment_map]
    ON [adba].[app_environment] ([application_id], [env_type], [sql_instance], [database_name]);
CREATE NONCLUSTERED INDEX [IX_adba_app_environment_lookup]
    ON [adba].[app_environment] ([sql_instance], [database_name]) INCLUDE ([application_id], [env_type]);
```

Resolution rule at dispatch: `(sql_instance, database_name)` → 0..N `application_id`s.
0 = unmanaged (today's path). N>1 = multi-app database (window intersection, §3.3).

### 1.3 `adba.app_action_override`

Per-app variance of impact/tier — e.g. app X tested ONLINE rebuilds on Enterprise and downgrades
them to PERFORMANCE-tolerable; app Y forbids auto anything.

```sql
CREATE TABLE [adba].[app_action_override]
(
    [application_id]   INT            NOT NULL,   -- logical ref
    [action_code]      NVARCHAR (64)  NOT NULL,   -- logical ref -> action_catalog
    [service_impact]   NVARCHAR (20)  NULL,       -- overrides catalog default when NOT NULL
    [tier_override]    NVARCHAR (16)  NULL,       -- SAFE_AUTO|APPROVAL (only ESCALATION to APPROVAL honoured in v1)
    [validation_override] NVARCHAR (16) NULL,     -- required|advisory|not_applicable
    [modified_utc]     DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_app_action_override_modutc] DEFAULT (SYSUTCDATETIME()),
    [modified_by]      SYSNAME        NOT NULL CONSTRAINT [DF_adba_app_action_override_modby]  DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_app_action_override] PRIMARY KEY CLUSTERED ([application_id], [action_code]),
    CONSTRAINT [CK_adba_app_action_override_impact]
        CHECK ([service_impact] IS NULL OR [service_impact]=N'NON_IMPACTING'
            OR [service_impact]=N'PERFORMANCE_IMPACTING' OR [service_impact]=N'SERVICE_AFFECTING'),
    CONSTRAINT [CK_adba_app_action_override_tier]
        CHECK ([tier_override] IS NULL OR [tier_override]=N'APPROVAL' OR [tier_override]=N'SAFE_AUTO')
);
```

### 1.4 Import surface (CMDB, spreadsheets)

`adba.usp_import_app_registry @payload NVARCHAR(MAX)` — documented JSON shape, idempotent MERGE
on `application.name` + the env map key (same pattern as the seeds). A PowerShell wrapper in the
sender toolkit can pull ServiceNow `cmdb_ci_service`/CSDM or a CSV. **Never** a live CMDB
dependency; import is operator-initiated or scheduled, and the registry is authoritative locally.
Console/docs must show unmapped databases as "unmanaged — instance defaults apply" so D9(a) is
visibly delivered or visibly degraded, never silently claimed.

Registry mutations (`application`, `app_environment`, `app_action_override` inserts/updates/deletes
of governance-relevant columns) are detective-audited: the quarterly attestation digest includes a
registry delta section (apps added/removed/re-postured, environments unmapped), and unmapping a
database that has open `change_request` rows raises a Warning at the next sweep. Write access to
the registry tables is documented as restricted to the `adba_admin` role in the ADR-010
least-privilege matrix.

---

## 2. Impact classification (D9d)

### 2.1 `adba.action_catalog` — new columns

```sql
ALTER TABLE [adba].[action_catalog] ADD
    -- Default service impact of this change model. CONDITIONAL = resolved by guard probe at
    -- dispatch (edition/size/mode dependent). Three-level model:
    --   NON_IMPACTING          -> run immediately once authorised
    --   PERFORMANCE_IMPACTING  -> off-peak or any open maintenance window
    --   SERVICE_AFFECTING      -> app-scoped maintenance window ONLY
    [service_impact]         NVARCHAR (24) NOT NULL
        CONSTRAINT [DF_adba_action_catalog_impact] DEFAULT (N'SERVICE_AFFECTING'),  -- conservative default
    -- Non-prod validation requirement for this change model (D9b):
    --   required | advisory | not_applicable  (subject exists only in prod -> not_applicable)
    [validation_requirement] NVARCHAR (16) NOT NULL
        CONSTRAINT [DF_adba_action_catalog_valreq] DEFAULT (N'advisory'),
    -- ITIL change class this model maps to: standard (pre-authorised) | normal | emergency.
    -- Derivable from tier for most rows but explicit for emergency-shaped actions (kill_blocker).
    [change_class]           NVARCHAR (16) NOT NULL
        CONSTRAINT [DF_adba_action_catalog_chgclass] DEFAULT (N'normal');

ALTER TABLE [adba].[action_catalog] ADD CONSTRAINT [CK_adba_action_catalog_impact]
    CHECK ([service_impact]=N'CONDITIONAL' OR [service_impact]=N'SERVICE_AFFECTING'
        OR [service_impact]=N'PERFORMANCE_IMPACTING' OR [service_impact]=N'NON_IMPACTING');
ALTER TABLE [adba].[action_catalog] ADD CONSTRAINT [CK_adba_action_catalog_valreq]
    CHECK ([validation_requirement]=N'not_applicable' OR [validation_requirement]=N'advisory'
        OR [validation_requirement]=N'required');
ALTER TABLE [adba].[action_catalog] ADD CONSTRAINT [CK_adba_action_catalog_chgclass]
    CHECK ([change_class]=N'emergency' OR [change_class]=N'normal' OR [change_class]=N'standard');
```

### 2.2 Seed defaults — target catalog state (existing codes mapped, new codes to be added)

Two parts: (a) impact mappings for the **ten action codes that exist in
`Seed.RemediationEngine.sql` today**, and (b) net-new codes this design introduces, which do
**not** exist yet and are still to come.

**(a) Existing codes (shipped today):**

| action | service_impact | validation | change_class | rationale |
|---|---|---|---|---|
| `update_statistics` | PERFORMANCE_IMPACTING | advisory | standard | the shipped template runs `WITH SAMPLE 100 PERCENT`, so it cannot honestly seed as NON_IMPACTING; stays PERFORMANCE_IMPACTING until CM-2 parameterises the sample rate down, after which a guard may downgrade sampled runs to NON_IMPACTING (escalating back on FULLSCAN or table > size threshold) |
| `clear_single_plan` | NON_IMPACTING | not_applicable | standard | plan cache row only |
| `cycle_errorlog` | NON_IMPACTING | not_applicable | standard | |
| `retry_job` | NON_IMPACTING | not_applicable | standard | inherits the job's own impact; operator-overridable |
| `grow_file` | CONDITIONAL (data file + IFI = NON_IMPACTING; log file / large increment = PERFORMANCE_IMPACTING via guard) | not_applicable | standard | one code, guard-resolved; log zero-init stalls |
| `run_backup` | PERFORMANCE_IMPACTING | not_applicable | standard | IO-degrading, non-blocking |
| `run_checkdb` | PERFORMANCE_IMPACTING (guard-escalates to SERVICE_AFFECTING on VLDB / full options) | advisory | standard | |
| `index_rebuild` | **SERVICE_AFFECTING — always, even ONLINE** | **required** | normal | SCH-M tail; documented online-runs-offline bug on rowstore clustered; Standard edition has no ONLINE. Per-app downgrade allowed via override after the customer's own testing |
| `kill_blocker` | SERVICE_AFFECTING | not_applicable | **emergency** | always service-affecting for the killed session's app even though it restores service for victims; guard-governed, **never window-governed** — waiting for a window defeats its purpose |
| `repair_corruption` | SERVICE_AFFECTING | not_applicable | emergency | human always (canon) |

**(b) New codes (not in the product yet):**

| action | service_impact | validation | change_class | rationale |
|---|---|---|---|---|
| `backup_log` | NON_IMPACTING | not_applicable | standard | near-free |
| `index_reorg` | PERFORMANCE_IMPACTING | advisory | standard | online, interruptible |
| `config_change` | CONDITIONAL (per config key: online-but-plan-flushing = PERFORMANCE_IMPACTING; restart-required = SERVICE_AFFECTING) | required | normal | |

`CONDITIONAL` resolution is a **guard probe** (deterministic, D3): existing `guard_set` machinery
gains probe guards like `probe_online_rebuild_capable` (edition/SKU), `probe_table_size_class`,
`probe_config_key_class`. The resolved impact is stamped on the change record (§4) and in
`guard_results` — auditors see *why* it classified as it did.

**Precedence:** `change_class` escalation wins. A guard probe that resolves an action to `normal`
at dispatch forces the APPROVAL/RFC path for that execution regardless of catalog `tier`, exactly
like a guard failure downgrade today; `standard` records are only ever born from executions that
ran the SAFE_AUTO path end-to-end.

### 2.3 Scheduling rule (the D9d core)

```
resolved_impact = override(app, action) ?? guard-resolved(catalog.service_impact)

authorised change:
  NON_IMPACTING          -> execute now (enqueue ADBA_REMEDIATE immediately)
  PERFORMANCE_IMPACTING  -> next open window of ANY applicable scope (app window if mapped,
                            else instance window); requires_window semantics preserved
  SERVICE_AFFECTING      -> next open MAINTENANCE window of the OWNING APP(S) (intersection
                            if multi-app), never inside a blackout; unmapped DB -> instance window
  emergency class        -> guards only, never windows; retrospective change record
```

**Compatibility rule:** on an unmanaged target (zero `adba.application` rows mapping the
database) the impact-class scheduler is **INACTIVE** — dispatch and approved-execution behave
exactly as today: `requires_window` remains the only window gate. It applies to
SAFE_AUTO fixes at dispatch and to approved fixes when the worker picks them up. `resolved_impact` is still
computed and stamped for audit, but it drives scheduling only when the database is app-mapped or
`remediation_mode = change_managed`.

---

## 3. Windows: per-app scope, blackouts, one-offs (D9d)

### 3.1 `adba.maintenance_window` — new columns (existing rows unchanged)

```sql
ALTER TABLE [adba].[maintenance_window] ADD
    -- NULL = instance-wide (today's semantics, and what every existing row becomes).
    [application_id]    INT           NULL,
    -- 'maintenance' = changes MAY run inside; 'blackout' = changes MUST NOT run inside
    -- (freeze). Blackout beats maintenance at any scope; app blackout beats instance window.
    [window_type]       NVARCHAR (16) NOT NULL
        CONSTRAINT [DF_adba_maintenance_window_type] DEFAULT (N'maintenance'),
    -- One-off / bounded windows: row is only considered when today's date is inside the range.
    -- Both NULL = perpetual weekly recurrence (today's behaviour). For a single dated freeze
    -- (year-end), set days_of_week=127 and the date range.
    [active_from_date]  DATE          NULL,
    [active_to_date]    DATE          NULL;

ALTER TABLE [adba].[maintenance_window] ADD CONSTRAINT [CK_adba_maintenance_window_type]
    CHECK ([window_type]=N'blackout' OR [window_type]=N'maintenance');
```

Timezone stays server-local-evaluated (documented); a per-app window authored for a multi-TZ
fleet must state its evaluation instance explicitly in docs — no implicit conversion (unchanged
from today, but now called out because per-app windows make it more likely to surprise).

### 3.2 Function/dispatch contract change (fixes the latent audit bug)

`adba.ufn_window_is_open(@at_local)` currently returns `is_open` only, and
`usp_remediation_dispatch` then records `SELECT TOP(1) window_id … ORDER BY window_id` — the
first *enabled* window, not the *matching* one. New contract:

```sql
-- adba.ufn_window_resolve(@at_local DATETIME2, @application_id INT NULL, @scope NVARCHAR(24))
-- returns TABLE (is_open BIT, matched_window_id INT NULL, blackout_window_id INT NULL,
--                next_open_utc DATETIME2 NULL)
-- Rules: (1) any matching enabled blackout row (app-scoped or instance-wide) => is_open = 0,
--        blackout_window_id set. (2) else is_open = 1 iff a maintenance row matches at the
--        requested scope (app first, fall back to instance when @application_id has no windows).
--        (3) matched_window_id is THE row that matched — this is what dispatch/audit records.
--        (4) next_open_utc supports scheduled_for computation (§4) and 'unschedulable' detection.
```

`usp_remediation_dispatch` records `matched_window_id`; the existing `TOP(1)` block is deleted.
This must land with the window-scoping change — extending windows without it turns the quirk
into a compliance mis-audit.

### 3.3 Multi-app intersection + unschedulable changes

A database mapped to N applications: a SERVICE_AFFECTING change must fall inside the
intersection of all N apps' open maintenance windows and outside every blackout. Empty
intersection before the action's deadline ⇒ reuse ADR-005 defer-not-skip + deadline-escalate:
the change record flags `unschedulable = 1`, an escalation notification fires, and the console
surfaces it loudly. Never silently defer forever.

---

## 4. The RFC: `adba.change_request` (D9c)

Extends — does not replace — `incident`/`approval`. One row per change, at every tier, in any
managed posture. In `remediation_mode = change_managed`, **every** mutation gets a row (standard
changes get a lightweight auto-closed one); in lower modes rows are created only for APPROVAL
flows if `change_request_always` config is on (default off ⇒ zero change for existing installs).

```sql
CREATE TABLE [adba].[change_request]
(
    [change_id]             BIGINT          IDENTITY (1, 1) NOT NULL,
    [sql_instance]          VARCHAR  (32)   NOT NULL,
    [application_id]        INT             NULL,             -- NULL = unmanaged/instance-scope
    [action_code]           NVARCHAR (64)   NOT NULL,         -- logical ref -> action_catalog
    [tier]                  NVARCHAR (16)   NOT NULL,         -- SAFE_AUTO|APPROVAL (effective tier at dispatch)
    [change_class]          NVARCHAR (16)   NOT NULL,         -- standard|normal|emergency (resolved)
    [resolved_impact]       NVARCHAR (24)   NOT NULL,         -- NON_IMPACTING|PERFORMANCE_IMPACTING|SERVICE_AFFECTING (post guard-probe)
    [state]                 NVARCHAR (24)   NOT NULL CONSTRAINT [DF_adba_change_request_state] DEFAULT (N'draft'),
    [trigger_ref]           NVARCHAR (256)  NULL,             -- same convention as remediation_audit.trigger_ref
    [target_ref]            NVARCHAR (512)  NULL,             -- db/object the change targets (display + reconciliation)
    [params]                NVARCHAR (MAX)  NULL,             -- the SAME typed $.params JSON the queue descriptor carries
    [risk_summary]          NVARCHAR (MAX)  NULL,             -- deterministic: guard set + impact + reversibility rendered as text
    [rollback_plan]         NVARCHAR (1000) NULL,             -- from action_catalog.rollback_capture at creation time
    -- validation (D9b)
    [validation_state]      NVARCHAR (24)   NULL,             -- NULL|pending|passed|failed|waived
    [validation_waiver_reason] NVARCHAR (1000) NULL,
    [validation_waived_by]  SYSNAME         NULL,
    -- links (all logical refs, house style)
    [incident_id]           BIGINT          NULL,             -- when a normal-change incident was opened
    [approval_id]           BIGINT          NULL,             -- native decision of record (adba.approval)
    [implementation_audit_id] BIGINT        NULL,             -- prod remediation_audit row
    -- scheduling (D9d)
    [scheduled_window_id]   INT             NULL,             -- matched window (post §3.2 fix)
    [scheduled_for_utc]     DATETIME2 (3)   NULL,             -- computed next-open instant
    [unschedulable]         BIT             NOT NULL CONSTRAINT [DF_adba_change_request_unsched] DEFAULT ((0)),
    -- PIR (generalised ADR-006 verify loop)
    [pir_result]            NVARCHAR (16)   NULL,             -- improved|no_change|regressed|not_measurable
    [pir_utc]               DATETIME2 (3)   NULL,
    -- external mirror (ITSM)
    [external_system]       NVARCHAR (16)   NULL,             -- SNOW|JSM|ADO
    [external_ref]          NVARCHAR (128)  NULL,             -- sys_id / issue key / work item id
    [external_state]        NVARCHAR (64)   NULL,             -- raw external state, mapped via state_map
    [requested_utc]         DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_change_request_requested] DEFAULT (SYSUTCDATETIME()),
    [closed_utc]            DATETIME2 (3)   NULL,
    [closed_outcome]        NVARCHAR (16)   NULL,             -- implemented|rejected|cancelled|failed|rolled_back
    CONSTRAINT [PK_adba_change_request] PRIMARY KEY CLUSTERED ([change_id] ASC),
    CONSTRAINT [CK_adba_change_request_state] CHECK (
        [state]=N'closed' OR [state]=N'rolled_back' OR [state]=N'failed' OR [state]=N'cancelled'
     OR [state]=N'rejected' OR [state]=N'verified' OR [state]=N'implemented' OR [state]=N'implementing'
     OR [state]=N'scheduled' OR [state]=N'approved' OR [state]=N'awaiting_approval'
     OR [state]=N'validation_waived' OR [state]=N'validated' OR [state]=N'validating' OR [state]=N'draft'),
    CONSTRAINT [CK_adba_change_request_class]
        CHECK ([change_class]=N'emergency' OR [change_class]=N'normal' OR [change_class]=N'standard')
);
CREATE NONCLUSTERED INDEX [IX_adba_change_request_open]
    ON [adba].[change_request] ([sql_instance], [state]) INCLUDE ([action_code], [scheduled_for_utc], [application_id]);
CREATE NONCLUSTERED INDEX [IX_adba_change_request_external]
    ON [adba].[change_request] ([external_system], [external_ref]) WHERE [external_ref] IS NOT NULL;
```

Validation evidence lives in its own table (an RFC may have several validation runs):

```sql
CREATE TABLE [adba].[change_validation]
(
    [validation_id]      BIGINT         IDENTITY (1, 1) NOT NULL,
    [change_id]          BIGINT         NOT NULL,      -- logical ref
    [nonprod_app_env_id] INT            NOT NULL,      -- where it ran
    [nonprod_audit_ref]  NVARCHAR (128) NULL,          -- instance:audit_id on the NON-PROD instance (rolled up)
    [outcome]            NVARCHAR (16)  NOT NULL,      -- success|failed|blocked
    [duration_ms]        BIGINT         NULL,
    [evidence]           NVARCHAR (MAX) NULL,          -- JSON: before/after, blocking observed, log growth
    [comparability]      NVARCHAR (MAX) NULL,          -- JSON copied from app_environment at run time:
                                                        -- {size_ratio, edition_match, rowcount_ratio} — HONESTY REQUIRED
    [executed_utc]       DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_change_validation_utc] DEFAULT (SYSUTCDATETIME()),
    CONSTRAINT [PK_adba_change_validation] PRIMARY KEY CLUSTERED ([validation_id] ASC)
);
```

`adba.remediation_audit` gains one nullable column (append-only contract intact — INSERT-time
only): `[change_id] BIGINT NULL` — the reconciliation key auditors use (every executed audit row
in a managed posture points at exactly one change record; a row with NULL change_id in
`change_managed` mode is, by definition, an unauthorised change — the detective control, and it
should be structurally zero).

### 4.1 State machine

```mermaid
stateDiagram-v2
    [*] --> draft : finding dispatched (managed posture)
    draft --> validating : validation_requirement = required/advisory\nAND validation target exists
    draft --> validation_waived : required but no comparable env\n(reason + identity recorded)
    draft --> awaiting_approval : not_applicable / advisory skipped
    validating --> validated : non-prod run success\n(evidence attached)
    validating --> draft : validation FAILED -> RFC parked\n(validation_state=failed, alert, human decides)
    validated --> awaiting_approval
    validation_waived --> awaiting_approval
    awaiting_approval --> approved : change authority decides\n(native magic-link N-of-M, or external poll)
    awaiting_approval --> rejected : denied / approval expired (TTL)
    approved --> implementing : resolved_impact = NON_IMPACTING\n(immediate)
    approved --> scheduled : SERVICE_AFFECTING / PERFORMANCE_IMPACTING\n(scheduled_for = next open window)
    scheduled --> implementing : window open + worker picks up
    scheduled --> scheduled : window missed -> reschedule\n(unschedulable flag + escalate past deadline)
    implementing --> implemented : audit outcome = success
    implementing --> failed : audit outcome = failed\n(rollback proposal if reversible)
    implemented --> verified : PIR re-sample improved/no_change
    implemented --> closed : pir = not_measurable
    verified --> closed
    implemented --> rolled_back : PIR = regressed -> follow-up finding\nproposes captured rollback (own RFC)
    rejected --> [*]
    failed --> [*]
    rolled_back --> [*]
    closed --> [*]
    note right of draft
        STANDARD changes (SAFE_AUTO, pre-authorised
        catalog) are born directly in `implementing`
        — evidence without ceremony.
        EMERGENCY changes (kill_blocker) are born
        in `implemented` RETROSPECTIVELY, PIR mandatory.
    end note
    draft --> cancelled
    awaiting_approval --> cancelled
    scheduled --> cancelled
```

Shortcut paths (deliberate, auditable):

- **standard** (`SAFE_AUTO`, managed posture): created in `implementing` with
  `approval_id = NULL`, pre-authorisation evidenced by `adba.catalog_audit` (§7). One INSERT +
  one UPDATE per execution — near-zero runtime cost.
- **emergency** (`kill_blocker`, corruption): created retrospectively in `implemented`
  immediately after the guarded action runs; PIR mandatory; during central outage created
  locally and rolled up later (no audit holes during incidents).
- **unmanaged** (no application row, `change_request_always = 0`): no row at all — exactly
  today's flows.

### 4.2 Approval reuse (native authority)

`awaiting_approval` uses the existing machinery unchanged: incident opened, `adba.approval` row
minted, magic-link email with the evidence pack (now including validation evidence + planned
window + rollback plan). `application.approvals_required > 1` ⇒ N approval rows, all must flip
(CAB-by-email). `usp_approval_decide` itself becomes change-aware: before re-enqueueing, it
checks whether the approval row is linked to a `change_request`; if so it records the decision
and delegates state advance to the change engine — it never re-enqueues directly for
change-linked approvals, so a partial CAB or a non-authoritative decision cannot execute
regardless of which entry point was called. `usp_change_decide` is a convenience wrapper, not
the enforcement point; when the Nth approval lands the change engine advances
`change_request.state` and computes `scheduled_for_utc`/enqueues per §2.3. Decision proc
**rejects decisions from the non-authoritative path** when `change_authority = external`
(split-brain prevention: the magic-link renders view/ack-only in that mode).

**Approver identity binding:** each of the N approval rows is minted **bound** to a named
approver: `adba.approval` gains `approver_ref` (email/UPN, set at mint from the application's
CAB member list — a new `application.cab_members` JSON or per-app route list); the sender
addresses each magic-link only to its bound approver; the endpoint passes the token's bound
identity as `@approver` (the `'magic-link'` constant is retired); `usp_change_decide` advances
only when N rows are approved by N **distinct** `approver_ref` values. `approvals_required > 1`
is invalid config, and refused at dispatch, for an application with fewer than N distinct CAB
members.

---

## 5. Non-prod validate-then-promote (D9b)

Least-new-machinery orchestration, riding transports that already exist (ADR-003 rollup push,
ADR-004/ADR-011 external runner). Linked servers stay banned.

1. RFC enters `validating`. Central (or the origin instance in standalone mode) emits a signed
   **validation descriptor**: `{change_id, action_code, $.params retargeted to the validation
   env's database, nonce, HMAC}`.
2. The **external runner** (which already holds SQL connectivity + local secrets for its
   instances) inserts it into the NON-PROD instance's own `dbo.sqlwatch_meta_action_queue` as
   `ADBA_REMEDIATE`. Constraints: descriptor HMAC-verified; `action_code` must exist ENABLED in
   the **target's own** catalog; the target's **own** guards and windows re-evaluate — never
   trust the descriptor's safety claims.
3. Non-prod dispatcher/worker executes under its own envelope, writes its own
   `remediation_audit` row (before/after, duration, errors).
4. Evidence rides the existing HMAC rollup push to central; central writes
   `adba.change_validation` (attaching the comparability record from `app_environment`) and
   advances the RFC to `validated` → `awaiting_approval`. The approval notification carries the
   evidence. If the comparability record is NULL or `last_refreshed_utc` is older than 30 days,
   the evidence and the approval notification render "COMPARABILITY UNKNOWN/STALE — treat this
   validation as anecdotal" in place of the ratios; unknown-comparability counts appear
   alongside waiver rates in the attestation digest (§7).
5. **Trust boundary and evidence binding:** the descriptor is HMAC-signed by central using the
   TARGET instance's `hmac_key_id` key from the runner's local store; the runner verifies before
   inserting into the target queue (the target DB cannot verify — the runner is the trust
   boundary, per ADR-011's external-runner threat model). On return, central accepts validation
   evidence only when (a) the pushing instance's registered identity matches the instance of the
   RFC's designated `nonprod_app_env_id`, (b) the evidence echoes the descriptor nonce, and
   (c) the RFC is still in `validating`. Non-matching evidence is discarded and raises a Warning
   ("unsolicited validation evidence"). A non-prod instance can therefore lie only about its
   OWN designated validation runs, and only into a human-gated approval — never into prod
   execution.
6. **Failure semantics:** non-prod outcome `failed|blocked` ⇒ RFC parked (`validation_state =
   failed`, state back to `draft`), Warning-tier notification; a human either fixes and re-runs
   validation or waives with reason. Never silently promoted.
7. **Waivers:** allowed on `required` only with `validation_waiver_reason` + identity; the RFC
   state is `validation_waived` (distinct, visible, auditable). Waiver rates appear in the
   quarterly attestation digest (§7) — the anti-rubber-stamp control.
8. **Standalone fallback:** no fleet, no runner ⇒ operator-run script (shipped in the toolkit)
   executes the same descriptor against the non-prod instance and pastes the evidence ref; same
   tables, manual transport.

Structurally un-validatable actions (`kill_blocker`, `grow_file`, `retry_job`,
`cycle_errorlog`, routine backup execution) are `not_applicable` — the honest position; a
meaningless dev-run presented as evidence is worse than none.

---

## 6. ITSM adapter seam (optional, native-first)

### 6.1 `adba.change_connector` (config-as-data; secrets by reference only, ADR-010)

```sql
CREATE TABLE [adba].[change_connector]
(
    [connector_code]   NVARCHAR (16)  NOT NULL,   -- 'SNOW' | 'JSM' | 'ADO'
    [enabled]          BIT            NOT NULL CONSTRAINT [DF_adba_change_connector_enabled] DEFAULT ((0)),
    [base_url]         NVARCHAR (400) NOT NULL,
    [secret_ref]       NVARCHAR (128) NOT NULL,   -- key NAME in the sender/runner local store (mirrors instance.hmac_key_id pattern)
    [field_map]        NVARCHAR (MAX) NOT NULL,   -- JSON: aDBA field -> external field (per customer)
    [state_map]        NVARCHAR (MAX) NOT NULL,   -- JSON: external state/approval value -> pending|approved|rejected|cancelled
    [poll_seconds]     INT            NOT NULL CONSTRAINT [DF_adba_change_connector_poll] DEFAULT ((300)),
    -- Poll faster while a mirrored RFC's planned window is open/imminent (latency vs window-miss).
    [poll_seconds_hot] INT            NOT NULL CONSTRAINT [DF_adba_change_connector_pollhot] DEFAULT ((60)),
    [modified_utc]     DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_change_connector_modutc] DEFAULT (SYSUTCDATETIME()),
    [modified_by]      SYSNAME        NOT NULL CONSTRAINT [DF_adba_change_connector_modby]  DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_change_connector] PRIMARY KEY CLUSTERED ([connector_code] ASC),
    CONSTRAINT [CK_adba_change_connector_code]
        CHECK ([connector_code]=N'ADO' OR [connector_code]=N'JSM' OR [connector_code]=N'SNOW')
);
```

### 6.2 `adba.change_sync` spool (deliberately NOT `outbound_message`)

The fabric is fire-and-forget with payloads rendered at enqueue; change sync is a long-lived
create → (webhook | poll) → close conversation. Dedicated spool, same dumb-sender discipline:

```sql
CREATE TABLE [adba].[change_sync]
(
    [sync_id]         BIGINT         IDENTITY (1, 1) NOT NULL,
    [change_id]       BIGINT         NOT NULL,       -- logical ref
    [connector_code]  NVARCHAR (16)  NOT NULL,
    [op]              NVARCHAR (16)  NOT NULL,       -- create|update|poll|close
    [payload]         NVARCHAR (MAX) NULL,           -- rendered request body (field_map applied at enqueue)
    [exec_status]     NVARCHAR (16)  NOT NULL CONSTRAINT [DF_adba_change_sync_status] DEFAULT (N'pending'),
    [external_ref]    NVARCHAR (128) NULL,           -- written back on create
    [retry_count]     INT            NOT NULL CONSTRAINT [DF_adba_change_sync_retry] DEFAULT ((0)),
    [last_error]      NVARCHAR (MAX) NULL,
    [enqueued_utc]    DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_change_sync_enq] DEFAULT (SYSUTCDATETIME()),
    [completed_utc]   DATETIME2 (3)  NULL,
    CONSTRAINT [PK_adba_change_sync] PRIMARY KEY CLUSTERED ([sync_id] ASC),
    CONSTRAINT [CK_adba_change_sync_op]
        CHECK ([op]=N'close' OR [op]=N'poll' OR [op]=N'update' OR [op]=N'create'),
    CONSTRAINT [CK_adba_change_sync_status]
        CHECK ([exec_status]=N'skipped' OR [exec_status]=N'failed' OR [exec_status]=N'done'
            OR [exec_status]=N'sending' OR [exec_status]=N'pending')
);
```

### 6.3 Return path — webhook-first (D-7), polling as a mandatory fallback

The primary return path is an HMAC-authenticated webhook receiver, so decisions arrive quickly.
Polling is a mandatory fallback, not an optional one, because ServiceNow's outbound REST is
configured by each customer and cannot be relied on.

- **Create (outbound):** drain `change_sync` pending rows → `POST` (SNOW
  `sn_chg_rest /change/normal` or `/change/standard/{templateSysId}`; JSM
  `/rest/servicedeskapi/request`; ADO `_apis/wit/workitems/$Type`) with
  `correlation_id = change_id` → write back `external_ref`. Idempotent on retry (query by
  correlation_id before re-creating — the classic duplicate-ticket connector failure).
- **PRIMARY — webhook receiver:** the existing approval endpoint
  (`Start-aDBAApprovalEndpoint.ps1` pattern, ADR-008) is **extended** with a connector route
  (e.g. `/itsm/{connector_code}`). The customer configures their ITSM to push state transitions
  outbound to it (ServiceNow Business Rule / outbound REST message; JSM webhook; ADO Service
  Hook). Every inbound call must pass **HMAC authentication** (per-connector shared key held by
  `secret_ref` in the endpoint's local store — never the DB, ADR-010), plus timestamp/nonce
  replay protection; unauthenticated or replayed calls are dropped and counted (repeated
  failures raise the degraded-connector Warning). A verified webhook is processed through the
  **same** state-map + decision seam as a poll result: map via `state_map`, stamp
  `change_request.external_state`, and on a decisive state call the decision seam. The webhook
  changes *latency*, never *authority* or *validation* — nothing is trusted merely because it
  arrived on the wire.
- **MANDATORY FALLBACK — polling:** the `change_sync` poll loop stays on for every enabled
  connector, per `poll_seconds` (or `poll_seconds_hot` when the RFC's planned window is open or
  < 1h away). Rationale: ServiceNow has no native webhooks — the outbound push is a
  customer-built configuration that can be absent, broken, or silently disabled; JSM's APIs are
  experimental. Polling is the only path aDBA can guarantee unilaterally, so it is the
  correctness backstop and the reconciler (a webhook that never arrives delays a decision by at
  most one poll interval; a webhook that did arrive makes the next poll a cheap confirm no-op —
  processing is idempotent on `(change_id, external_state)`).
- **Decision:** when authority = `external` and mapped state = `approved` — whether learned via
  webhook or poll — the receiver/runner calls the decision seam (`usp_change_decide` —
  enforcement itself lives in the change-aware `usp_approval_decide`, §4.2; external approver
  identity + `external_ref` + delivery path (webhook|poll) recorded as the audit actor/evidence)
  — the same flip-and-re-enqueue machinery the magic-link uses. **aDBA never implements before
  the external state says approved.** `rejected|cancelled` maps likewise.
- **Close (outbound, unchanged):** on `implemented/failed/closed`, `PATCH` the external record
  with outcome, `audit_id`, actual start/end, after-snapshot summary.
- **Degraded-auth alarm:** HTTP 401/403 from a connector (poll direction) or a sustained run of
  HMAC-failing inbound calls (webhook direction) raises a distinct Warning ("connector degraded
  — RFCs stalling") instead of silent retry. Worst failure mode for a compliance feature is
  invisible stalling.
- **Authority exclusivity:** exactly one decision source per
  application (`native XOR external`; `dual_mirror` = native decides, external mirrors).
  Enforced in the decision proc, not just config docs. The webhook route decides **nothing** for
  an application whose authority is `native` — it is view/mirror-only there, exactly like the
  poll path.
- ADO is a **tracking mirror only** — no approval object on work items; state-transition-as-
  approval is a convention auditors may not accept. Authority stays native/SNOW/JSM.
- The webhook receiver extension is in ADR-010 threat-model scope before it ships (inbound
  surface: HMAC key handling, replay windows, connector-route rate limiting).

---

## 7. Catalog governance (the standard-change audit story)

- `adba.catalog_audit` — append-only ledger of every change to `action_catalog` governance
  columns (`tier`, `service_impact`, `validation_requirement`, `change_class`, `enabled`,
  `guard_set`): `(catalog_audit_id, action_code, column_name, old_value, new_value, approval_id
  NULL, actor, changed_utc)`.
- Edits route through meta-action `catalog_change` (APPROVAL tier, magic-link like any normal
  change). Direct T-SQL edits are still physically possible (it's their database) but the
  attestation digest diff exposes them — detective where we cannot be preventive.
- **Connector and registry governance in scope:** `catalog_audit` scope extends to governance
  columns of `adba.change_connector` (`base_url`, `state_map`, `field_map`, `secret_ref`,
  `enabled`) and `adba.application` (`change_posture`, `change_authority`, `connector_code`,
  `approvals_required`). Any `base_url` or `state_map` change while the connector is enabled
  raises an immediate Warning notification (not just digest-diff). On every externally-approved
  decision the runner stores the raw evidence — external approval record id, external approver
  identity, and the raw state payload — on the change record before `usp_change_decide` is
  called; a decision without stored evidence is refused.
- Quarterly **attestation digest** (new notification template): current SAFE_AUTO list, changes
  since last digest, execution/failure counts per action, validation waiver rates. This is the
  ITGC re-attestation evidence for pre-authorised automation, and the anti-rubber-stamp surface
  for waivers.

---

## 8. Scheduling/execution mechanics + remediation_mode interplay

### 8.1 Worker/scheduler

A scheduled sweep (existing agent-job cadence) drives time-based transitions:

```
FOR each change_request IN state 'scheduled' WHERE scheduled_for_utc <= now:
    re-resolve window via ufn_window_resolve(app_id, scope)   -- window may have been edited
    IF blackout now open        -> recompute scheduled_for; escalate if past deadline
    IF window open              -> state 'implementing'; enqueue ADBA_REMEDIATE with persisted $.params
    IF window missed (window closed before pickup)
                                -> recompute next open; unschedulable/escalate past deadline
FOR each 'awaiting_approval' WHERE approval expired (adba.approval.expires_utc)
                                -> state 'rejected' (closed_outcome='rejected'/expired), notify
FOR each 'implemented' pending PIR (next N collection cycles)
                                -> re-sample trigger signal; stamp pir_result; verified/closed;
                                   'regressed' raises follow-up rollback finding
```

Approval TTL note: an approval that arrives *near* its expiry for a SERVICE_AFFECTING change may
schedule days out. Rule: **approval authorises the change, the schedule executes it** — TTL
applies to the *decision*, not the execution; but a `max_schedule_horizon_hours` config bounds
how stale an approved-but-unexecuted change may get before it must be re-approved (default 168h).
External-runner platforms (MI/Azure v2): "immediate" for NON_IMPACTING means next runner cycle —
docs set the minutes-not-milliseconds expectation (ADR-011).

Timing edge cases: `scheduled_for_utc` is **ADVISORY** (sweep wake-up hint only); the
authoritative gate is always `ufn_window_resolve` in the target's server-local time at pickup,
so DST skew can delay but never mis-fire a change. When any approval row of an N-of-M set
expires undecided, the whole set expires: remaining pending rows flip `expired`, the RFC goes
`rejected` (`closed_outcome='rejected'`), and re-raising mints a fresh set — partially-approved
sets never linger. One-off window date bounds apply to the day the window STARTS; an overnight
window starting on `active_to_date` keeps its post-midnight tail.

### 8.2 `remediation_mode` ladder gains a rung

```
detect_only          -> findings + notifications only (set by installing with -DetectionOnly; RFCs optional-off)
approval             -> APPROVAL flow for everything (today's mode)
auto_within_windows  -> SAFE_AUTO runs unattended in windows; APPROVAL for the rest
change_managed       -> everything is a change_request: SAFE_AUTO = standard records,
                        APPROVAL = normal RFCs w/ validation+scheduling, emergencies retrospective;
                        per-app posture/authority active; ITSM mirroring available
```

Posture presets = named config bundles over this dial + validation + connector + authority keys:
`Detect-only` / `DevOps` (`auto_within_windows`, notification-as-peer-review, optional
health gate: suppress optional changes while the instance itself is unhealthy — deterministic
error-budget analogue) / `ITIL` (`change_managed` + attestation required before any SAFE_AUTO).

### 8.3 Config keys (adba.config, config-as-data)

| key | default | meaning |
|---|---|---|
| `remediation_mode` | `auto_within_windows` (`detect_only` when installed with `-DetectionOnly`) | the ladder (§8.2) |
| `change_request_always` | `0` | create RFC rows even below change_managed |
| `change_authority_default` | `native` | instance default; per-app override on `application` |
| `change_approvals_required_default` | `1` | native CAB size default |
| `change_validation_enforce` | `1` | honour catalog `validation_requirement` (0 = advisory-only everywhere) |
| `change_max_schedule_horizon_hours` | `168` | approved-but-unexecuted staleness bound |
| `change_unschedulable_escalate_hours` | `24` | empty-intersection escalation deadline |
| `change_pir_cycles` | `3` | collection cycles to re-sample for PIR |
| `change_attestation_period_days` | `90` | attestation digest cadence |
| `connector_enabled` / per-connector rows | off | §6.1 |
| `change_health_gate` | `0` | DevOps preset: suppress optional changes when instance unhealthy |

### 8.4 Notification templates needed (ADR-007 fabric, new `notification_kind`s)

1. `rfc_raised` — evidence pack + planned window + rollback plan + magic-link (extends the
   existing approval mail).
2. `rfc_validation_result` — non-prod evidence + comparability disclosure (feeds template 1).
3. `rfc_validation_failed` — parked RFC, human decision needed.
4. `rfc_scheduled` / `rfc_unschedulable` — window found / empty-intersection escalation.
5. `rfc_implemented` + PIR result (the "robot checked its own work" mail).
6. `standard_change_digest` — daily/weekly rollup of standard-change records (evidence without
   inbox noise).
7. `catalog_attestation_digest` — quarterly (§7).
8. `connector_degraded` — auth/poll failures (§6.3).

---

## 9. Migration & compatibility

- **All new columns nullable-or-defaulted; all new tables empty at upgrade.** DACPAC publish is
  additive; no data motion.
- **No `adba.application` rows ⇒ bit-for-bit today's behaviour:** dispatch resolves zero apps,
  windows evaluate instance-wide rows only (all existing rows have `application_id NULL`,
  `window_type 'maintenance'`, no date bounds), no change_request rows are written
  (`change_request_always = 0`, mode below `change_managed`), connectors disabled, seeded
  'Default nightly' untouched.
- **Compatibility rule (mirrors §2.3):** on an unmanaged target the impact-class scheduler is
  INACTIVE — `requires_window` remains the only window gate, for SAFE_AUTO and approved fixes
  alike. `resolved_impact` is
  still computed and stamped for audit, but it drives scheduling only when the database is
  app-mapped or `remediation_mode = change_managed`.
- **Per-app opt-in:** register an application + envs → its windows/overrides/posture activate
  for its databases only; the rest of the instance stays unmanaged.
- **The one behavioural fix that applies to everyone:** dispatch records the *matching*
  `window_id` (§3.2) — strictly a correctness fix to an existing mis-audit.
- Outbound channel CHECK is untouched (no `ITSM` channel; dedicated spool instead).
  `remediation_audit` stays append-only; new `change_id` column is INSERT-time only.
- tSQLt: new tables follow the no-enforced-FK house rule so FakeTable keeps working.

---

## 10. Decisions

All ten were decided on 2026-07-04.

1. **D-1 — A new `adba.change_request` table, rather than extending `adba.incident`.** An
   incident stays a simple open/closed object for human attention. Changes and incidents have
   different lifecycles that link to each other.
2. **D-2 — Extend `adba.maintenance_window`** with a nullable `application_id`, a `window_type`
   of maintenance or blackout, and one-off dates, rather than add a second window table. There is
   one evaluator, and existing rows stay instance-wide defaults. The same change fixed the
   `window_id` recorded by dispatch.
3. **D-3 — Three impact classes** (NON_IMPACTING, PERFORMANCE_IMPACTING, SERVICE_AFFECTING) plus
   CONDITIONAL, resolved by deterministic guard probes. `index_rebuild` is always
   SERVICE_AFFECTING by default, even ONLINE; an application can downgrade it after its own
   testing. The middle class means backups and CHECKDB are neither called harmless nor locked to
   a window as if they stopped the service.
4. **D-4 — `kill_blocker` is change class `emergency`:** governed by guards, never by a window,
   with an automatic retrospective change record and a mandatory post-implementation review.
5. **D-5 — Non-production validation is set per action** (required, advisory or not_applicable)
   with recorded waivers, and a change whose validation fails is held. Waiver rates appear in the
   attestation digest so that waivers do not become routine.
6. **D-6 — `remediation_mode` gains a fourth step, `change_managed`,** with three presets
   (Detect-only, DevOps, ITIL), rather than a separate product edition.
7. **D-7 — The return path from external tools is webhook-first,** with polling as a mandatory
   fallback. Authority is exclusive per application: native or external, with `dual_mirror`
   meaning native decides. See §6.3. The inbound surface is threat-modelled under ADR-010 before
   it ships.
8. **D-8 — Connector order:** ServiceNow first, Jira Service Management second (its API is
   experimental, so it is wrapped defensively), Azure DevOps third and only as a tracking mirror,
   because it has no change-approval object.
9. **D-9 — Catalogue governance ships with the change-request workflow:** the append-only
   `catalog_audit` ledger, approval for catalogue changes, and a quarterly attestation digest.
   Without it, anyone with write access could quietly grow the SAFE_AUTO list.
10. **D-10 — Order of work:** schema in v1, then the workflow, connectors, registry importer and
    presets, then cross-instance validation alongside the fleet work.

---

## 11. Metrics views (free, over existing tables)

`adba.vw_change_metrics`: change volume by class/impact/app; change-fail rate
(`remediation_audit.outcome='failed'` per executed change); lead time (requested→closed); MTTR
(incident opened→closed); **unauthorised-change count** (executed audit rows with NULL
`change_id` in change_managed mode — target: zero). Serves the CAB
report and the DORA dashboard from the same ledger.
