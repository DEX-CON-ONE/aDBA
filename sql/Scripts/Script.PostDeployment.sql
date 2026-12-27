/*
  Post-deployment entry point for the aDBA DACPAC.

  This script runs on EVERY publish (fresh install and upgrade), so everything it
  does MUST be idempotent (MERGE / IF NOT EXISTS). It is the seam ADR-009 needs:
  the declarative schema-compare upgrade handles structure, this handles seed data.

  Fragments are included with SQLCMD :r and execute in order. Keep each fragment
  self-contained and idempotent.
*/

-- Names the publish in adba.catalog_audit. Rows the seeds add are not recorded there; a shipped
-- value they change is.
EXEC sys.sp_set_session_context @key = N'adba_actor', @value = N'aDBA publish';
GO
:r .\PostDeploy\Seed.Versions.sql
:r .\PostDeploy\Seed.Config.sql
-- Vendored SQLWATCH runtime config (snapshot types, config, perf counters, exclusions).
-- MUST run before Seed.CheckCatalog: the check catalog wires aDBA checks onto the SQLWATCH
-- engine, and the engine cannot insert a snapshot header until sqlwatch_config_snapshot_type
-- is populated (FK fk_sqlwatch_logger_snapshot_header_type_id).
:r .\PostDeploy\Seed.SqlwatchConfig.sql
:r .\PostDeploy\Seed.BaselineMetric.sql
:r .\PostDeploy\Seed.RemediationEngine.sql
-- Latest-CU reference MUST run before Seed.CheckCatalog: check M1 (CU currency)
-- reads adba.cu_reference through adba.ufn_cu_lag.
:r .\PostDeploy\Seed.CuReference.sql
:r .\PostDeploy\Seed.CheckCatalog.sql
:r .\PostDeploy\Seed.NotificationRouting.sql
-- CM-2/CM-3a (ADR-013): impact-classification stamp on the existing action_catalog rows +
-- reserved change-management config keys. Must run AFTER Seed.RemediationEngine.sql (the
-- action_catalog rows must already exist for the UPDATE to have anything to stamp).
:r .\PostDeploy\Seed.ChangeManagement.sql
GO
EXEC sys.sp_set_session_context @key = N'adba_actor', @value = NULL;
GO
