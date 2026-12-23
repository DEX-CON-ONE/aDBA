/*
  Seed.CuReference.sql — idempotent seed of adba.cu_reference, the static latest-CU
  reference that check M1 (CU currency) compares SERVERPROPERTY('ProductUpdateLevel')
  against via adba.ufn_cu_lag. Included by Script.PostDeployment.sql via :r, BEFORE
  Seed.CheckCatalog.sql (the M1 check consumes this table).

  HONEST-DATA CONTRACT: this data is refreshed WITH EVERY aDBA RELEASE and is correct
  as of the reference_date below — aDBA never calls home and never claims knowledge of
  CUs shipped after that date. Sources verified 2026-07-04:
    * SQL Server 2025 (17.x) at CU5, SQL Server 2022 (16.x) at CU25 — checked
      July 2026.
    * SQL Server 2019 (15.x) CU32 = FINAL CU (2025-02-27, KB5054833; mainstream support
      ended 2025-02-28, GDR-only since).
    * SQL Server 2017 (14.x) CU31 = FINAL CU (2022-09-20; GDR-only since).
    * SQL Server 2016 (13.x): SP-era servicing, no CU stream (ProductUpdateLevel NULL)
      → latest_cu 0, always reads current for CU purposes.

  IDEMPOTENT: MERGE on product_major refreshes the shipped reference but NEVER overwrites
  a row an operator has edited (user_modified = 1), mirroring the check-catalog seeds.
*/

SET NOCOUNT ON;
GO

;WITH ref AS (
    SELECT * FROM (VALUES
    -- product_major, product_name, latest_cu, latest_cu_label, reference_date, servicing_note
    (17, N'SQL Server 2025', 5,  N'CU5',  '2026-07-04', N'GA 2025-11-18; CU servicing active'),
    (16, N'SQL Server 2022', 25, N'CU25', '2026-07-04', N'CU servicing active'),
    (15, N'SQL Server 2019', 32, N'CU32', '2026-07-04', N'FINAL CU (2025-02-27, KB5054833); GDR-only since mainstream end 2025-02-28'),
    (14, N'SQL Server 2017', 31, N'CU31', '2026-07-04', N'FINAL CU (2022-09-20); GDR-only'),
    (13, N'SQL Server 2016', 0,  N'SP3',  '2026-07-04', N'SP-era servicing, no CU stream (ProductUpdateLevel NULL); GDR-only')
    ) AS r(product_major, product_name, latest_cu, latest_cu_label, reference_date, servicing_note)
)
MERGE [adba].[cu_reference] AS tgt
USING ref AS src
    ON tgt.product_major = src.product_major
WHEN NOT MATCHED BY TARGET THEN
    INSERT (product_major, product_name, latest_cu, latest_cu_label, reference_date, servicing_note)
    VALUES (src.product_major, src.product_name, src.latest_cu, src.latest_cu_label, src.reference_date, src.servicing_note)
-- refresh the SHIPPED reference unless an operator has edited this row.
WHEN MATCHED AND ISNULL(tgt.user_modified, 0) = 0 THEN
    UPDATE SET tgt.product_name    = src.product_name,
               tgt.latest_cu       = src.latest_cu,
               tgt.latest_cu_label = src.latest_cu_label,
               tgt.reference_date  = src.reference_date,
               tgt.servicing_note  = src.servicing_note,
               tgt.modified_utc    = SYSUTCDATETIME();
GO
