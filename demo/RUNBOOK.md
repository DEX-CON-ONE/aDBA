# aDBA end-to-end demo - operator runbook

This runbook deploys the **aDBA product** into a **fresh dedicated `aDBA_demo`**
database, runs the engine, induces self-healing perf issues, drives the
**auto-remediation** loop (J1 stale stats) inside a **scoped-open** maintenance window
with before/after evidence + the auto-remediated Info notice, then drives the
**critical human path** (J2 `index_rebuild` APPROVAL -> magic-link email -> approve ->
worker -> resolution) and **proves token rotation** (re-sending a pending approval rotates
the token; the old link dies, the new link works). Channels: **EMAIL (smtp4dev) +
DISCORD**.

> **Status:** this demo has been run end to end on `aDBA_demo` and proved the loop: scoping held, J1 stale-stats was
> auto-fixed in-window (`update_statistics`, `modification_counter` 266668 → 0, audit
> `success`). That run also surfaced six findings, now fixed (see *What the first run
> taught us*, §7).

---

## 0. Safety contract (read first)

The product **auto-modifies servers**, so this tooling is built to be **incapable of
touching production** — including on a **shared instance** that
also hosts a live `aDBA` and other **production** databases. The aDBA engine collects
**instance-wide** (the per-DB checks B1/B2/C1/D1/J1/J2 fan out to **every** `is_current=1`
user DB), so two independent, defence-in-depth layers **hard-bind** every detect/remediate
tick to `aDBA_demo`:

1. **Hard `aDBA_demo` targeting + live-`aDBA` refusal.** Every mutating `.sql` `:r`-includes
   `demo/_guard.sql`; every `.ps1` dot-sources `demo/_guard.ps1` (`Assert-aDBADemoTarget`).
   Both **THROW** if the target is `aDBA` (case-insensitive) or `DB_NAME()=aDBA`. All DML
   runs through `QUOTENAME(@TargetDb)` so a mis-set variable cannot land in `aDBA`/`master`.
2. **Maintenance windows CLOSED by default.** `08_window_close.sql` disables the seeded
   instance-wide `Default nightly` so `ufn_window_is_open()=0` at all times and J1 always
   **DEFERS**. `08_window_open.sql` enables **one narrow today-only** window (now-2m..now+15m)
   only around the J1 auto-fix tick; **every Open is paired with a Close** (06 closes in a
   `finally`). Never an instance-wide / always-on window. J2 is gated by **human approval**,
   not a window.
3. **SAFETY LAYER 1 — the engine is HARD-SCOPED to `aDBA_demo` (`demo/_scope_engine.sql`).**
   Run right after `02` registers DBs + expands the per-DB checks, and **re-asserted before
   every detect tick** (05, and 06 with the window open). It (a) sets `is_current=0` on every
   DB on the instance **except** `aDBA_demo` in `dbo.sqlwatch_meta_database`; (b) re-runs
   `dbo.usp_sqlwatch_internal_expand_checks`, whose MERGE then **deletes** every expanded
   per-DB check for the now-non-current DBs — leaving per-DB checks **only** for `aDBA_demo`;
   (c) **disables** every instance-scoped (`check_template_id IS NULL`) check that carries a
   remediation action (e.g. G1 `retry_job`); (d) **asserts** zero per-DB checks remain whose
   `base_object_name <> aDBA_demo` and **THROWs** otherwise. A production DB therefore cannot
   even be **detected-and-dispatched**. No demo step re-populates `meta_database` /
   `is_current` (the only proc that does — `usp_sqlwatch_internal_add_database` — is called
   solely by `02` and by SQLWATCH jobs/Broker activation the demo never enables), so the
   scope **persists**; we re-assert it anyway for defence in depth.
4. **SAFETY LAYER 2 — worker failsafe (`demo/_worker_guard.sql`), every worker run.** Run
   immediately **before** every `EXEC adba.usp_remediation_worker` (06 and 09). The worker
   claims items `WHERE action_exec_type='ADBA_REMEDIATE' AND exec_status IS NULL`, so this step
   **parks** (flips `exec_status` `NULL`→`FAILED`, the only constraint-allowed terminal status;
   the queue's CHECK forbids a custom `DEMO_SKIPPED`) **every** queued remediation whose
   `$.params.database_name <> aDBA_demo` — including instance-scoped `retry_job` with a `null`
   `database_name` — and **asserts** the only remaining claimable item carries the expected
   `trigger_ref` (`chk:J1:aDBA_demo` in 06, `chk:J2:aDBA_demo` in 09), **THROWing** otherwise.
   Each parked item is written to the append-only `adba.remediation_audit` ledger
   (`DEMO_PARKED`). So even if Layer 1 ever let a production item enqueue, the worker can only
   ever execute the `aDBA_demo` action.

   *Idempotent + re-runnable + loud narration throughout.* All PowerShell is
   PSScriptAnalyzer-clean; no secrets are committed (the real `scripts/notify.secrets.json` is
   gitignored; only the `*.example` template is tracked).

> **Safety invariants (recap).** After scoping: **(I1)** only `aDBA_demo` is `is_current=1`;
> **(I2)** the only enabled per-DB checks (`check_template_id IS NOT NULL`) are for `aDBA_demo`;
> **(I3)** no instance-scoped action check is enabled; **(I4)** the worker can only ever claim
> the single `aDBA_demo` remediation matching the expected `trigger_ref`. On a **shared**
> instance **no production DB can be remediated.** `00_preflight.ps1`
> can additionally warn if `is_current=1` is set on any non-demo DB after scoping.

**If unsure, stop.** Never pass anything but `aDBA_demo`. Never run against the live `aDBA`.

---

## 1. Prerequisites

| Need | Where | Notes |
|------|-------|-------|
| Built DACPAC | `sql/bin/Release/aDBA.dacpac` | `dotnet build sql/aDBA.Database.sqlproj -c Release` |
| sqlcmd | `C:\Program Files\Microsoft SQL Server\Client SDK\ODBC\170\Tools\Binn\sqlcmd.exe` | or set `ADBA_DEMO_SQLCMD` |
| pwsh 7+ | `pwsh` | runs the `.ps1` drivers |
| Demo SQL instance | `HOST\INSTANCE` | a test instance you can reach with Windows authentication and `sysadmin` |
| smtp4dev | SMTP `localhost:2525`, web/API `http://localhost:5050` | EMAIL capture |
| Discord webhook | `scripts/notify.secrets.json` -> `webhooks.discord` | DISCORD channel |
| HMAC key | `scripts/notify.secrets.json` -> `hmac.signingKey` | identical on sender + endpoint |

Create the **real** secret store from the template (it stays gitignored):

```pwsh
Copy-Item demo/notify.secrets.json.example scripts/notify.secrets.json
# edit scripts/notify.secrets.json: set webhooks.discord + hmac.signingKey (>=32 random bytes, base64)
```

Set the instance once for the session:

```pwsh
$env:ADBA_SQL_INSTANCE = 'HOST\INSTANCE'
```

---

## 2. Exact call order (the deterministic run)

Run from the **repo root**. The order is fixed; no step depends on wall-clock cadence
(every proc is driven explicitly), so the run is reproducible.

```pwsh
# 00  toolchain + smtp4dev + secrets present (READ-ONLY go/no-go)
pwsh -File demo/00_preflight.ps1

# 01  fresh aDBA_demo + publish the product DACPAC into it
pwsh -File demo/01_deploy.ps1 -Recreate

# 02  register aDBA_demo + expand per-DB checks; baseline; PIN J1/J2 thresholds;
#     SEED the cold-start metric_baseline rows (vw_metric_threshold INNER-JOINs
#     metric_baseline, so a pin without a baseline row surfaces NOTHING and the checks
#     resolve @crit=NULL) + VERIFY the view surfaces both pinned metrics (THROWs if not);
#     then (after scoping) set check_frequency_minutes=0 on the target's per-DB checks so
#     every demo tick re-evaluates (shipped J1=60min / J2=1440min would skip them).
#     LAYER 1 runs after step 4 of 02 (it :r-includes demo/_scope_engine.sql) so the engine is
#     hard-scoped to aDBA_demo the moment the per-DB checks are expanded. To re-scope by hand
#     at any time (idempotent): ... -i demo/_scope_engine.sql
& $env:ADBA_DEMO_SQLCMD -S $env:ADBA_SQL_INSTANCE -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo/02_engine_baseline.sql

# 08c windows CLOSED (disable seeded 'Default nightly')
& $env:ADBA_DEMO_SQLCMD -S $env:ADBA_SQL_INSTANCE -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo/08_window_close.sql

# 03  induce J1 stale-stats breach in aDBA_demo
& $env:ADBA_DEMO_SQLCMD -S $env:ADBA_SQL_INSTANCE -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo/03_induce_stats.sql

# 03b (OPTIONAL) induce E2 plan regression for a SECOND clean SAFE_AUTO auto-fix
& $env:ADBA_DEMO_SQLCMD -S $env:ADBA_SQL_INSTANCE -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo/03b_induce_plan.sql

# 04  induce J2 fragmentation breach in aDBA_demo (rebuild FILLFACTOR 70 + 2x full-key
#     UPDATE => real page splits, live-verified ~64% frag / ~2400 pages; MEASURES the
#     result and THROWs if frag < 30% or pages <= 1000 — no hardcoded success claims;
#     ends with UPDATE STATISTICS on its own table so 03's table stays the ONLY J1 source)
& $env:ADBA_DEMO_SQLCMD -S $env:ADBA_SQL_INSTANCE -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo/04_induce_frag.sql

# 05  tick with windows CLOSED: J1 DEFERS, J2 opens APPROVAL incident
#     (re-asserts LAYER 1 scope before the detect tick via demo/_scope_engine.sql)
& $env:ADBA_DEMO_SQLCMD -S $env:ADBA_SQL_INSTANCE -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo/05_tick_detect.sql

# 07  fan EMAIL(smtp4dev)+DISCORD; mint the J2 magic link
pwsh -File demo/07_notify_send.ps1

# 06  OPEN scoped window -> tick -> worker (J1 auto-fix) -> 2nd tick (Info notice) -> CLOSE
#     (re-asserts LAYER 1 before the in-window tick; runs LAYER 2 worker-guard before the worker)
pwsh -File demo/06_window_autofix.ps1

# 07  (again) deliver the J1 Info notice + re-send pending J2 (arms the token-rotation check in 09)
pwsh -File demo/07_notify_send.ps1 -SkipProcess

# 09  endpoint up; rotation proof (LINK_A 403 / LINK_B 200); approve; worker rebuilds; incident closes
#     (runs LAYER 2 worker-guard, ExpectedTriggerRef=chk:J2:aDBA_demo, before the worker)
pwsh -File demo/09_approve.ps1

# 10  collect + print all evidence; write demo/out/evidence-<utc>.json
pwsh -File demo/10_evidence.ps1

# 11  (optional) teardown: windows off, un-pin metrics, drop demo tables
& $env:ADBA_DEMO_SQLCMD -S $env:ADBA_SQL_INSTANCE -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo/11_teardown.sql
```

> **Why 07 appears twice.** First it delivers the J2 approval email so the human has a
> link. After 06 it delivers the J1 auto-remediated **Info** notice and **re-sends the
> still-pending J2 approval**, which rotates the token (`adba.approval.token_hash`) -
> exactly the behaviour `09` asserts.

To also drop the demo database at the end, run the drop branch from **master**:

```pwsh
& $env:ADBA_DEMO_SQLCMD -S $env:ADBA_SQL_INSTANCE -d master -E -b -Q "DECLARE @TargetDb sysname=N'aDBA_demo'; DECLARE @DropDatabase bit=1; IF UPPER(@TargetDb)=N'ADBA' THROW 51001,N'guard',1; IF DB_ID(@TargetDb) IS NOT NULL BEGIN DECLARE @s nvarchar(max)=N'ALTER DATABASE '+QUOTENAME(@TargetDb)+N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE '+QUOTENAME(@TargetDb)+N';'; EXEC sys.sp_executesql @s; PRINT 'dropped '+@TargetDb; END"
```

---

## 3. What each step proves + the on-screen evidence

| Step | Proves | Point at on screen |
|------|--------|--------------------|
| 00 | go/no-go | the preflight table (all `OK`) |
| 01 | deploys to **fresh `aDBA_demo`** | EngineEdition probe + objects; `tools/Verify-Install.ps1 -Database aDBA_demo` |
| 02 | engine wired; **cold-start fix** (pin + baseline seed + view verify) + **freq=0 pacing** | "pinned J1 ... crit=500", "pinned J2 ... crit=30", "seeded ... metric_baseline row(s)", "vw_metric_threshold now surfaces 2 of 2", "set check_frequency_minutes=0 on N per-DB check(s)" lines |
| 04 | **honest** J2 induction (measured, THROWs if short) | "MEASURED J2 induction: ... = ~64% page_count = ~2400", "breach contract MET (measured, not assumed)" |
| 05 | **window discipline** | `remediation_audit`: J1 `outcome='deferred'`; J2 `outcome='blocked'` + open `incident` + pending `approval` |
| 07 (1st) | **EMAIL+DISCORD** delivery + magic link | smtp4dev `http://localhost:5050` shows the J2 email with Approve/Deny/Ack URLs; `outbound_message` DISCORD row `exec_status='sent'` |
| 06 | **auto-remediation in-window** + before/after | `remediation_audit` windowed `success` dispatch + worker `success` execution with `before/after_snapshot`; pre `MAX(modification_counter)` ~50000 -> post ~0 |
| 06 (2nd tick) | **auto-remediated Info notice** | `outbound_message` Info row "AUTO-REMEDIATED: J1 ..." |
| 09 | **token rotation** | log: `LINK_A (old token) HTTP 403`, `LINK_B (new token) HTTP 200` |
| 09 | **critical human path -> resolution** | `incident` open->closed; `approval` pending->consumed (token rotated); `index_rebuild` audit before/after; J2 frag back below crit |
| 10 | full evidence captured | the printed tables + `demo/out/evidence-<utc>.json` |

**Required >=2 self-healing fixes:** met by **J1 (auto, in-window)** + **J2 (human
approval)**. Optional `03b` adds **E2 `clear_single_plan`** as a second *clean* auto-fix.

---

## 4. smtp4dev capture + the magic-link round-trip

* List captured mail (REST): `GET http://localhost:5050/api/messages` (newest first).
* The approval email body carries the live `/decide?d=approve&t=<token>` URL. `09` extracts
  it automatically; to do it by hand, open the newest message in the smtp4dev UI and copy the
  Approve link.
* **Token rotation in one sentence:** one approval **row**, a **fresh token each re-send**, prior tokens
  invalidated - so re-sending keeps the link live (the *latest* link works, older ones 403).
  A decided/expired approval renders an inert `(approval no longer pending)` placeholder.

---

## 5. Re-running / recovery

* The whole runbook is idempotent: demo tables are `DROP...CREATE`, pins are `UPDATE`,
  baseline seeds are `WHERE NOT EXISTS`, windows are `MERGE`+flip, queue drains are
  claim-based. `02` sets `remediation_reopen_after_minutes=0` so a fresh windowed tick
  always re-dispatches J1, and `check_frequency_minutes=0` on the target's per-DB checks
  so every explicit tick re-evaluates (`11` deliberately restores neither — the demo DB
  is disposable).
* If a run aborts mid-window, the window is closed in `06`'s `finally`; if in doubt run
  `08_window_close.sql` manually - it disables **all** windows.
* `11_teardown.sql` restores `remediation_reopen_after_minutes=60`, un-pins the metrics, and
  drops the demo objects (and optionally the database).

---

## 6. CI

`demo/*.sql` is **not** part of the DACPAC (it lives under `demo/`, not `sql/`) and is **not**
run by tSQLt, so the gates that apply here are **secret-scan** and
**PSScriptAnalyzer** (the Build-DACPAC and tSQLt jobs are unaffected). All `demo/*.ps1` are
authored PSScriptAnalyzer-clean; no secrets are committed.

---

## 7. What the first run taught us

The first end-to-end run proved the core loop **works** — J1 detected, deferred
outside the window, auto-fixed inside it (`modification_counter` 266668 → 0, audit
`success`, Info notice) — and surfaced six findings. The demo-tooling ones are fixed in
these scripts; the engine ones in `sql/`:

1. **`_guard.sql` must not end with `GO`.** The fragment is `:r`-included into a caller
   batch that has already `DECLARE`d `@TargetDb`; a trailing `GO` ended that batch, so
   every mutating script failed with *"Must declare the scalar variable @TargetDb"*.
   The guard now ends with a comment explaining why there must be no `GO`.
2. **Insert+delete does not fragment.** The old 04 measured **~0.09%** logical
   fragmentation while printing "frag > pinned crit 30%". Bulk loads fill pages in
   allocation order; deletes empty pages without reordering them. The fix: rebuild at
   `FILLFACTOR 70`, then two full-table `UPDATE ... SET g = NEWID()` passes force page
   splits (live-verified ~64% frag, ~2400 pages) — and 04 now **measures** and `THROW`s
   if the breach contract (frag ≥ 30%, pages > 1000) is not met.
3. **Pinned thresholds are invisible on a cold start.** `adba.vw_metric_threshold`
   INNER-JOINs `adba.metric_baseline`; a fresh DB has no baseline row, so the view
   emitted nothing, the checks resolved `@crit = NULL` and never breached. 02 now seeds
   minimal `metric_baseline` rows for the two pinned metrics and verifies the view
   surfaces both (`threshold_source='pinned'`), THROWing otherwise.
4. **Shipped check frequencies stall an explicit-tick demo.** J1 (60 min) and J2
   (1440 min) were skipped as "not due" on every tick after the first. 02 now zeroes
   `check_frequency_minutes` on the target's per-DB checks after scoping.
5. **One J1 object at a time.** 04's UPDATE passes made `dbo.aDBA_demo_frag` a *second*
   stale-stats object, so J1 kept breaching after the auto-fix updated 03's table and
   the auto-remediated → Info story was muddied. 04 now ends with
   `UPDATE STATISTICS dbo.aDBA_demo_frag`; 03's table is the **only** J1 source.
6. **Engine bugs** (fixed in `sql/`, not here): the expanded-J1 dispatch guard crashed
   on `CONVERT(INT, DATABASEPROPERTYEX(...,'Status'))` for any *real online* DB (the
   value is nvarchar `'ONLINE'`), silently killing J1 dispatch; and
   `adba.usp_process_alerts` emitted bogus "RECOVERED" notices for first-ever-OK
   evaluations and alerted for disabled checks.
