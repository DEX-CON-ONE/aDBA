# aDBA Quickstart — clone to first findings in ~5 minutes

aDBA turns a SQL Server instance into a self-monitoring one: it collects metrics,
evaluates a catalog of health checks, and (only when **you** turn it on) fixes safe,
well-understood problems automatically. **By default in this guide it observes and
alerts only — nothing executes on its own.**

Works with Windows auth or SQL auth. No PowerShell modules, no .NET SDK and no prior
sqlpackage knowledge required if you use the prebuilt DACPAC.

## 0. Instant audit (no install needed)

Want a health check *before* installing anything? `scripts/Invoke-aDBAAudit.ps1` is a
single, standalone, **strictly read-only** script — no modules, no DACPAC, no aDBA
install, zero writes to the server:

```powershell
./scripts/Invoke-aDBAAudit.ps1 -SqlInstance 'HOST\INSTANCE'                              # Windows auth
./scripts/Invoke-aDBAAudit.ps1 -SqlInstance 'HOST,1433' -SqlCredential (Get-Credential)  # SQL auth
```

You get a scored console summary (0-100 health score, top-5 "fix first" list) and a
self-contained HTML report in under a minute. `-SqlInstance 'any' -ListChecks`
prints everything it would check without connecting at all. When you're ready for continuous monitoring and
(opt-in) remediation, carry on below.

## 1. What you need

- A SQL Server instance, 2019 or later (Express works, with reduced automation — no
  Agent jobs; the installer prints an external-scheduler alternative).
- PowerShell 7 (`pwsh`) recommended; Windows PowerShell 5.1 works.
- A login with **sysadmin**, for the install itself. With `-LeastPrivilege` the detection jobs
  then run as a limited login instead (step 3).
- `sqlpackage` (one line to get, see step 2).

Explicitly **not** needed: dbatools, the SqlServer module, the .NET SDK (when you use
the prebuilt DACPAC).

## 2. Get aDBA (~2 minutes)

Download `adba-<version>.zip` from the
[latest release](https://github.com/DEX-CON-ONE/aDBA/releases/latest).
It holds the installer, the scripts and the ready-built database package. Windows marks
downloaded files as blocked, so unblock the zip before you unpack it:

```powershell
Unblock-File ./adba-*.zip
Expand-Archive ./adba-*.zip -DestinationPath ./aDBA
cd ./aDBA/adba-*
```

To check the download, compare `Get-FileHash ./adba-*.zip` with the `.sha256` file beside it on
the release page.

Prefer to build it yourself? Clone the repository and follow [docs/BUILD.md](docs/BUILD.md).

And get `sqlpackage` if you don't have it — one of:

```powershell
dotnet tool install -g microsoft.sqlpackage     # needs the .NET SDK
```

or download the standalone zip (no SDK needed) from <https://aka.ms/sqlpackage>, unzip
anywhere, and either add it to PATH, set `ADBA_SQLPACKAGE_PATH` to the exe, or pass
`-SqlPackagePath` to the installer.

## 3. Install (~1 minute)

Windows auth:

```powershell
./Install-aDBA.ps1 -SqlInstance 'HOST\INSTANCE' -DetectionOnly
```

SQL auth:

```powershell
./Install-aDBA.ps1 -SqlInstance 'HOST,1433' -SqlCredential (Get-Credential) -DetectionOnly
```

What it does: preflight (all problems reported at once), publishes the DACPAC, probes
the platform/edition/Agent into `adba.config`, and creates the ten idempotent
`aDBA - ` Agent jobs (eleven or twelve with a [central view](docs/central-view.md)) that drive the detect -> alert -> (optionally) fix loop.

`-DetectionOnly` is the safety default for a first install: aDBA **observes and
alerts only** — every auto-fix it *would* have taken is recorded as `blocked` in the
audit trail instead of executing. **Without the switch, a new install starts with safe
auto-fixes switched on.** Keep it for now and turn fixes on later, in step 7.

Useful:

- `-LeastPrivilege` — run the detection jobs as a limited login instead of as you. Give it again on
  each upgrade. Jobs that run fixes, clean up or test restores still need an administrator
  ([what it can do](docs/adr/ADR-010-security-model.md#least-privilege-login-matrix)).
- `-WhatIf` — full dry run; prints intended actions, changes nothing.
- Re-running is safe; the installer is idempotent, and running a newer one is how you upgrade. An
  upgrade keeps the options you have set on the aDBA database, such as its recovery model.
- Scriptable exit codes: `0` success, `2` prerequisite missing, `3` cannot
  connect/auth, `4` publish failed, `5` post-publish config failed, `6` job creation
  failed.

## 4. First look (~2 minutes)

The installer ends with a **WHAT NOW** block. The short version — run the first tick
now instead of waiting:

```sql
EXEC msdb.dbo.sp_start_job @job_name = N'aDBA - Collectors';
EXEC msdb.dbo.sp_start_job @job_name = N'aDBA - ProcessChecks';
```

See findings and the remediation audit trail:

```sql
SELECT * FROM aDBA.dbo.sqlwatch_meta_check ORDER BY last_status_change_date DESC;
SELECT TOP 50 * FROM aDBA.adba.remediation_audit ORDER BY audit_id DESC;
```

Verify the install end-to-end:

```powershell
./tools/Verify-Install.ps1 -SqlInstance 'HOST\INSTANCE'            # add -SqlCredential (Get-Credential) for SQL auth
```

Honest cold-start note: the **static** checks (backups, corruption, config drift, job
failures, disk space) report immediately. The **adaptive** checks (PLE, wait rates,
performance regression) mature over ~14 days as baselines build.

## 5. Open the app

Add yourself, on the machine that will run the app. The admin role may change settings; without
`-Role`, a person may only decide on changes and request them:

```powershell
./scripts/Set-aDBAApprover.ps1 -Name asmith -Role admin      # asks for a password of 12 characters or more
./scripts/Start-aDBAApp.ps1 -SqlInstance 'HOST\INSTANCE'     # then open http://localhost:8615/
```

It shows health, changes that wait for a decision, what aDBA did, and the settings. It runs until you
press Ctrl-C. To keep it running, and which rights to give its account, see
[Run the app](docs/notification-fabric-impl.md#5-operational-install).

To let people open it from other machines, put a reverse proxy with TLS in front of it and set
`approval.baseUrl` in `notify.secrets.json` to the `https` address.

## 6. Configure

Everyday settings are on the app's Settings page. Everything, including pins and backup
folders, can be scripted too.

Everything is data in the database, and every key is self-describing — `-Show config`
prints descriptions straight from `adba.config`:

```powershell
./scripts/Get-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE'                      # config keys
./scripts/Get-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -Show all            # everything
./scripts/Get-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -Show baselines      # adaptive metrics + pins
```

Change things (every write supports `-WhatIf`):

```powershell
# Set a config key
./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -Key 'morning_email_hour' -Value '6'

# Pin a threshold (ignore the adaptive baseline for this metric).
# A pin cannot go past the metric's built-in floor or ceiling: pinning index_frag_pct at 15/30
# still alerts at 30/60. Check the result with -Show baselines.
./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -PinMetric 'os.memory.page_life_expectancy' -Warn 1500 -Crit 600

# Disable a notification route
./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -Tier Warning -Channel SLACK -RouteEnabled $false

# Close a maintenance window (window-gated fixes then defer, never skip)
./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -Window 'Default nightly' -WindowEnabled $false
```

## 7. Turn on auto-fix (when you're ready)

The posture ladder, least to most autonomous:

```powershell
# 1. Observe and alert only (what -DetectionOnly gave you)
./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -RemediationMode detect_only

# 2. Propose fixes, but a human must click an approval before anything runs
./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -RemediationMode approval

# 3. Safe auto-fixes run on their own
./scripts/Set-aDBAConfig.ps1 -SqlInstance 'HOST\INSTANCE' -RemediationMode auto_within_windows
```

In `auto_within_windows`, the window-gated actions (update statistics, cycle errorlog,
backup, CHECKDB) only run inside an **enabled maintenance window** (the shipped
'Default nightly' window is 01:00-05:00 server-local); the reactive actions
(retry a failed job, clear one bad plan, kill a runaway blocker) are gated by guards
instead. aDBA ends a blocking session by itself only when its program is on your list (Settings,
"Programs aDBA may disconnect"). The list starts empty, so until then it asks. Everything is audited
in `adba.remediation_audit` either way.

Decide on the app's Changes page, or from the link in an alert. Emailed links need
`hmac.signingKey` set in `notify.secrets.json` (step 9). Opening one shows what will happen;
nothing is decided until you press the button on that page.

An approved fix runs within about a minute, unless its action needs a maintenance window
(`index_rebuild` does). Then it waits for the next one, and the page says when that is. If none
opens within 8 days (`approved_action_max_wait_days`) the approval lapses.

Prerequisite for backups: `run_backup` needs `adba.config` key `backup_destination`.
The installer auto-probes the instance default backup path; verify it (step 6) or set
it explicitly before relying on auto-backup.

A failed Agent job is started again only if that is safe: aDBA's own jobs are, and so is any job
you name. Name only jobs that can run twice without harm, for example not a data load:

```sql
UPDATE adba.config SET config_value = N'Index maintenance;Purge old rows' WHERE config_key = N'retry_job_names';
```

What it does with backups:

- A **full** backup (B1) that is overdue gets a `COPY_ONLY` full. Where aDBA took the last one, it
  takes the next in the window before it would be overdue. A server with its own backup job is left to it. An overdue **log** backup (B2)
  gets a normal log backup, preceded by one normal full if the database has no log chain yet.
  aDBA's log backups become part of the chain, so a point-in-time restore needs them too.
  If another tool owns log backups on this server, let that tool fix a B2 alert instead.
- Log-shipping primaries never get an aDBA log backup.
- A backup is refused if it would leave less than `backup_min_free_mb` (default 5120) free.
  This can only be checked on local drives, not on a network share.
- aDBA's own backups are kept for `backup_retention_days` (default 7), plus the full needed to
  restore to the start of that period. Files from other tools, and files aDBA wrote before
  this clean-up existed, are never deleted.

## 8. Day 2: your daily picture

The app's Health page shows this at any time. The same picture is available as a procedure and a
file, for a schedule or a script.

Once aDBA has been running for a day, the whole operational picture — health score,
open findings, what got fixed overnight, what's waiting on you, and whether the
plumbing itself is healthy — is one call away: `adba.usp_health_report`. It returns
seven ordered, read-only result sets and changes nothing:

1. **Health score** — same 0-100 heuristic and letter grade (A-F) as the instant audit
   (`Invoke-aDBAAudit.ps1`), computed from the latest evaluation of every check.
2. **Open findings by severity** — the current Warning/Critical/Emergency breaches,
   worst first.
3. **Remediations in the last 24h** — what SAFE_AUTO/APPROVAL actions ran (or were
   deferred/blocked) and their outcome.
4. **Pending approvals / RFCs** — APPROVAL-tier requests waiting on a human decision,
   longest-waiting first.
5. **Baseline maturity %** — how much of the adaptive-check baseline has matured
   (cold-start honesty: this is low right after install and climbs over ~14 days).
6. **Notification / queue health** — whether the outbound sender and the engine's own
   action queue are keeping up, or backing up.
7. **Gaps in monitoring** — what aDBA itself is not doing: a baseline that receives no
   data, a sender that is not running, a channel that keeps failing. Empty is good.

Run it directly in SSMS/`sqlcmd` for the raw result sets:

```sql
EXEC aDBA.adba.usp_health_report;
```

Or render it to the same self-contained HTML style as the instant audit — one file,
inline CSS, no JavaScript, nothing phones home:

```powershell
./scripts/Export-aDBAReport.ps1 -SqlInstance 'HOST\INSTANCE'                      # writes aDBA-Report-<instance>-<timestamp>.html
./scripts/Export-aDBAReport.ps1 -SqlInstance 'HOST\INSTANCE' -SqlCredential (Get-Credential) -OutputPath report.html
```

Looking after more than one server? Make one of them the [central server](docs/central-view.md):
the others report to it, it shows them all on one page, and it alerts you when one stops
reporting.

For a page without a central server, list the servers in a JSON file and export one page that
shows them all, worst first, with a full report behind each. A server that cannot be
reached is shown as unreachable rather than dropping off the page. The file format is in
the script's help; keep the file and any credentials out of source control.

```powershell
./scripts/Export-aDBAFleetReport.ps1 -InstancesFile C:\aDBA\instances.json -OutputDirectory C:\aDBA\report
```

You don't have to remember to look, either. Once email is set up (step 8), a **morning
report** arrives every day at 7: what waits for your decision, open problems, what aDBA did
in the last 24 hours, and what it does not cover. It comes on a quiet day too, so if it is
missing, something is wrong. On Mondays a **change report** lists the changes of the last
seven days, with who approved them. Change the hour and day, or turn them off, in the app under
**Settings, Alerts**.

## 9. Notifications (optional)

For email, run this **on the machine that sends** (the SQL Server host, unless you run the
sender elsewhere). It asks for the password without showing it:

```powershell
./scripts/Set-aDBAEmail.ps1 -From adba@example.com -To you@example.com -SmtpHost smtp.example.com -User adba@example.com
```

For Microsoft 365, use [an app limited to one mailbox](docs/notification-fabric-impl.md#2a-email-through-microsoft-365)
instead: Microsoft is ending password sign-in for SMTP there.

For Teams, Slack, Discord and pager webhooks, copy `scripts/notify.secrets.example.json` to
`scripts/notify.secrets.json` if it does not exist, and fill in the ones you use. `ADBA_NOTIFY_*`
environment variables work too. Unconfigured channels are skipped, never fatal. Secrets never
go in the database.

Then send yourself a test message on every channel you configured:

```powershell
./scripts/Send-aDBANotifications.ps1 -SqlInstance 'HOST\INSTANCE' -TestMessage
```

**On Linux, in a container, or on Azure SQL Managed Instance** the Agent job cannot send, so
alerts wait in the queue until you run the sender beside the server. The commands are in
[Linux, containers and Managed Instance](docs/notification-fabric-impl.md#5a-linux-containers-and-managed-instance).

Alerts older than four hours are never sent one by one: they arrive as one summary per channel.

## 10. Troubleshooting — the three most likely failures

1. **`sqlpackage was not found`** — fix ONE of: `dotnet tool install -g
   microsoft.sqlpackage` (needs .NET SDK); or download the standalone zip from
   <https://aka.ms/sqlpackage> and add it to PATH / set `ADBA_SQLPACKAGE_PATH` / pass
   `-SqlPackagePath`; or, if you already use the dbatools module, re-run with
   `-UseDbatools`.
2. **`Login failed for user ...` / cannot reach the instance** — for SQL auth pass
   `-SqlCredential (Get-Credential)`; for a named instance make sure the SQL Browser
   service is running and the port is open in the firewall. If the message says the
   certificate could not be verified, install a trusted certificate on the server, or for a
   test server add `-TrustServerCertificate`. Instances on the same machine need neither.
3. **`DACPAC not found`** — install from the release zip, or build it into
   `sql/bin/Release/` (step 2; it includes the required `master.dacpac`/`msdb.dacpac`),
   or `dotnet build sql/aDBA.Database.sqlproj -c Release`. If you built locally and
   publish fails resolving `master`/`msdb` references, the installer's preflight
   warning shows the one-liner to copy them from the NuGet cache.

SQL Server Express? Agent jobs are skipped — the installer prints a ready-to-paste
external-scheduler (Task Scheduler/sqlcmd) snippet instead. Detection still works.
