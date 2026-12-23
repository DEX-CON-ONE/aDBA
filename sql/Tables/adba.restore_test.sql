-- adba.restore_test — one row per test restore (adba.usp_test_restore).
--
-- outcome: running  the test has started. A row left in this state by an earlier run means the
--                   run was cut off; the next run drops its copy and marks the row failed.
--          passed   the backup was restored and DBCC CHECKDB found no errors in the copy.
--          failed   see detail.
CREATE TABLE [adba].[restore_test]
(
    [restore_test_id]    BIGINT          IDENTITY (1, 1) NOT NULL,
    [sql_instance]       VARCHAR (32)    NOT NULL,
    [database_name]      NVARCHAR (128)  NOT NULL,
    [backup_finish_date] DATETIME        NULL,
    [backup_path]        NVARCHAR (4000) NULL,
    [size_mb]            BIGINT          NULL,
    [outcome]            NVARCHAR (16)   NOT NULL,
    [started_utc]        DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_restore_test_started_utc] DEFAULT (SYSUTCDATETIME()),
    [restored_utc]       DATETIME2 (3)   NULL,
    [completed_utc]      DATETIME2 (3)   NULL,
    [detail]             NVARCHAR (2000) NULL,
    CONSTRAINT [PK_adba_restore_test] PRIMARY KEY CLUSTERED ([restore_test_id] ASC),
    CONSTRAINT [CK_adba_restore_test_outcome]
        CHECK ([outcome]=N'failed' OR [outcome]=N'passed' OR [outcome]=N'running')
);
GO

CREATE NONCLUSTERED INDEX [IX_adba_restore_test_database]
    ON [adba].[restore_test] ([sql_instance] ASC, [database_name] ASC, [restore_test_id] DESC);
GO
