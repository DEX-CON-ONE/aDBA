-- aDBA-owned schema. All aDBA layer objects live here (ARCHITECTURE §4, ADR-001).
-- Vendored, curated SQLWATCH objects keep their original dbo.sqlwatch_* names.
-- Dependency direction is adba -> dbo only; never dbo -> adba.
CREATE SCHEMA [adba] AUTHORIZATION [dbo];
GO
