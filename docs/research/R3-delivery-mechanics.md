# R3 — Delivery Mechanics Dossier (aDBA)

> Background research from June 2026, before the product was built. It is kept to explain why decisions were made. Where it differs from the code or an ADR, the code and the ADR are right.

**Date:** 2026-06-27
**Scope:** Install/auto-update UX, notification adapters, outbound HTTP from SQL Server 2022, actionable alerts + approval round-trip, human-DBA escalation.
**Target platform anchor:** on-premises **SQL Server 2022**. Recommendations must work on 2022; SQL Server 2025-only features are noted as forward-looking, not baseline.

---

## TL;DR recommendation table

| Concern | Default (v1) | Fallback / alternative | Why |
|---|---|---|---|
| Outbound HTTP from SQL 2022 | **SQL Agent job runs a signed PowerShell sender that drains a T-SQL queue table** (SQLWATCH model) | PowerShell via WebClient proxy; SQLCLR only if Agent is absent | `sp_invoke_external_rest_endpoint` does **not exist** on SQL 2022; it is SQL Server 2025+ and its allow-list excludes Teams/Slack/Discord anyway |
| Install UX | **`Install-DbaADBA`-style one-liner** = download release → `Publish-DbaDacPackage` (DACPAC) → post-deploy auto-config probe | Manual `SqlPackage.exe /Action:Publish` | dbatools+DACPAC is the proven SQLWATCH pattern; deterministic, all-or-nothing |
| Auto-update | **Declarative DACPAC schema-compare** + an append-only version table + idempotent post-deploy seed scripts | Versioned migration scripts (Flyway-style) for data-shape changes DACPAC can't do | DACPAC computes the diff; `BlockOnPossibleDataLoss=true` is the data-loss guard |
| Self-update trigger | **Agent job checks GitHub Releases, stages DACPAC, publishes** (opt-in, approval-gated) | Manual re-run of installer | Keeps "auto-updating" promise without surprise schema changes |
| Notification fan-out | **One queue table → PowerShell sender → per-channel adapter** (Email/Teams/Slack/Discord) | Database Mail for Email-only deployments | Single egress path, single secret store, channel-agnostic core |
| Teams adapter | **Power Automate Workflows webhook + Adaptive Card** | Legacy O365 connector webhook (dies 2026) | O365 connectors retire May 2026; Workflows is the supported path |
| Approval round-trip | **Magic-link to a tiny sender/approval microservice** + approval table polled by Agent | Slack Block Kit / Teams Action.Http posting back to same service | No heavy web app; service is the same process that already does egress |
| Escalation | **Severity→channel routing table + dedup/throttle (already in SQLWATCH) + ack/SLA columns + on-call rota** | PagerDuty/Opsgenie webhook for true on-call | Reuses queue+dedup; priority path bypasses throttle |

---

## 1. Self-configuring one-command deploy

### What "self-configuring" means concretely
A first install should require **one command and zero hand-authored config**, then the product should *interrogate the instance and wire itself up*:

- **Edition / version probe** — `SELECT SERVERPROPERTY('Edition'), SERVERPROPERTY('ProductMajorVersion'), SERVERPROPERTY('EngineEdition')`. Gate features by edition (e.g. some collectors and online index ops are Enterprise-only; Express has no SQL Agent).
- **SQL Agent presence** — `SELECT status_desc FROM sys.dm_server_services WHERE servicename LIKE 'SQL Server Agent%'`. If Agent is missing (Express), fall back to **Windows Task Scheduler** invoking `sqlcmd`/PowerShell. SQLWATCH does exactly this.
- **Database Mail** — detect `msdb.dbo.sysmail_profile`; if a profile exists, offer Email-via-Database-Mail with no SMTP config; else prompt for an SMTP host or skip Email.
- **Drives / volumes** — `sys.dm_os_volume_stats` (via `sys.master_files` CROSS APPLY) to learn data/log/tempdb layout and seed free-space checks automatically.
- **tempdb / CPU / memory** — `sys.dm_os_sys_info`, `sys.dm_os_sys_memory` to size default thresholds rather than shipping fixed numbers.
- **Channel auto-detect** — read which notification secrets are present (env var / credential / config table) and only enable channels that are configured.

### Install mechanism
**Recommended default: DACPAC published by a dbatools-style installer.** This is precisely how SQLWATCH ships via `Install-DbaSqlWatch`, which "automatically downloads the latest release from GitHub (or a local file), then deploys it using DACPAC technology" and supports one-command multi-instance install (pipe servers in), `-LocalFile` for offline/air-gapped/pre-approved-repo installs, `-SqlCredential`, and `-PreRelease`. ([dbatools Install-DbaSqlWatch](https://docs.dbatools.io/Install-DbaSqlWatch.html))

Implementation:
1. `Publish-DbaDacPackage` (wraps `SqlPackage.exe /Action:Publish`) deploys the schema declaratively — "the deployment mechanism works out what needs to be done to bring the target database to the desired version" (all-or-nothing). ([SQLWATCH upgrade docs](https://docs.sqlwatch.io/), [Publish-DbaDacPackage](https://dbatools.io/Publish-DbaDacPackage/))
2. **Post-deploy script** (embedded in the DACPAC) runs the auto-config probes above and seeds config tables idempotently (`MERGE`/`IF NOT EXISTS`), then creates Agent jobs (or Task Scheduler tasks).
3. Stamp the version row and extended properties.

**Install UX recommendation:**
```powershell
# one-liner, self-configuring
Install-ADBA -SqlInstance MyServer\Inst -Database aDBA   # downloads latest, publishes DACPAC, auto-configures
```
Ship the installer as both a **dbatools-compatible PowerShell module** and a **bare `SqlPackage.exe` + post-deploy** path for shops that forbid PowerShell Gallery modules. Keep an `Install-DbaSqlPackage`-style helper that fetches the SqlPackage CLI if it is missing. ([Install-DbaSqlPackage](https://dbatools.io/Install-DbaSqlPackage/))

**Fallback:** raw `SqlPackage.exe /Action:Publish /SourceFile:aDBA.dacpac /TargetServerName:... /TargetDatabaseName:aDBA` for fully manual/air-gapped deploys.

---

## 2. Auto-update of a SQL-resident product

### DACPAC schema-compare vs version table + migrations — recommendation
Use **both, in layers**, mirroring SQLWATCH:

- **Schema (tables, procs, views, jobs): DACPAC declarative schema-compare.** SQLWATCH is built on the Visual Studio "Declarative Deployment Model" — you redeploy the new DACPAC and it computes the delta. Upgrade *is* re-running the install. ([SQLWATCH upgrade/downgrade](https://docs.sqlwatch.io/))
- **Data-shape changes DACPAC can't safely do (type conversions, splits, back-fills): explicit migration scripts.** SQLWATCH itself flags this limit: "migrating data type from UNIQUEIDENTIFIER to INTEGER would fail... manual migration scripts are required which will be noted in the release notes." Make these **idempotent** pre/post-deploy scripts keyed off the version table so re-runs are safe.

### Data-loss safety
- Keep `BlockOnPossibleDataLoss=true` (the SqlPackage default). SQLWATCH notes downgrades that drop columns are *rejected* unless you explicitly pass `/p:BlockOnPossibleDataLoss=false` — never set this in the auto-updater. ([SQLWATCH upgrade/downgrade](https://docs.sqlwatch.io/))
- Take a config-table backup (BCP/`SELECT INTO` snapshot) in the pre-deploy step before any publish.

### Versioning — how SQLWATCH does it (copy this)
SQLWATCH records version in two places, both worth replicating:
1. **Database extended properties** (human-visible in SSMS → Properties → Extended Properties). ([SQLWATCH docs](https://docs.sqlwatch.io/))
2. **An append-only version table.** In the SQLWATCH source, `dbo/Tables/sqlwatch_app_version.sql` reads:
   ```sql
   CREATE TABLE [dbo].[sqlwatch_app_version] (
       [install_sequence] smallint identity(1,1) not null,
       [install_date]     datetimeoffset      not null,
       [sqlwatch_version] varchar(255)        not null,
       ... )
   ```
   A view `vw_sqlwatch_app_version` returns the latest row. **Recommendation: adopt this exact append-only pattern** — every publish inserts a row, giving a full upgrade audit trail and an easy "what changed when" for support.

### Self-update job
**Recommended:** an opt-in Agent job that (a) calls the GitHub Releases API to read the latest tag, (b) compares to the version table, (c) if newer and within an allowed maintenance window, **stages the DACPAC and either auto-publishes (if the change is additive-only) or raises an approval** for anything potentially lossy. Mark auto-publish vs approval using the same safe-auto allowlist concept as remediation. This keeps the "auto-updating" promise while never silently performing a risky schema change.

**Fallback:** notify-only ("new aDBA version available") and let the operator re-run the installer.

---

## 3. Notification adapters (SQL Server → channel)

Core design (from SQLWATCH `usp_sqlwatch_internal_process_actions` + `sqlwatch_meta_action_queue`): a check fires → a row with a fully-substituted `{SUBJECT}`/`{BODY}` payload and an `action_exec_type` lands in a **queue table** → a **PowerShell processor drains the queue** and dispatches per channel. aDBA should generalise `action_exec_type` to `channel` and store the **rendered payload per channel** (each channel wants different JSON).

### Email
- **Mechanism:** Database Mail (`msdb.dbo.sp_send_dbmail`) when a mail profile exists — pure T-SQL, no egress code, attachments/HTML supported. Where Database Mail is undesired, the PowerShell sender uses `Send-MailMessage`/SMTP.
- **Payload:** HTML or plain-text body; SQLWATCH already produces both via templates (it even rewrites `<code>` tags into HTML tables for email clients).
- **Recommendation:** Email = **Database Mail default**, SMTP-via-PowerShell fallback. Email is the only channel that does *not* need outbound HTTP.

### Microsoft Teams
- **Mechanism — IMPORTANT, this is changing:** legacy **Office 365 connector "Incoming Webhook"** is being **retired** — new connector creation was blocked Aug 2024, and connectors are disabled **May 2026** (Cloudback/community guidance cites a hard cutover by 18 May 2026). Do **not** build v1 on the legacy connector. ([Retirement of O365 connectors](https://devblogs.microsoft.com/microsoft365dev/retirement-of-office-365-connectors-within-microsoft-teams/), [migration update MC1181996](https://mc.merill.net/message/MC1181996))
- **Recommended mechanism:** **Power Automate "Workflows" webhook** ("When a Teams webhook request is received" → "Post card in a chat or channel"). It accepts an HTTP POST and posts an **Adaptive Card**. It also still accepts legacy **MessageCard**-formatted payloads (no reformatting), *but button rendering is not supported for MessageCard*, and Adaptive-Card posts show under the default Flow-bot identity (no custom icon/name). ([Replacing legacy webhooks with Workflows](https://lihaifeng.net/replacing-legacy-microsoft-teams-webhooks-with-power-automate-workflows/), [Simple Workflow to replace incoming webhooks](https://techcommunity.microsoft.com/discussions/teamsdeveloper/simple-workflow-to-replace-teams-incoming-webhooks/4225270))
- **Payload:** Adaptive Card JSON (schema 1.4+), `body` with `TextBlock`/`FactSet`, and `actions` (`Action.OpenUrl` for magic links; `Action.Http`/`Action.Execute` for posting back).
- **Recommendation:** Teams = **Workflows webhook + Adaptive Card** default; emit MessageCard as a degraded fallback for tenants not yet migrated.

### Slack
- **Mechanism:** **Incoming Webhook** — POST JSON to a per-channel URL. Note Slack labels classic webhooks "legacy" and they are fire-and-forget, one-channel-per-URL. For interactivity use **Block Kit** `blocks` with an `actions` block of `button` elements. ([Slack incoming webhooks](https://api.slack.com/incoming-webhooks), [Block Kit](https://api.slack.com/block-kit))
- **Payload:** `{ "blocks": [ {section…}, {"type":"actions","elements":[{"type":"button","text":…,"value":…,"action_id":…,"url":…}] } ] }`.
- **Interactivity:** button presses send a **`block_actions`** payload (contains `user`, `trigger_id`, `channel`, `actions[]` with `action_id`/`value`) back to a configured Request URL — so true buttons need an endpoint to receive them (see §5). `Action`/`url` buttons that just open a magic link need no Slack app. ([Block actions payloads](https://api.slack.com/reference/interaction-payloads/block-actions))
- **Recommendation:** Slack = **incoming webhook + Block Kit**; use `url` buttons (magic links) for v1 to avoid standing up a Slack app + Events endpoint.

### Discord
- **Mechanism:** **Webhook** — POST JSON to the channel webhook URL. Must provide at least one of `content`, `embeds`, `components`, `file`, `poll`. ([Discord Webhook resource](https://discord.com/developers/docs/resources/webhook))
- **Payload:** `{ "content": "...", "embeds": [ {"title":…,"description":…,"color":<decimal>,"fields":[{"name":…,"value":…}],"footer":… } ] }`; max 10 embeds.
- **Limitation:** **non-application-owned webhooks cannot send interactive `components` (buttons).** So Discord buttons require a bot/application; for v1 use embed + a magic-link in the description/field. ([Discord webhooks guide](https://discord.com/developers/docs/resources/webhook))
- **Recommendation:** Discord = **webhook + embed**, magic links inline (no native buttons in v1).

**Cross-channel recommendation:** keep the *core* alert content channel-neutral (subject/body/severity/links) and render each channel's JSON in a small adapter, exactly as SQLWATCH separates template from `action_exec`. Store rendered payloads in the queue so the sender is a dumb dispatcher.

---

## 4. CRITICAL — Outbound HTTP from SQL Server 2022

### The headline finding: `sp_invoke_external_rest_endpoint` is NOT available on SQL Server 2022
Microsoft Learn lists **Applies to: SQL Server 2025 (17.x), Azure SQL Database, Azure SQL Managed Instance, Fabric** — **not** SQL Server 2022. It came to on-prem only in **SQL Server 2025**. ([sp_invoke_external_rest_endpoint docs](https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-invoke-external-rest-endpoint-transact-sql?view=sql-server-ver17), [MSSQLTips: sending to Slack from SQL Server 2025](https://www.mssqltips.com/sqlservertip/11569/sending-messages-to-slack-from-sql-server/))

Two more disqualifiers even once 2025 is in scope:
1. **Disabled by default**, requires `sp_configure 'external rest endpoint enabled',1` + `RECONFIGURE` (needs ALTER SETTINGS / sysadmin) and `EXECUTE ANY EXTERNAL ENDPOINT` permission. Increases attack surface (data-exfiltration vector — Microsoft's own docs lead with that caution).
2. **The allowed-endpoints allow-list (Azure SQL DB/MI) does not include Teams, Slack, or Discord domains** — only Azure services (`*.azurewebsites.net`, `*.servicebus.windows.net`, `graph.microsoft.com`, etc.). To hit a Slack/Discord/Teams webhook you'd have to front it with Azure API Management. (On SQL Server 2025 on-prem the allow-list note says it "only applies to Azure SQL DB/MI", so on-prem is less restricted — but the feature still doesn't exist on 2022.)

**Conclusion: for an SQL-2022-targeted product, the native HTTP path is off the table.** Treat `sp_invoke_external_rest_endpoint` as a *future enhancement* for 2025+ instances (and even then only for Email/Graph/Logic-Apps style endpoints), not the v1 transport.

### Options compared (for SQL 2022)

| Option | Security | Reliability | Simplicity | Verdict |
|---|---|---|---|---|
| **PowerShell sender via SQL Agent job draining a queue table** (SQLWATCH model) | Runs under an **Agent proxy/credential** scoped to least privilege; secrets live in a credential / Windows credential store / env var, **not** in T-SQL; egress goes through the OS HTTP stack so corporate **proxy** settings apply | Queue gives **retry/backoff, dedup, durability**; failures stay queued and visible (`exec_status` FAILED/RETRYING) | High — pure PowerShell `Invoke-RestMethod`; no CLR, no extra service | **DEFAULT** |
| **SQLCLR HTTP** | Requires `EXTERNAL_ACCESS`/`UNSAFE` assembly — broad, scary permission; secret handling awkward | Good (in-proc) | Low — assembly signing, deployment, upgrade pain; many shops ban CLR | Avoid unless Agent absent |
| **Tiny external sender service polling the queue table** | Best isolation — service account has only DB-read + outbound HTTP; secrets in the service's vault, never touch SQL; SQL needs **no** outbound egress at all | Excellent — independent process, own retry, can run as Windows Service/container | Medium — one more component to deploy/monitor | **FALLBACK / scale-out**, and the natural host for approvals (§5) |
| `xp_cmdshell` → PowerShell | Requires enabling `xp_cmdshell` (audit red flag), runs as service account | OK | Low governance acceptance | Reject |
| `sp_invoke_external_rest_endpoint` | N/A on 2022 | N/A | N/A | Not available |

### Recommendation
- **Default (v1):** **SQL Agent job → signed PowerShell sender that drains a queue table** (the proven SQLWATCH pattern: "the queue processor is written in PowerShell which is the critical bit allowing actions to go beyond SQL Server scope"). Run the PowerShell step under a **dedicated Agent proxy/credential** with least privilege; this also gives you proxy/egress control and keeps webhook secrets out of the database. ([SQLWATCH actions](https://docs.sqlwatch.io/), [SQL Agent proxy accounts](https://www.sqlservercentral.com/steps/stairway-to-sql-server-agent-level-10-using-proxy-accounts-with-your-jobs), [Create a SQL Server Agent Proxy](https://learn.microsoft.com/en-us/ssms/agent/create-a-sql-server-agent-proxy))
- **Fallback / preferred at scale or where SQL must have zero egress:** a **tiny external sender service** (Windows Service / container) that polls the queue table over a read-only DB connection and owns all secrets + outbound HTTP. This is also where the approval round-trip endpoint naturally lives.
- **Forward-looking (2025+ instances, Email/Graph only):** optionally let `sp_invoke_external_rest_endpoint` handle endpoints on its allow-list, but keep the PowerShell/queue path as the universal one.
- **Secret storage:** never store webhook URLs/tokens in plain config tables. Use Windows Credential Manager / DPAPI / a referenced credential for the proxy, or the external service's secret store. Treat the Slack/Discord/Teams webhook URL itself as a secret (it is bearer-grade).

---

## 5. Actionable alerts + approval round-trip (no heavy web app)

Goal: an alert that says "Index X is fragmented — [Approve rebuild] / [Snooze]" and the click actually triggers/authorises remediation, without building a full web app.

### Pragmatic v1: magic-link + approval table polled by a job
1. When a tiered remediation needs approval, aDBA writes a pending row to an **approval table** (`approval_id`, `remediation_id`, `token` [random GUID/HMAC], `expires_at`, `status`, `requested_by`, `decided_by`, `decided_at`).
2. The alert (any channel) includes **magic links** built from the token: `https://<sender-host>/approve?token=…` and `…/deny?token=…`. These are plain `Action.OpenUrl`/`url` buttons or inline links — supported on **every** channel (Teams Adaptive Card, Slack `url` button, Discord embed link, even an HTML email button).
3. The **tiny sender/approval service** (the same process from §4 fallback, or a minimal HTTP listener the Agent sender exposes) receives the click, validates the token (single-use, time-boxed, HMAC-signed), records the decision in the approval table, and shows a simple confirmation page.
4. The **remediation Agent job polls the approval table**; on an `APPROVED` row within the safe window it executes the (allowlisted) remediation; on `DENIED`/expiry it logs and closes.

This needs only one tiny endpoint and a table — no SPA, no auth server. Security: tokens are random, single-use, short-TTL, HMAC-signed, bound to one remediation; the endpoint is the only thing exposed and it does nothing but flip a flag. Optionally require the click to come from an authenticated SSO session for higher-risk actions.

### Richer option (when you want native buttons posting back)
- **Slack:** real Block Kit buttons → `block_actions` payload to a Request URL; the service maps `action_id`/`value` → approval row. ([Block actions payloads](https://api.slack.com/reference/interaction-payloads/block-actions))
- **Teams:** Adaptive Card `Action.Http` / `Action.Execute` posting to the service.
- **Discord:** requires a bot/application for components — skip for v1.

### Recommendation
**v1 = magic-link + approval table + polling job**, because it is uniform across all four channels, needs no per-platform interactivity app, and the approval endpoint is the same tiny service already recommended as the egress fallback. Graduate to native Slack/Teams buttons later for the channels where it adds value. This dovetails with the tiered remediation model (safe-auto allowlist executes immediately; everything else creates an approval row).

---

## 6. Human-DBA priority escalation

Reuse SQLWATCH's existing dedup/throttle machinery — it already implements most of this — and add routing, ack, and SLA.

### Severity → channel routing
- A **routing table** maps `severity` (e.g. INFO/WARNING/CRITICAL/SEV1) → channel(s) + target (channel webhook / on-call rota). INFO→Slack only; CRITICAL→Slack+Teams+Email; SEV1→on-call human path (phone/PagerDuty) in addition.
- Keep it data-driven exactly like SQLWATCH's check→action assignment (`sqlwatch_config_check_action`), so routing is configuration, not code.

### Dedup / throttling (already present in SQLWATCH — adopt as-is)
`usp_sqlwatch_internal_process_actions` gives you, out of the box:
- **Hourly cap per check/action** (`action_hourly_limit`) — "each check has limit of actions per hour to avoid flooding."
- **Flapping suppression** (`@is_flapping` — skip unless `action_every_failure=1`).
- **State machine: NEW / REPEAT / RECOVERY / NONE** — only alert on transition, send a recovery notice when it clears, and re-mind on a configurable `action_repeat_period_minutes`. This is exactly the dedup you want.

**Recommendation:** keep these for routine alerts, but make the **priority/SEV1 path bypass the hourly cap** (a paged human must not be throttled into silence) while still deduping identical re-fires.

### On-call notification
- **Default:** route SEV1 to the on-call channel + an on-call individual (rota table: who is on-call this window). For a real pager, post to **PagerDuty/Opsgenie via their incoming webhook** (same queue+sender path — they're just another webhook channel).
- Escalate after no-ack: if no acknowledgement within the SLA, fan out to the next person / management channel (a second queued action gated on `acknowledged IS NULL AND age > sla`).

### Acknowledgement + SLA tracking
Add to the alert/approval model:
- `acknowledged_by`, `acknowledged_at` (set via the same magic-link/button endpoint — "[Ack]" button).
- `sla_target_minutes` per severity; a tracker job flags breaches and triggers the next escalation tier.
- `resolved_at` derived from the RECOVERY transition you already detect — gives MTTA/MTTR reporting for free.

### Recommendation (escalation model)
**Severity-routed, data-driven, reusing SQLWATCH dedup/throttle**, with: (a) priority path that bypasses throttle, (b) ack via the magic-link endpoint, (c) SLA timer job that escalates on no-ack, (d) PagerDuty/Opsgenie webhook as the optional true-on-call tier. Recovery/auto-resolve falls out of the existing NEW→RECOVERY state machine.

---

## Sources
- [sp_invoke_external_rest_endpoint (Microsoft Learn — Applies to SQL Server 2025+, not 2022)](https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-invoke-external-rest-endpoint-transact-sql?view=sql-server-ver17)
- [MSSQLTips — Sending messages to Slack from SQL Server 2025](https://www.mssqltips.com/sqlservertip/11569/sending-messages-to-slack-from-sql-server/)
- [dbatools — Install-DbaSqlWatch](https://docs.dbatools.io/Install-DbaSqlWatch.html)
- [dbatools — Publish-DbaDacPackage](https://dbatools.io/Publish-DbaDacPackage/)
- [dbatools — Install-DbaSqlPackage](https://dbatools.io/Install-DbaSqlPackage/)
- [SQLWATCH docs (upgrade/downgrade, versioning, actions)](https://docs.sqlwatch.io/)
- [Retirement of Office 365 connectors within Microsoft Teams](https://devblogs.microsoft.com/microsoft365dev/retirement-of-office-365-connectors-within-microsoft-teams/)
- [Migration update for O365 connectors — webhook URL support (MC1181996)](https://mc.merill.net/message/MC1181996)
- [Replacing legacy Teams webhooks with Power Automate Workflows](https://lihaifeng.net/replacing-legacy-microsoft-teams-webhooks-with-power-automate-workflows/)
- [Simple Workflow to replace Teams incoming webhooks](https://techcommunity.microsoft.com/discussions/teamsdeveloper/simple-workflow-to-replace-teams-incoming-webhooks/4225270)
- [Slack — Incoming Webhooks](https://api.slack.com/incoming-webhooks)
- [Slack — Block Kit](https://api.slack.com/block-kit)
- [Slack — Block actions payloads](https://api.slack.com/reference/interaction-payloads/block-actions)
- [Discord — Webhook resource](https://discord.com/developers/docs/resources/webhook)
- [SQL Server Agent proxy accounts (least privilege)](https://www.sqlservercentral.com/steps/stairway-to-sql-server-agent-level-10-using-proxy-accounts-with-your-jobs)
- [Create a SQL Server Agent Proxy (Microsoft Learn)](https://learn.microsoft.com/en-us/ssms/agent/create-a-sql-server-agent-proxy)

**SQLWATCH source files read:** `docs/notifications/actions-notifications.md`, `docs/installation/upgrade-downgrade.md`, `dbo/Tables/sqlwatch_meta_action_queue.sql`, `dbo/Tables/sqlwatch_app_version.sql`, `dbo/Procedures/usp_sqlwatch_internal_process_actions.sql`.
