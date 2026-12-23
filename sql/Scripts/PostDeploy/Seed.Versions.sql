/*
  Seed.Versions.sql — idempotent seed of the two append-only version rows.
  Included by Script.PostDeployment.sql via :r. Safe to run repeatedly:
  the MERGE inserts each version once and never duplicates or updates it, so
  adba.adba_version is the upgrade history of an install.

  For a release, change the version here and in the tSQLt test
  [test adba_version seeded]. Rows of earlier versions stay in existing installs.
*/

-- aDBA layer version --------------------------------------------------------
MERGE [adba].[adba_version] AS tgt
USING (VALUES
        (N'1.0.0', N'First release.')
      ) AS src ([version], [notes])
    ON tgt.[version] = src.[version]
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([version], [notes]) VALUES (src.[version], src.[notes]);

-- Embedded-subset (vendored SQLWATCH) provenance ----------------------------
-- Records the upstream SQLWATCH tag the curated subset was vendored from (VENDORED.md).
-- Real vendored table dbo.sqlwatch_app_version (install_sequence identity, install_date, sqlwatch_version).
MERGE [dbo].[sqlwatch_app_version] AS tgt
USING (VALUES
        (N'4.11.0.576-adba')
      ) AS src ([sqlwatch_version])
    ON tgt.[sqlwatch_version] = src.[sqlwatch_version]
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([install_date], [sqlwatch_version])
    VALUES (SYSDATETIMEOFFSET(), src.[sqlwatch_version]);
GO
