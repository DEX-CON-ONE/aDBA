# Contributing to aDBA

Thanks for wanting to contribute. aDBA writes to production SQL Servers, so the bar for
correctness and safety is deliberately high — this document tells you exactly what the gates
are so you can pass them first try.

## 1. Sign the CLA (once)

All contributions require a signed Contributor License Agreement — see [CLA.md](CLA.md)
(individual and entity terms; short, Apache-derived). Sign by commenting
`I have read the CLA Document and I hereby sign the CLA` on your first pull request. Why we
need one is explained honestly at the top of the CLA itself; the project's licence is
FSL-1.1-MIT ([LICENSE.md](LICENSE.md), [STEWARDSHIP.md](STEWARDSHIP.md)).

## 2. Workflow

- **Branch from `main`**, named `feat/<topic>`, `fix/<topic>` or `docs/<topic>`.
- **One logical change per PR.** Small PRs merge fast; kitchen-sink PRs stall.
- **Read first:** skim [AGENTS.md](AGENTS.md) (house conventions and a map of the repo), [QUICKSTART.md](QUICKSTART.md),
  and the relevant `docs/adr/` records before changing behaviour an ADR governs.
- Reference the issue you are addressing in the PR description.
- **Never commit secrets** — no connection strings, tokens, webhook URLs, hostnames of real
  instances. Local secret files (e.g. `notify.secrets.json`) are gitignored; keep them that way.

## 3. CI gates (all four must be green)

Every PR runs `.github/workflows/ci.yml`:

| Gate | What it does | Run it locally |
|---|---|---|
| **Build DACPAC** | `dotnet build sql/aDBA.Database.sqlproj -c Release` (Microsoft.Build.Sql; needs the .NET 8 SDK/runtime) | same command |
| **Secret scan** | High-signal secret patterns over all tracked files | `pwsh -File scripts/secure/Invoke-SecretScanGate.ps1` |
| **PSScriptAnalyzer** | PSSA with the repo's `PSScriptAnalyzerSettings.psd1` | `pwsh -File scripts/secure/Invoke-PSScriptAnalyzerGate.ps1` |
| **tSQLt suite** | Full unit-test suite on SQL Server 2019, 2022 and 2025, in containers and on Windows | `pwsh -File tests/sql/Invoke-tSQLtSuite.ps1` (needs a disposable instance) |

CI is the arbiter for PSSA findings (local analyzer versions can differ). See
[docs/CI.md](docs/CI.md) for details.

## 4. PowerShell rules of the house (learned the hard way)

Each of these has caused a real failure in this repo. PRs that reintroduce
them will be bounced:

1. **Returning `DataTable`/`byte[]` from a function: use the comma-return** (`return ,$dt`).
   PowerShell unrolls them in the pipeline otherwise — a `DataTable` comes back as loose
   `DataRow`s, a `byte[]` degrades to `Object[]`.
2. **Cast at call sites when a typed array matters:** `[byte[]]$hash = ...` — a `byte[]`
   that has silently become `Object[]` will corrupt HMAC/token-hash comparisons downstream.
3. **Generic collections: use `[System.Collections.Generic.List[T]]::new()`, never
   `New-Object System.Collections.Generic...`.** `New-Object` returns a PSObject-wrapped
   list, and `@($wrappedList)` throws `ArgumentException: Argument types do not match` (on
   both PS 5.1 and pwsh 7). A Pester regression guard enforces this.
4. **Never name a parameter `-Db`** (or any prefix of `Debug`). Under `[CmdletBinding()]`,
   `-Db` is ambiguous with `-Debug`'s alias and only blows up on connected runs — PSSA will
   not catch it.
5. **Never pipe a long-running script through `Select-Object -First N`** — it kills the
   pipeline (and the installer) mid-run. Redirect to a file instead.
6. **Secrets by reference only:** scripts take `-SqlCredential`/secret-store lookups; never
   accept or print plaintext secrets, and never pass passwords on a visible command line.

## 5. SQL / SSDT rules of the house

- **Idempotent everything.** Seeds are `MERGE`-able on stable unique names; a second DACPAC
  publish must be a true no-op delta. Write CHECK constraints in **explicit-OR form**, not
  `IN (...)` — DacFx normalises `IN` and produces perpetual drop/create churn.
- **No enforced FKs where tSQLt.FakeTable must work** — use logical references + comments
  (house style; see existing `adba.*` tables).
- **Append-only contracts stay append-only** (`adba.remediation_audit` and friends): new
  columns nullable-or-defaulted, INSERT-time only.
- **Vendored SQLWATCH objects** (`sql/dbo/`, `dbo.sqlwatch_*`): treat as vendored — record
  any deviation from upstream in [VENDORED.md](VENDORED.md) and keep aDBA-owned logic in the
  `adba` schema.
- **Safety invariants are non-negotiable:** deterministic only (no AI in the engine),
  no secrets in the database (ADR-010), every mutation guarded/windowed/audited (ADR-005).
  Changes that weaken a guard, widen SAFE_AUTO, or touch the approval path get extra
  scrutiny and usually need an ADR update.
- **Add tSQLt tests** for engine changes — the suite runs on every PR, and untested engine
  logic is where bugs have come from.

## 6. Docs

Behavioural changes update the matching doc in the same PR (`docs/`, ADRs, QUICKSTART,
README). Decision records are immutable history — supersede, don't rewrite accepted decisions.

## 7. Questions

Open a GitHub issue (preferred, public) or see [SECURITY.md](SECURITY.md) for the private
security channel and contact details.
