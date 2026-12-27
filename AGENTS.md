# House conventions

Short orientation for anyone changing this repository, whether a person or a coding assistant.
[CONTRIBUTING.md](CONTRIBUTING.md) has the full rules and the CI gates; this page is the map.

## What aDBA is

aDBA is an automated DBA for SQL Server. It watches an instance, explains what it finds, fixes
the safe things inside a maintenance window, and asks a person before doing anything risky.
The engine is T-SQL deployed as one DACPAC. PowerShell installs it, sends notifications and
serves the app.

## Where things are

| Path | What it holds |
|---|---|
| `Install-aDBA.ps1` | The installer and upgrader. Start with [QUICKSTART.md](QUICKSTART.md) |
| `sql/aDBA.Database.sqlproj` | The DACPAC project |
| `sql/Tables`, `sql/Programmability` | aDBA's own objects, in the `adba` schema |
| `sql/Scripts/PostDeploy` | Idempotent seed data: checks, actions, routes, settings |
| `sql/dbo` | Embedded SQLWATCH objects. Treat as vendored; see [VENDORED.md](VENDORED.md) |
| `scripts` | Audit, reports, configuration, notification sender, the app (`Start-aDBAApp.ps1`) |
| `scripts/secure` | The secret-scan and PSScriptAnalyzer gates |
| `tests` | tSQLt suite, Pester tests, browser tests |
| `demo` | A scripted end-to-end demo on a separate `aDBA_demo` database |
| `docs` | Design, decisions and reference. Start with [docs/README.md](docs/README.md) |
| `aDBA-Install.ps1`, `aDBA-Configuration`, `aDBA-Assessment`, `tools` | The older installer, its settings, and helpers. New work belongs in the paths above |

## Rules that matter most

- **Never weaken a safety control quietly.** Guards, tiers, maintenance windows and the approval
  path are governed by [ADR-005](docs/adr/ADR-005-remediation-tiering.md),
  [ADR-008](docs/adr/ADR-008-approval-escalation.md) and
  [ADR-010](docs/adr/ADR-010-security-model.md). Changing them usually needs an ADR update.
- **No secrets, real host names, IP addresses or personal details** in code, docs, tests or
  examples. Use `HOST\INSTANCE` and `example.com`.
- **Deterministic only.** There is no AI in the engine.
- **Every seed and publish is idempotent.** A second publish must change nothing.
- **Tests with every engine change.** Add tSQLt tests to `tests/sql/TestClass.aDBA.sql`.
- **Test only against a disposable instance or database,** never one that is monitoring real servers.
- **Docs change with behaviour,** in the same pull request, and say plainly when something is
  designed but not built.

## Checks to run before a pull request

```pwsh
dotnet build sql/aDBA.Database.sqlproj -c Release
pwsh -File scripts/secure/Invoke-SecretScanGate.ps1
pwsh -File scripts/secure/Invoke-PSScriptAnalyzerGate.ps1
pwsh -File tests/sql/Invoke-tSQLtSuite.ps1 -ServerName 'localhost,1433' -SaPassword '<sa-pw>'
```
