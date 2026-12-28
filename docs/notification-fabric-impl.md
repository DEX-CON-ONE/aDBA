# Notification fabric — implementation (ADR-007 / ADR-008 / canon §3)

This document describes the aDBA notification fabric: the channels, the local secret store,
the magic-link approval flow, and **the exact config keys an operator must supply**. It is the
operator-facing companion to ADR-007 (notification fabric), ADR-008 (approval + escalation),
and ADR-010 (security model).

> **Security rule that drives the whole design:** secrets NEVER live in the database or the
> repo. SMTP creds, every webhook URL, and the HMAC signing key are read by the **sender** and
> the **approval endpoint** from a *local* secret store only. A channel whose secret is absent
> is **skipped** (logged) — so missing Teams/Slack/Discord URLs never break a run.

---

## 1. Architecture at a glance

```
 detection / remediation                  ENQUEUE-TIME BRAIN                 DUMB DISPATCHER
 (already on main)                        (this change, T-SQL)               (this change, PS)

 usp_remediation_dispatch ─┐
   enqueues ADBA_NOTIFY     │   adba.usp_process_notifications
   on the vendored queue ───┼──▶  - resolve severity → tier (canon §3)      Send-aDBANotifications.ps1
 escalation/SLA tick ───────┘     - render neutral core from templates        - drain adba.outbound_message
   usp_escalation_tick            - fan out per adba.notification_route        - mint magic-link token (approval)
                                  - dedup / flap / digest                      - write ONLY token hash to DB
                                  - write per-channel rows ▼                   - POST to channel (or skip if
                                    adba.outbound_message ───────────────────▶   no secret) → exec_status
                                                                               - durable retry / dedup

 human clicks magic-link ──▶ Start-aDBAApp.ps1 (the app, a small HTTP listener)
                              - verify HMAC + expiry (constant-time), single-use
                              - adba.usp_approval_decide(token_hash) → flip + re-enqueue REMEDIATE
                              - remediation worker executes the approved allowlisted action
```

### New SQL objects
| Object | Role |
|---|---|
| `adba.outbound_message` | per-channel outbound spool (channel, severity, tier, dedup_key, rendered payload, retry, ack/SLA, digest batch) |
| `adba.notification_route` | canon §3 tier→channel routing + ack/SLA/throttle, as **data** |
| `adba.notification_template` | detailed + digest templates ({{TOKEN}} placeholders) |
| `adba.ufn_render_channel_payload` | adapter: neutral core → Email HTML / Teams Adaptive Card / Slack Block Kit / Discord embed / PagerDuty / rollup |
| `adba.usp_process_notifications` | the ADBA_NOTIFY consumer (routing, dedup, flap, digest, human path) |
| `adba.usp_process_alerts` | the **detect→notify bridge**: every Warning/Critical/Emergency breach (and every recovery) enqueues an ADBA_NOTIFY `alert` — independent of remediation (see §3a) |
| `adba.usp_approval_decide` | validate token-hash + flip status + re-enqueue the approved action |
| `adba.usp_build_digest` | the morning report, which also carries the day's Info rows (§3c) |
| `adba.usp_build_change_report` | the change report: a week of changes and who approved them (§3c) |
| `adba.usp_send_due_reports` | queues either report when its hour and day have come |
| `adba.usp_change_notices` | one message when an approved change has run, failed or was dropped (§3c) |
| `adba.usp_queue_report_email` | lays out a report as text and HTML |
| `adba.usp_escalation_tick` | ack/SLA breach → escalate one tier / re-page |

### New PowerShell (`scripts/`)
| File | Role |
|---|---|
| `Send-aDBANotifications.ps1` | the signed sender (the `aDBA - Notify` Agent job step) |
| `Set-aDBAEmail.ps1` | saves the mail account in the local secret store, asking for the password hidden |
| `Start-aDBAApp.ps1` | the app, which also answers the links in alerts. `Start-aDBAApprovalEndpoint.ps1` is its former name and still works |
| `aDBANotifySecrets.psm1` | local secret-store loader (env / JSON / defaults) |
| `aDBAMagicLink.psm1` | mint / verify / hash magic-link tokens (HMAC, constant-time) |
| `notify.secrets.example.json` | the gitignored secret-store template (NO real secrets) |

---

## 2. The secret store — exactly what the operator supplies

The sender and endpoint resolve secrets in this precedence: **environment variable →
`notify.secrets.json` (gitignored, beside the scripts) → built-in default**. Copy
`scripts/notify.secrets.example.json` to `scripts/notify.secrets.json` **or** set the env vars.

| What | JSON path | Environment variable | Notes |
|---|---|---|---|
| Microsoft 365 app | `graph.tenantId` / `clientId` / `clientSecret` | `ADBA_NOTIFY_GRAPH_TENANT_ID` / `_CLIENT_ID` / `_CLIENT_SECRET` | used instead of SMTP when `tenantId` is set (§2a) |
| SMTP host | `smtp.host` | `ADBA_NOTIFY_SMTP_HOST` | `localhost` for the smtp4dev demo |
| SMTP port | `smtp.port` | `ADBA_NOTIFY_SMTP_PORT` | `25` for smtp4dev |
| SMTP TLS | `smtp.useSsl` | `ADBA_NOTIFY_SMTP_USESSL` | `false` for smtp4dev |
| Mail from | `smtp.from` | `ADBA_NOTIFY_SMTP_FROM` | |
| Mail to | `smtp.to` | `ADBA_NOTIFY_SMTP_TO` | one address, or several separated by commas |
| SMTP user/pass | `smtp.user` / `smtp.pass` | `ADBA_NOTIFY_SMTP_USER` / `_PASS` | blank = anonymous (smtp4dev) |
| Teams webhook | `webhooks.teams` | `ADBA_NOTIFY_WEBHOOK_TEAMS` | **Power Automate "Workflows" URL** (not legacy O365) |
| Slack webhook | `webhooks.slack` | `ADBA_NOTIFY_WEBHOOK_SLACK` | Slack incoming webhook |
| Discord webhook | `webhooks.discord` | `ADBA_NOTIFY_WEBHOOK_DISCORD` | Discord channel webhook |
| Pager webhook | `webhooks.pager` | `ADBA_NOTIFY_WEBHOOK_PAGER` | PagerDuty/Opsgenie events URL |
| SQL login (optional) | `sql.user` / `sql.pass` | `ADBA_NOTIFY_SQL_USER` / `_PASS` | blank = Windows authentication; needed when the sender runs on Linux |
| **HMAC signing key** | `hmac.signingKey` | `ADBA_NOTIFY_HMAC_KEY` | **required for magic-links** (without it an approval is still delivered, linking to the approval page); ≥32 random bytes; identical on sender + endpoint hosts |
| Approval base URL | `approval.baseUrl` | `ADBA_NOTIFY_APPROVAL_BASEURL` | non-secret; address operators click |
| Token TTL (min) | `approval.tokenTtlMinutes` | `ADBA_NOTIFY_TOKEN_TTL_MINUTES` | default `1440` (24h) |

**You supply:** a webhook URL for each chat channel you want (`webhooks.teams/slack/discord`), the
`webhooks.pager` URL if paging is wanted, and a real `hmac.signingKey`. Until a webhook is
filled in, that channel is skipped (the run still succeeds and Email still sends via smtp4dev).

### Production hardening options (recommended, not required for the demo)
- Store secrets as **Windows credentials / DPAPI** or a **SQL Agent proxy credential** instead
  of the JSON file; the loader already prefers env vars, so a credential-fetch wrapper can
  export them per run.
- Front the approval endpoint with a reverse proxy + TLS; the proxy can also require single sign-on.

### Non-secret config (lives in `adba.config`, set at install)
`job_notify_interval_minutes`, `job_escalation_interval_minutes`, `morning_email_enabled`,
`morning_email_hour`, `change_report_day`, `change_result_messages` (§3c),
`approval_endpoint_base_url`, `notify_token_ttl_minutes`, `notify_max_age_minutes` (§5b),
`outbound_retention_days`. These are behaviour defaults only —
**never** secrets.

### 2a. Email through Microsoft 365

Exchange Online is [ending password sign-in for SMTP](https://techcommunity.microsoft.com/blog/exchange/reminder-smtp-auth-basic-authentication-will-be-disabled-by-default-soon/4583078),
so aDBA can send through Microsoft Graph with an app sign-in instead. Make the app able to send as
**one mailbox only**. You need an administrator of the Microsoft 365 organisation.

1. In the Exchange admin center, create a shared mailbox to send from, for example `adba@example.com`.
2. In the Microsoft Entra admin center, under **App registrations**, register an app called `aDBA mail`.
   Note its **Application (client) ID** and **Directory (tenant) ID**. Under **Certificates & secrets**,
   create a client secret and keep its **value** for step 5. Note when it expires: sending stops that day.
   Give the app **no** API permissions. `Mail.Send` granted there covers every mailbox, and the limit in
   step 4 does not narrow it.
3. Open the same app under **Enterprise applications** and note its **Object ID**. It differs from the
   one under App registrations.
4. In [Exchange Online PowerShell](https://learn.microsoft.com/en-us/powershell/exchange/connect-to-exchange-online-powershell),
   allow the app to send as that mailbox. If `Get-OrganizationConfig | Format-List IsDehydrated` shows
   `True`, Exchange refuses the second and third commands until you run
   [`Enable-OrganizationCustomization`](https://learn.microsoft.com/en-us/powershell/module/exchange/enable-organizationcustomization).
   That applies to the whole organisation and is run once. Continue when the value is `False`:
   ```powershell
   New-ServicePrincipal -AppId <application id> -ObjectId <object id from step 3> -DisplayName 'aDBA mail'
   New-ManagementScope -Name 'aDBA mailbox' -RecipientRestrictionFilter "PrimarySmtpAddress -eq 'adba@example.com'"
   New-ManagementRoleAssignment -App <application id> -Role 'Application Mail.Send' -CustomResourceScope 'aDBA mailbox'
   Test-ServicePrincipalAuthorization -Identity <application id> -Resource adba@example.com
   ```
   The last line must show `InScope` as `True`, and `False` for any other mailbox. Sending can take up to
   two hours to start working ([Microsoft's description](https://learn.microsoft.com/en-us/exchange/permissions-exo/application-rbac)).
5. On the machine that sends:
   ```powershell
   ./scripts/Set-aDBAEmail.ps1 -From adba@example.com -To you@example.com -TenantId <tenant id> -ClientId <application id>
   ./scripts/Send-aDBANotifications.ps1 -SqlInstance <inst> -TestMessage
   ```

The sender needs to reach `login.microsoftonline.com` and `graph.microsoft.com` over HTTPS. CI tests
it against a stand-in for both, not against Microsoft 365 itself.

---

## 3. Routing & escalation (canon §3, as data)

`adba.notification_route` ships the canon §3 matrix (seed: `Seed.NotificationRouting.sql`);
edit rows to re-tier without a redeploy.

| Tier | Channels | Human priority | Ack/SLA | Dedup/throttle |
|---|---|---|---|---|
| **Info** | daily digest only (no immediate rows) | no | — | rolled into digest |
| **Warning** | EMAIL + Teams/Slack/Discord | no | 4h | dedup instance+check+object; re-alert 12h |
| **Critical** | EMAIL + chat + **PAGER** | **yes (page on-call)** | ack 30m | re-page if unacked 30m |
| **Emergency** | EMAIL + chat + PAGER + ROLLUP | **yes (primary+secondary)** | ack 15m | **never throttle the first page**; auto-escalate if unacked |

Cross-cutting (enforced in `usp_process_notifications` / `usp_escalation_tick`):
- **SAFE-AUTO success → Info** ("auto-remediated"); **failure escalates one tier** (dispatch/worker side).
- **Never throttle a first Emergency** — hard-coded, independent of `throttle_minutes`.
- **Flap protection / dedup** keyed on `instance|check|trigger_ref|tier`.
- **Emergency always also alerts locally** (ROLLUP route + local channels) so a central-node
  outage can't silence a page.

### 3a. Detect → notify: every breach alerts (`adba.usp_process_alerts`)

Canon §3 requires **every** Warning/Critical/Emergency *detection* to notify — not only the ones
that opened an approval. Before this bridge existed, the ADBA_NOTIFY queue was fed **only** by
`usp_remediation_dispatch`, and **only** for APPROVAL-tier actions. A breach that was SAFE_AUTO
(auto-remediated, deferred, or queued) or detection-only (no `action_code`) produced **zero**
notifications — exactly the gap found on a real SQL 2022 instance (4 CRITICAL + 2 WARNING → 0
`outbound_message` rows).

`adba.usp_process_alerts` runs in the `aDBA - ProcessChecks` job step **after**
`dbo.usp_sqlwatch_internal_process_checks` and `adba.usp_process_remediations`. For the latest
evaluation per check (`dbo.sqlwatch_logger_check`, joined to `adba.check_meta`) it enqueues one
ADBA_NOTIFY `alert` descriptor per breach/recovery, which `usp_process_notifications` then routes,
dedups and fans out exactly like any other notification.

**Canon §3 modulation** (the alert's tier is modulated by what the remediation engine did *this
cycle* for the same `trigger_ref`, read from `adba.remediation_audit`):

| Remediation outcome this cycle | Alert |
|---|---|
| SAFE_AUTO **success** | downgrade to **Info** ("auto-remediated — what/why/before-after"); digest only, never pages |
| **deferred** / **blocked** / APPROVAL / **no action** | the check's **escalation tier** (full alert) |
| SAFE_AUTO **failed** | **escalate one tier** (the robot tried and could not fix it — louder) |

**Dedup / recovery** (idempotent; safe every tick): an **unchanged** still-active finding
(`status_change = 0`) with a live alert already in the window is **not** re-enqueued; a **new
breach** or a **status change** always alerts; a **recovery** (was WARNING/CRITICAL, now `OK` with
`status_change = 1`) emits a one-shot **Info** "back to OK" notice. The bridge reuses SQLWATCH's
own `status_change` / `is_flapping`, and the consumer's `instance|check|trigger_ref|tier` throttle
is the final backstop.

Two operator-tunable knobs in `adba.config`: `alert_modulation_window_minutes` (default 15 — how
recent a remediation outcome counts as "this cycle") and `alert_dedup_window_minutes` (default 60 —
how long an unchanged alert self-suppresses).

**The server's name in messages.** Messages show SQL Server's own name. In a container that is
often an id, so give the server a name people know:

```powershell
./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -Key 'server_label' -Value 'Sales server'
```

Messages and the text of approval requests use it. Page headings and stored records keep the real
name.
A request that is already waiting keeps the name it was raised with.

### 3b. Quiet periods

Before planned work, hold back the alerts:

```sql
EXEC adba.usp_quiet_start @minutes = 90, @reason = N'Patching';   -- 1 to 720 minutes
EXEC adba.usp_quiet_stop;                                          -- finished early
```

- Checks keep running, and the report shows what they find and that a quiet period is open.
- Corruption (C2, the only Emergency check) is still sent, and Emergency pages still repeat.
- Approval requests wait. They go out when the period ends.
- A problem that is still there when the period ends is reported then. One that cleared is not.

For work that repeats, add a weekly row. Days are a bit mask, 1 = Sunday to 64 = Saturday:

```sql
INSERT INTO adba.maintenance_window (name, days_of_week, start_time, end_time, window_type)
VALUES (N'Sunday patching', 1, '02:00', '04:00', N'quiet');
```

A quiet period does not stop aDBA from making changes. For that, use a window of type `blackout`.

### 3c. What arrives by email

| Email | When | What is in it |
|---|---|---|
| **Morning report** | daily from `morning_email_hour` (7, server time), also on a quiet day | decisions that wait, open problems, what aDBA did in 24 hours, planned work, other servers (on a central server), Info notices, gaps in monitoring |
| **Alert** | within minutes, on every channel routed for its tier | what is wrong, in plain words. Unchanged, it repeats after `alert_dedup_window_minutes` (240 on a new install, 60 on one made with 1.0), and at least hourly for an Emergency |
| **Approval request** | when aDBA needs a decision | what, why, and links to approve or deny |
| **Change result** | within minutes of an approved or requested change ending | done, failed or not done, who approved it, the message. Not for automatic work, and held during a quiet period |
| **Change report** | weekly on `change_report_day` (Monday), if anything changed | each change a person decided about, with who and when; automatic work counted per kind; every failure |
| **Backlog summary** | after delivery was down | how many old alerts were closed (§5b) |

Alerts, approval requests, change results and backlog summaries also go to the chat channels you set
up. The two reports are email only. `adba.usp_send_due_reports` looks every 15 minutes, so a server that
was off at the hour sends its report when it is back, on the same day. For another period, run for example
`EXEC adba.usp_build_change_report @last_day = '2026-06-30', @days = 30;`.

---

## 4. Magic-link approval flow (ADR-008)

1. An APPROVAL-tier remediation makes `usp_remediation_dispatch` open an `adba.incident` +
   `adba.approval` (token_hash **NULL** at this point — no secret) and enqueue an `ADBA_NOTIFY`
   carrying `$.params` (the exact action target).
2. `usp_process_notifications` renders an **actionable** message whose payload contains the
   placeholders `{{APPROVE_URL}}`, `{{DENY_URL}}`, `{{ACK_URL}}` — **never a live token**.
3. The **sender** mints a single-use, HMAC-signed, time-boxed token, writes **only
   `SHA2_256(token)`** to `adba.approval.token_hash`, substitutes the live URLs into the
   payload, and posts. (Token wire form: `base64url(approval_id.expires.nonce.hmac)`.)
4. A human clicks the link. The **endpoint** verifies structure + HMAC (constant-time) +
   expiry locally, then calls `adba.usp_approval_decide` with the **hash only**.
5. `usp_approval_decide` matches the hash to a pending, single-use, not-expired row, flips it
   (`approve`→consumed / `deny`→rejected / `ack`→acknowledged), and on approve **re-enqueues an
   `ADBA_REMEDIATE`** (reusing the persisted `$.params`) so the remediation worker executes the
   allowlisted action and emits a "done" notification. Reuse → `already_decided`; past TTL →
   `expired`. The endpoint returns a generic rejection (no signature/expiry oracle) and never
   logs the token.

**Why the DB never holds the secret:** the token only ever exists in the emitted link and in
the clicker's browser; the DB stores a one-way hash *reference*. Compromising the DB cannot
forge a valid link (you'd need the HMAC key, which is not in the DB).

---

## 5. Operational install

`Install-aDBA.ps1` creates these idempotent `aDBA - ` Agent jobs (cadence from `adba.config`):
- **`aDBA - ProcessChecks`** — `adba.usp_record_availability` → `adba.usp_collect_metric_samples` → `dbo.usp_sqlwatch_internal_process_checks` →
  `adba.usp_process_remediations` → **`adba.usp_process_alerts`** (detect→notify, §3a).
- **`aDBA - Notify`** — step 1 runs `adba.usp_close_stale_notifications` and
  `adba.usp_process_notifications`; step 2 (`CmdExec`, Windows only) runs
  `Send-aDBANotifications.ps1` to drain the spool. On Linux and Managed Instance see §5a.
- **`aDBA - Escalation`** — runs `adba.usp_escalation_tick`.
- **`aDBA - Digest`** — every 15 minutes; runs `adba.usp_send_due_reports` (§3c).

Run **the app** as a Windows Service / Scheduled Task:
```
pwsh -File scripts/Start-aDBAApp.ps1 -Prefix http://localhost:8615/ -SqlInstance <inst>
```
For links in alerts, the app and the Notify job's sender step must see the **same HMAC key** in
their local secret store. Without a key the app still works, and alerts link to its Changes page.

- **People:** add each person with `scripts/Set-aDBAApprover.ps1 -Name <name>` on that machine. They
  can decide, request and cancel changes. With `-Role admin` they can also change settings and accept risks.
  Accounts are kept in `approvers.json` beside the scripts (or `ADBA_APPROVERS_PATH`), never in the
  database. A session ends after 30 minutes idle or 8 hours, and restarting the app signs
  everyone out. Emailed links work without an account.
- **Database rights:** give the app's login the roles `adba_reader`, `adba_approver` and
  `adba_operator` in the aDBA database, `VIEW SERVER STATE`, and `SELECT` on `msdb.dbo.backupset`,
  `msdb.dbo.sysjobs` and `msdb.dbo.sysjobhistory`.
  Leave out `adba_operator` to make the Settings page read-only for everyone.
- **Other machines:** the app has no TLS. Put a reverse proxy with TLS in front, and set
  `approval.baseUrl` to the `https` address. Start the app with
  `-ClientAddressHeader X-Forwarded-For` if the proxy adds the visitor's address there (most do),
  so that wrong passwords lock that address and not everybody.
  A proxy that passes on the visitor's host name, such as Tailscale serve or Caddy, gets "404" from
  the default address. For one on the same machine, start the app with
  `-Prefix http://+:8615/ -LocalProxyOnly`: it then answers to any name, and refuses every
  connection from another machine. On Windows that prefix needs an administrator, or once
  `netsh http add urlacl url=http://+:8615/ user=<account>`.

**Prove it works** before you rely on it. This sends one message to every configured channel and
exits with code 1 if any of them fails, or if none is configured:
```
./scripts/Send-aDBANotifications.ps1 -SqlInstance <inst> -TestMessage
```

### 5a. Linux, containers and Managed Instance

SQL Server Agent on Linux and on Azure SQL Managed Instance cannot run a script from disk, so
the installer leaves the sender step out and warns. Alerts are queued but **nothing is delivered
until you run the sender yourself**, on any machine that can reach the instance and your channels.

Give it its own login with only what it needs:
```sql
CREATE LOGIN adba_notify WITH PASSWORD = '<a strong password>';
USE aDBA;
CREATE USER adba_notify FOR LOGIN adba_notify;
ALTER ROLE adba_sender ADD MEMBER adba_notify;
```

Put the settings in a file only its owner can read (`chmod 600`), for example `/etc/adba/notify.env`:
```
ADBA_NOTIFY_SQL_USER=adba_notify
ADBA_NOTIFY_SQL_PASS=...
ADBA_NOTIFY_SMTP_HOST=...
ADBA_NOTIFY_SMTP_TO=...
```

As a container (add `--network` if SQL Server is on a Docker network):
```
docker run -d --name adba-notify --restart unless-stopped \
  --env-file /etc/adba/notify.env -v /opt/adba/scripts:/adba:ro \
  mcr.microsoft.com/powershell:7.4-ubuntu-22.04 \
  pwsh -NoProfile -File /adba/Send-aDBANotifications.ps1 -SqlInstance <host> -LoopSeconds 60
```

Or as a systemd service, with PowerShell 7 installed:
```
[Unit]
Description=aDBA notification sender
After=network-online.target

[Service]
EnvironmentFile=/etc/adba/notify.env
ExecStart=/usr/bin/pwsh -NoProfile -File /opt/adba/scripts/Send-aDBANotifications.ps1 -SqlInstance <host> -LoopSeconds 60
Restart=always
DynamicUser=yes

[Install]
WantedBy=multi-user.target
```

If the sender stops, `adba.usp_health_report` says so (result set 7). It cannot tell you by email,
so look at the report from time to time, or have your scheduler watch the process.

### 5b. Old alerts are summarised, not replayed

An alert still waiting after `notify_max_age_minutes` (default 240) is closed with status
`expired`. Each channel gets **one** message with how many were closed, the period, and the ten
checks that raised the most. So turning on delivery after a long gap, or upgrading a server that
never delivered, does not flood anyone. While nothing can be delivered that summary is updated
rather than repeated. Closed rows stay in `adba.outbound_message` for `outbound_retention_days`
(default 90).

A message that fails is tried again after 1, 2, 4 and up to 60 minutes, ten times in all. Rows
left in `sending` by a sender that crashed go back to the queue after 15 minutes, so in that case
a message can arrive twice.

---

## 6. Tests

tSQLt (`tests/sql/TestClass.aDBA.sql`): routing-by-severity, Info→digest, dedup/flap
suppression, never-throttle-first-Emergency, digest rollup, approval approve/flip/requeue,
single-use reuse rejection, expiry rejection, per-channel render shape, no-secret-in-payload,
and the routing-seed contract. `tests/sql/EndToEnd.aDBA.sql` covers the backlog summary,
escalation, both reports and change results; `tests/sql/Invoke-SenderTest.ps1` runs the real sender against a fake mail
and chat server (backlog, retry, unconfigured channel, approval links, `-LoopSeconds`). Both run
in CI. PowerShell is PSScriptAnalyzer-clean; the magic-link
mint/verify/hash and the secret loader are covered by inline functional checks.
