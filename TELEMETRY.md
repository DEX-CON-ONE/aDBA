# TELEMETRY.md — what leaves your network

**Short answer: nothing.** aDBA has **no phone-home**. In writing:

- aDBA sends **no** telemetry, usage data, crash reports, analytics, or "anonymised
  statistics" to Dexteritas Consulting Ltd / SQLOPTIMISE or to any third party.
- aDBA makes **no** outbound network calls except the ones **you explicitly configure**, and
  it contains **no** hidden or hard-coded endpoints.
- Nothing about your servers, databases, workloads, findings, or configuration leaves your
  network unless you deliberately send it.

## The complete list of outbound connections aDBA can make

Every one of these is off until you configure it, and each goes only to a destination you
supply:

| Connection | When it happens | Where it goes |
|---|---|---|
| Notification email (SMTP) | Only if you configure an SMTP host in the sender's local secret store | Your SMTP server |
| Teams / Slack / Discord / pager webhooks | Only if you configure the webhook URL(s) | Your webhook URLs |
| Approval magic-link round-trip | Only if you run the app (`Start-aDBAApp.ps1`) | Your own machine that runs it |
| Installer component downloads (optional First Responder Kit / Ola Hallengren / sp_WhoIsActive) | Only if you opt in to installing those components | The upstream projects' public repositories |

A channel with no configured secret/URL is skipped. There is no default destination for
anything.

## Verifiable, not just promised

- The engine is T-SQL in a DACPAC: it has **no HTTP capability at all** (no CLR, no
  `xp_cmdshell`, `TRUSTWORTHY=OFF` — see [SECURITY.md](SECURITY.md)). Outbound calls exist
  only in the small PowerShell sender/endpoint scripts, which are plain source in this
  repository — grep them.
- The full source is available to you under the licence terms; nothing is shipped as an
  opaque binary service.

## If this ever changes

Any future *optional* feature that transmits anything off-host (for example, an opt-in update
check or an explicit "submit this audit for expert review" action) will be: **off by
default**, consent-gated with a preview of exactly what would be sent, documented in this
file before it ships, and logged locally when used. This file is the contract; a feature not
listed here does not transmit.
