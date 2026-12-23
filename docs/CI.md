# CI — aDBA build and tSQLt pipeline

The GitHub Actions workflow `.github/workflows/ci.yml` is the continuous-integration
gate. It runs on every **pull request** and on **push to `main`**, and is the merge bar
for the SSDT/DACPAC project.

## What runs (gates)

| Job | Gate | Fails the build when |
|---|---|---|
| **Static checks** | Secret-scan (`scripts/secure/Invoke-SecretScanGate.ps1`) | Any high-signal secret (provider key, private key, assigned password/secret/token literal, Slack/GitHub token) is found in a tracked file. |
| **Static checks** | PSScriptAnalyzer (`scripts/secure/Invoke-PSScriptAnalyzerGate.ps1`) | Any Error/Warning-severity finding in maintained PowerShell (`scripts/secure/**`, `tests/**`, future code). |
| **Build DACPAC** | `dotnet build sql/aDBA.Database.sqlproj -c Release` | Any build error **or T-SQL warning** — the sqlproj sets `TreatTSqlWarningsAsErrors=True`, so a warning is an error. Also fails if `aDBA.dacpac` is not produced. |
| **tSQLt suite** | Publish + tSQLt (`tests/sql/Invoke-tSQLtSuite.ps1`) | The DACPAC fails to publish to a clean SQL Server 2019, 2022 or 2025 container, tSQLt fails to install, **any tSQLt test fails**, or no tests run. |
| **Windows** | Same suite, then `tests/windows/Invoke-WindowsInstallTest.ps1`, on SQL Server 2019, 2022 and 2025 for Windows | An install with Windows authentication fails, an Agent job step fails, or the Notify job does not deliver an alert to the test mail server and webhook. |
| **PowerShell tests** | Pester 4.10.1 (`tests/*.Tests.ps1`) in PowerShell 7 on Linux and Windows, and in Windows PowerShell 5.1 | Any test fails, or none run. |
| **Central view** | Three real instances (`tests/sql/Invoke-CentralViewTest.ps1`) | A summary, a refusal, a stopped-server alert or a recovery does not behave as [described](central-view.md), with SQL Server 2022 as the central server and 2022 and 2019 reporting to it. |
| **Central view (Windows)** | The same cases on two Windows instances, then `tests/windows/Invoke-WindowsCentralViewTest.ps1` | The guide's certificate steps, HTTPS without a proxy, sending by the scheduled job, or the key file's permissions do not work. |
| **Browser tests** | Playwright (`tests/browser/`) against the real approval endpoint, in its own workflow (`browser-tests.yml`) | The endpoint does not start, or any test fails. |

All of these are required; a red gate blocks the PR.

## Releases

Every run also builds the release zip with `tools/New-ReleasePackage.ps1`, and the Windows jobs
install from that zip, not from the repository. To release:

1. Set the version in `sql/Scripts/PostDeploy/Seed.Versions.sql` and in its test in
   `tests/sql/TestClass.aDBA.sql`, and merge.
2. Push a tag with the same version, such as `v1.0.0`. The build stops if the two differ.
3. When every job passes, a draft release appears with the zip and its checksum. Check it, then
   publish it. A version with a hyphen, such as `v1.0.0-rc.1`, is marked as a pre-release.

All jobs run on GitHub-hosted runners, with credentials made up for the run. Keep it that way: in a
public repository anyone can open a pull request that edits a workflow, so a self-hosted runner
would run a stranger's code on your machine.

### Running the browser tests locally

You need Docker, PowerShell 7, the .NET SDK, `sqlpackage` and Node.js, and a built DACPAC
([BUILD.md](BUILD.md)). From the repository root:

```bash
export RUN_DIR=$PWD/.browser-test && mkdir -p "$RUN_DIR" && chmod 700 "$RUN_DIR"
printf 'T1!%s' "$(openssl rand -hex 16)" > "$RUN_DIR/sa-password.txt"
openssl rand -hex 16 > "$RUN_DIR/approver-password.txt"
printf '{"hmac":{"signingKey":"%s"}}' "$(openssl rand -hex 32)" > "$RUN_DIR/notify.secrets.json"
docker run -d --name adba-browser-test -p 127.0.0.1:14333:1433 -e ACCEPT_EULA=Y \
  -e MSSQL_SA_PASSWORD="$(cat "$RUN_DIR/sa-password.txt")" mcr.microsoft.com/mssql/server:2022-latest
pwsh ./tests/browser/Start-TestEndpoint.ps1 -RunDir "$RUN_DIR" -SqlInstance localhost,14333 -Database aDBA_BrowserTest
cd tests/browser && npm ci && npx playwright install chromium
SECRETS_DIR="$RUN_DIR" APPROVAL_BASE_URL=http://localhost:9001 npx playwright test
```

## The tSQLt job in detail

The `tsqlt` job brings up a disposable **SQL Server** service container for each version
(`mcr.microsoft.com/mssql/server:2019-latest`, `2022-latest` and `2025-latest`, `ACCEPT_EULA=Y`, Developer edition) and:

1. downloads the build artifact `aDBA.dacpac` from the `build-dacpac` job;
2. installs `sqlpackage` (dotnet global tool) and `sqlcmd` (mssql-tools18);
3. waits for the container to pass its health check;
4. runs `tests/sql/Invoke-tSQLtSuite.ps1`, which:
   - creates a throwaway database and **publishes the DACPAC** into it (using the
     repo publish profile `sql/aDBA.publish.xml`);
   - enables **CLR on the disposable test instance only** and installs tSQLt
     (official `tsqlt.org` distribution; tSQLt does not publish GitHub Releases).
     The **product model stays no-CLR / `TRUSTWORTHY OFF`** — one of the tests asserts
     exactly that on the published database;
   - loads the aDBA test class (`tests/sql/TestClass.aDBA.sql`);
   - runs `tSQLt.RunAll`, writes JUnit-style results to `tSQLt.results.xml`, and exits
     non-zero on any failed/errored test;
   - runs the end-to-end script, the notification sender test, and
     `Invoke-LeastPrivilegeTest.ps1`, which checks that the job login and the database roles can do
     their work and nothing more.

### The sa password

The container reads `MSSQL_SA_PASSWORD` from the repo secret of the same name, falling
back to a throwaway default if the secret is not set, so CI works on a fresh fork without
any setup. The instance is disposable and never reachable outside the job. To use a custom
password, add an Actions secret named **`MSSQL_SA_PASSWORD`** (must meet SQL Server
complexity rules).

## tSQLt tests

`tests/sql/TestClass.aDBA.sql` defines the `[aDBA]` test class:

- **schema and core objects exist** — `adba` schema + `adba.adba_version`, `adba.config`,
  `dbo.sqlwatch_app_version`.
- **config seeds expected non-secret keys** — `adba.config` contains the expected
  seeded keys and no row is flagged `is_secret_ref <> 0`.
- **database is no-CLR and trustworthy off** — `is_trustworthy_on = 0` and no CLR
  assemblies from the aDBA model (tSQLt's own harness assembly excluded).
- **adba_version seeded** — a version row is present.

## Running the gates locally

```pwsh
# Build (warnings = errors)
dotnet build sql/aDBA.Database.sqlproj -c Release

# Static gates
pwsh -File scripts/secure/Invoke-SecretScanGate.ps1
pwsh -File scripts/secure/Invoke-PSScriptAnalyzerGate.ps1

# Full tSQLt suite against any reachable disposable instance
pwsh -File tests/sql/Invoke-tSQLtSuite.ps1 -ServerName 'localhost,1433' -SaPassword '<sa-pw>'
```

## Notes / known limitations

- **PSScriptAnalyzer baseline.** Older PowerShell (`aDBA-Install.ps1`,
  `tools/**`, `tests/Verify-Install.Tests.ps1`) is excluded from the analyzer gate via a
  documented baseline in the gate script.
  Trim that baseline as those files are cleaned up.
- **Style rules.** `scripts/secure/PSScriptAnalyzerSettings.psd1` excludes purely-stylistic
  rules (e.g. `PSAvoidUsingWriteHost`) — console output is intentional in these CLI tools.
  Correctness/security rules still gate.
- **SDK pin.** The SSDT SDK is pinned in the sqlproj (`Microsoft.Build.Sql/2.2.0`),
  so CI and local builds resolve the same toolchain.
