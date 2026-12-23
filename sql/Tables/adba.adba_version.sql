-- adba.adba_version — append-only version history for the aDBA layer (S45, ADR-009).
-- One row per applied aDBA version; never UPDATE/DELETE. The current version is
-- the row with the greatest applied_utc. Seeded idempotently by the post-deploy
-- MERGE (sql/Scripts/PostDeploy/Seed.Versions.sql).
CREATE TABLE [adba].[adba_version]
(
    [version_id]  INT             IDENTITY (1, 1) NOT NULL,
    [version]     NVARCHAR (50)   NOT NULL,
    [applied_utc] DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_version_applied_utc] DEFAULT (SYSUTCDATETIME()),
    [applied_by]  SYSNAME         NOT NULL CONSTRAINT [DF_adba_version_applied_by]  DEFAULT (SUSER_SNAME()),
    [notes]       NVARCHAR (4000) NULL,
    CONSTRAINT [PK_adba_version]  PRIMARY KEY CLUSTERED ([version_id] ASC),
    CONSTRAINT [UQ_adba_version_version] UNIQUE NONCLUSTERED ([version] ASC)
);
GO
