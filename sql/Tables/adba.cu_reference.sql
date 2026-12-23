-- adba.cu_reference — static reference of the LATEST Cumulative Update per supported
-- SQL Server major version, consumed by check M1 (CU currency) via adba.ufn_cu_lag.
--
-- HONEST-DATA CONTRACT (documented in docs/check-catalog-impl.md): this table is a
-- SHIPPED STATIC SEED refreshed with every aDBA release — aDBA makes NO runtime call
-- home and NO claim about CUs released after reference_date. A major version with no
-- row here (or a future version we have not catalogued) evaluates to 0 CUs behind:
-- aDBA says nothing rather than guessing. Operators may maintain their own freshness
-- between releases by editing rows (user_modified=1 protects the edit from the seed,
-- mirroring the check-catalog convention).
--
-- The comparison key is SERVERPROPERTY('ProductUpdateLevel') ('CU25', 'RTM' or NULL),
-- deliberately NOT exact build numbers: update-level strings are stable and readable,
-- and avoid shipping a fragile build-number matrix. SP-era servicing (SQL 2016) has no
-- CU stream — its row carries latest_cu = 0 so it always reads current (GDR-only
-- servicing is out of scope for a CU-currency check).
--
-- CHECK constraints are explicit (normalized) so a re-publish is a true no-op delta
-- (the DacFx churn lesson, mirrors adba.check_meta).
CREATE TABLE [adba].[cu_reference]
(
    -- SERVERPROPERTY('ProductMajorVersion'): 13=2016, 14=2017, 15=2019, 16=2022, 17=2025.
    [product_major]     INT             NOT NULL,
    [product_name]      NVARCHAR (64)   NOT NULL,
    -- Latest shipped CU number at reference_date (0 = version has no CU servicing stream).
    [latest_cu]         INT             NOT NULL,
    [latest_cu_label]   NVARCHAR (16)   NOT NULL,
    -- The date this row's claim was verified (seed refresh date, not the CU release date).
    [reference_date]    DATE            NOT NULL,
    [servicing_note]    NVARCHAR (256)  NULL,
    -- Operator-edited guard: the seed never overwrites a row flagged user_modified=1.
    [user_modified]     BIT             NOT NULL CONSTRAINT [DF_adba_cu_reference_user_modified] DEFAULT ((0)),
    [modified_utc]      DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_cu_reference_modified_utc]  DEFAULT (SYSUTCDATETIME()),
    CONSTRAINT [PK_adba_cu_reference] PRIMARY KEY CLUSTERED ([product_major] ASC),
    CONSTRAINT [CK_adba_cu_reference_latest_cu] CHECK ([latest_cu]>=(0)),
    CONSTRAINT [CK_adba_cu_reference_product_major] CHECK ([product_major]>=(9))
);
GO
