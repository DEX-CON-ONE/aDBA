# aDBA Stewardship Promise

**Dated: 2026-07-04. Made by Dexteritas Consulting Ltd (trading as SQLOPTIMISE), the licensor
of aDBA.** This is a public, dated commitment about how the free product is run. We wrote it
down because this niche has seen what happens when a free tool's maintainers quietly move the
value behind a paywall — and because "trust us" is not an argument a DBA should accept from a
tool that writes to production.

## The promise, in one paragraph

**aDBA's core is free for internal use — including commercial internal use — forever.** A
for-profit company's DBA team running aDBA on its own servers, in dev, test and production, at
any scale, pays nothing and never will. Every aDBA release additionally becomes plain MIT open
source two years after that release ships. What you cannot do with recent releases is resell
aDBA, redistribute it commercially, or offer aDBA itself as a hosted/managed service — that is
the only restriction, and it expires per release on that release's MIT date.

## What will never move behind a paywall

The free, self-managed product is the complete product, and these stay in it permanently:

- **The full check catalog** — all checks, all domains, including every new check domain we
  add in future releases.
- **Adaptive statistical thresholds** (baselines, dynamic bands, clamps) — not a "pro"
  feature.
- **The full remediation engine** — SAFE_AUTO and APPROVAL tiers, guards, maintenance
  windows, reversibility capture, and the append-only audit ledger.
- **The HMAC magic-link approval workflow** — including multi-approver flows.
- **All notification channels** (Email, Teams, Slack, Discord, pager) and escalation.
- **The zero-config instant audit** (`Invoke-aDBAAudit`) and the installer/config tooling.
- **Safety and correctness updates** — check-catalogue updates, threshold-pack updates, and
  security fixes ship to the free tier first-class, not on a delay.

What we charge for is **service around the tool, never the tool**: support packages with
SLAs, expert review of your audit results, and managed operation of your aDBA estate. Paid
offerings are aimed at what a manager buys (SLAs, a named human, compliance reporting for a
fleet), never at what a DBA needs to do the job.

## The 2-year MIT conversion, explained plainly

aDBA is licensed under **FSL-1.1-MIT** (see [LICENSE.md](LICENSE.md)). That licence contains
an irrevocable "Grant of Future License": **each release automatically becomes available
under the plain MIT licence on the second anniversary of that release being made available.**
No action by us is required, and we could not take it back if we wanted to — it is granted
irrevocably in the licence text itself, release by release.

Three practical consequences:

1. **Built-in escrow.** If Dexteritas Consulting Ltd disappeared tomorrow, every release ever
   shipped is already on a countdown to MIT. The community can fork, and two-year-old aDBA is
   unencumbered open source, forever.
2. **Enterprise legal has a worst case.** If the Fair Source terms are a problem for your
   allowlist, the answer is at most "wait two years" for any given release — or use the
   already-MIT releases.
3. **The restriction is temporary by design.** The Competing Use restriction (no
   reselling/rehosting) only ever applies to the most recent two years of releases.

Note the vendored SQLWATCH engine inside aDBA is **already plain MIT today** — see
[NOTICE.md](NOTICE.md).

## The MSP / consultant question, answered up front

The most common grey zone, stated as the licensor's intended reading so nobody has to
discover it in a dispute:

**Allowed — you are exactly who this tool is for:**

- An MSP, consultancy, or freelance DBA **using aDBA as a tool to serve your clients** —
  installing it on client estates you manage, reading its findings, operating its approval
  queue as part of your general DBA services, configuring it for clients. That is internal
  use in the course of professional services, it is a Permitted Purpose under FSL-1.1-MIT,
  and we consider consultants who deploy aDBA for clients to be friends of the project.

**Not allowed (until a given release's MIT date):**

- **Reselling or commercially redistributing aDBA itself** — rebranded or not.
- **Hosting aDBA as a service** — offering "managed aDBA", "aDBA-as-a-service", or a hosted
  offering whose substance is aDBA, in competition with the licensor's own offerings.
- **Paid customisation-for-resale** — selling a derivative aDBA as your own product.

The line: **selling your expertise with aDBA is encouraged; selling aDBA is not.** Once a
release passes its 2-year MIT date, even those restrictions fall away for that release.

## Accountability

- This document is versioned in the repository; any change to it is public, diffable
  history. Weakening this promise for already-shipped releases is not possible (the licence
  grants are irrevocable per release) and weakening it for future releases would be visible
  here before it affected anyone.
- The licensor of record for the licence, CLA and trademarks is **Dexteritas Consulting Ltd**,
  the registered holding company of SQLOPTIMISE and owner of the aDBA copyright.
- Questions about whether a specific use is permitted: open a GitHub issue (public,
  preferred, so the answer helps the next person) or email the contact in
  [SECURITY.md](SECURITY.md).
