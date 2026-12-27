# Security Policy

aDBA holds privilege on production SQL Servers and executes changes against them. We treat
security reports with corresponding seriousness.

## Reporting a vulnerability

- **Private channel (preferred):** use GitHub's **"Report a vulnerability"** (private
  vulnerability reporting / Security Advisories) on this repository.
- **Email:** Gareth@SQLOPTIMISE.com with the subject prefix **[SECURITY]**.
- Please do **not** open a public issue for anything you believe is exploitable.

What to include: affected component (installer, DACPAC/engine, sender/endpoint scripts,
CI), a reproduction or proof of concept, and the impact as you understand it (e.g. privilege
escalation, secret disclosure, unauthorised remediation execution, approval bypass).

**Response targets:** acknowledgement within 2 UK business days; triage verdict and remediation
plan within 10 business days; coordinated disclosure after a fix ships (we will credit you
unless you ask otherwise).

## Supported versions

| Version | Supported |
|---|---|
| `main` (pre-release) | ✅ current development line — fixes land here |
| Latest tagged release (once v1 ships) | ✅ security fixes |
| Older releases | ❌ upgrade to the latest release |

Until v1 ships, `main` is the only supported line.

## Security posture (the ADR-010 contract, summarised)

The full security model is [docs/adr/ADR-010-security-model.md](docs/adr/ADR-010-security-model.md).
The load-bearing commitments, with anything not built yet marked:

- **Least privilege.** Installing needs sysadmin. `Install-aDBA.ps1 -LeastPrivilege` then runs
  the detection jobs as a disabled, non-sysadmin login that cannot change the action catalogue,
  the configuration or the action queue. Three jobs keep an administrator as owner:
  RemediationWorker, which runs fixes, Housekeeping, which deletes old backup files, and
  RestoreTest, which restores and drops test copies. So does
  Notify on Windows, where Agent runs the sender. Without the switch, every job runs as the
  administrator who installed. Database roles for the sender, the approvals page and report
  readers are included ([details](docs/adr/ADR-010-security-model.md#least-privilege-login-matrix)).
- **Who can change what runs.** The worker executes the SQL held in `adba.action_catalog`. Anyone
  who can write that table or alter aDBA's procedures (`db_owner` and `db_ddladmin` of the aDBA
  database can) can run code as the worker's owner. Treat those as administrator rights. The owner
  of a monitored database cannot: fixes inside it run as that database's `dbo`.
- **Secrets are NEVER stored in the database or the repo.** Webhook URLs, SMTP credentials,
  HMAC keys and tokens live in the OS credential store / local secret files (gitignored) /
  SQL Agent proxy credentials — never in `adba.config`, never committed. CI enforces a
  secret-scan gate on every push.
- **Outbound-only from the SQL engine.** The engine makes no inbound HTTP surface; the
  app is a separate, small service. No `xp_cmdshell`, no
  SQLCLR HTTP, no CLR at all (`TRUSTWORTHY=OFF`; verified in the DACPAC model).
- **Blast-radius controls on every mutation.** Tiered remediation (SAFE_AUTO vs APPROVAL),
  deterministic guards, maintenance windows, reversibility capture, and an append-only audit
  ledger. Corruption is never auto-repaired; session kills are allowlist+guard-gated.
- **The app and approvals.** The app needs a sign-in, locks a name for 15 minutes after five wrong
  passwords from one address, and records who decided or changed a setting. People are `approver`
  (decide, request and cancel changes) or `admin` (also change settings and accept risks). Emailed links are random, single-use, time-limited and
  HMAC-signed, and opening one decides nothing until its button is pressed. The app only
  records decisions and settings; the worker in SQL Server runs the approved fix. What a setting may be is checked in the
  database, and where backups are written can only be changed on the server. It has no TLS of its own, so put a TLS
  reverse proxy in front before other machines use it, and start the page with
  `-ClientAddressHeader X-Forwarded-For` so that wrong passwords lock the visitor's address and not
  everybody's. Limit the request rate in the proxy too: the page serves one request at a time.
- **Encrypted connections.** The scripts encrypt every SQL Server connection and check the
  server's certificate. `-TrustServerCertificate` turns the check off for test servers with a
  self-signed certificate. Connections to the same machine skip the check. The optional
  dbatools route (`-UseDbatools`, `-InstallTools`) follows dbatools' own settings.
- **Fleet trust boundary.** Agent-to-central pushes are HMAC-signed and only accepted from
  registered, approval-gated instances; no standing linked servers. See
  [how the central view is protected](docs/central-view.md#how-it-is-protected).
- **No AI in the execution path.** Detection, thresholds and remediation are deterministic
  (decision D3): no LLM authors or triggers changes to your servers.

See also [TELEMETRY.md](TELEMETRY.md): the product has no phone-home, which removes an entire
class of data-exfiltration surface by construction.
