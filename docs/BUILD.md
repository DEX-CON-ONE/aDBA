# BUILD — aDBA SSDT/DACPAC

How to build the single `aDBA.dacpac` and publish it to a dev database. This is the
SDK-style (`Microsoft.Build.Sql`) project at `sql/aDBA.Database.sqlproj` (ADR-001).

> **Safety:** build/publish only against a **throwaway / `aDBA_dev`** database. Do **not**
> publish a development build over a database that is monitoring real servers. No secrets and no internal IPs belong in this repo: the
> publish profile carries no connection string; pass the instance name on the CLI.

## Prerequisites

- **.NET SDK 6.0+** (`dotnet --version`). The `Microsoft.Build.Sql` SDK is restored from
  NuGet on first build (needs network access for the initial restore).
- **SqlPackage** for publishing:
  `dotnet tool install -g microsoft.sqlpackage` (then ensure `~/.dotnet/tools` is on PATH),
  or use the SqlPackage bundled with SSDT / Azure Data Studio.
- A reachable SQL Server **2019 or 2022** instance with an **empty** target database.

## Build the DACPAC

```sh
dotnet build sql/aDBA.Database.sqlproj -c Release
```

Expected output (zero errors, zero warnings):

```
sql/bin/Release/aDBA.dacpac
```

The artifact name is `aDBA.dacpac` (set via `<AssemblyName>aDBA</AssemblyName>`).

## Publish to a dev database

Create an empty database first, then publish with the profile. Replace the instance name
with your own test instance:

```sh
# 1) create an empty target DB (one-off)
sqlcmd -S "HOST\INSTANCE" -E -Q "IF DB_ID('aDBA_dev') IS NULL CREATE DATABASE [aDBA_dev];"

# 2) publish
sqlpackage /Action:Publish \
  /SourceFile:sql/bin/Release/aDBA.dacpac \
  /Profile:sql/aDBA.publish.xml \
  /TargetServerName:"HOST\INSTANCE" \
  /TargetDatabaseName:aDBA_dev
```

The profile sets `BlockOnPossibleDataLoss=True` and applies the DB-level options from the
model. A **second** publish of the same DACPAC is a no-op delta (only the idempotent
post-deploy runs) — proving the declarative-upgrade seam.

## SQL Server 2019 vs 2022

The project targets **SQL Server 2019** (`Sql150` DSP), so the one DACPAC publishes
cleanly to **both 2019 and 2022** (forward-compatible). No 2022-only features are used
without a version check. To validate 2019 without a live 2019 box, produce a DeployReport against a
2019 target:

```sh
sqlpackage /Action:DeployReport \
  /SourceFile:sql/bin/Release/aDBA.dacpac \
  /Profile:sql/aDBA.publish.xml \
  /TargetServerName:"<your-2019-instance>" \
  /TargetDatabaseName:aDBA_dev \
  /OutputPath:deployreport-2019.xml
```

## Validation status

| Platform | Target | Result | Date |
|----------|--------|--------|------|
| SQL Server 2019 | LocalDB 15.0.4153 (throwaway DB) | ✅ build + publish + idempotent no-op | 2026-06-27 |
| SQL Server 2022 | Developer Edition 16.0.1180.1 (empty database) | ✅ build + publish + idempotent no-op | 2026-06-27 |

Every pull request also publishes the DACPAC to disposable SQL Server 2019, 2022 and 2025 servers and runs the
tSQLt suite against it (see [CI.md](CI.md)).

## Verify DB-level options & seeds after publish

```sql
SELECT  name,
        is_read_committed_snapshot_on,            -- expect 1
        snapshot_isolation_state,                 -- expect 1
        recovery_model_desc,                      -- expect SIMPLE
        is_broker_enabled,                        -- expect 1
        is_trustworthy_on                         -- expect 0
FROM    sys.databases
WHERE   name = 'aDBA_dev';

SELECT * FROM adba.adba_version;          -- one row per installed version
SELECT * FROM dbo.sqlwatch_app_version;   -- the embedded SQLWATCH version
SELECT * FROM adba.config;                -- seeded default keys (no secrets)

-- Vendored SQLWATCH runtime config (Seed.SqlwatchConfig.sql) — required for the engine:
SELECT * FROM dbo.sqlwatch_config_snapshot_type;        -- snapshot types incl id 18 (Checks)
SELECT * FROM dbo.sqlwatch_config;                      -- retention/behaviour keys
SELECT COUNT(*) FROM dbo.sqlwatch_config_performance_counters; -- perf collector allowlist

-- Smoke: the engine now runs and writes a snapshot (no FK error):
EXEC dbo.usp_sqlwatch_internal_process_checks;
SELECT TOP 5 * FROM dbo.sqlwatch_logger_snapshot_header WHERE snapshot_type_id = 18;
```

### Vendored SQLWATCH runtime config seed (`Seed.SqlwatchConfig.sql`)

The embedded SQLWATCH objects need the **runtime reference data** that SQLWATCH ships in its
own post-deploy scripts. Without it `dbo.usp_sqlwatch_internal_process_checks`
fails on the first INSERT into `dbo.sqlwatch_logger_snapshot_header` with
`FOREIGN KEY constraint fk_sqlwatch_logger_snapshot_header_type_id` because
`dbo.sqlwatch_config_snapshot_type` is empty. `sql/Scripts/PostDeploy/Seed.SqlwatchConfig.sql`
seeds the curated subset the **kept** engine/collectors/retention actually use — snapshot
types (the FK target, verbatim from SQLWATCH), `sqlwatch_config` (retention/behaviour keys
read via `ufn_sqlwatch_get_config_value`), the performance-counter allowlist, and the
collector exclusion defaults (system DBs, idle wait types, Agent/DatabaseMail long-query
noise). It runs **before** `Seed.CheckCatalog` (the check catalog wires aDBA checks onto the
engine) and is INSERT-if-missing, so it never overwrites an operator-tuned value on
re-publish. Dropped features (central repository, dashboards/reports, Azure Monitor) are
deliberately **not** seeded.

## What this project contains

- `sql/dbo/`: the embedded, curated SQLWATCH objects (see [VENDORED.md](../VENDORED.md) and [DROP_LIST.md](../DROP_LIST.md))
- `sql/Tables/`, `sql/Programmability/`, `sql/Security/`: aDBA's own objects in the `adba` schema
- `sql/Scripts/Script.PostDeployment.sql` and `PostDeploy/*`: idempotent seed data
