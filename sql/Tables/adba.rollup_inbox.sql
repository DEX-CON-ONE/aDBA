-- adba.rollup_inbox — the receipt log of summaries that reached the central server (ADR-003).
--
-- Correctly signed summaries and what was done with them, at most one row a minute per key and result. The summary itself is kept only
-- while it is the latest (adba.fleet_instance_state). A request with a bad signature never gets
-- this far, so an outsider cannot fill the table.
-- Expired by adba.usp_housekeeping after adba.config 'rollup_inbox_retention_days'.
CREATE TABLE [adba].[rollup_inbox]
(
    [inbox_id]      BIGINT         IDENTITY (1, 1) NOT NULL,
    [received_utc]  DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_rollup_inbox_received_utc] DEFAULT (SYSUTCDATETIME()),
    [key_id]        VARCHAR  (64)  NOT NULL,
    [sql_instance]  VARCHAR  (32)  NULL,
    [generated_utc] DATETIME2 (3)  NULL,
    [payload_bytes] INT            NOT NULL,
    [result]        NVARCHAR (24)  NOT NULL,
    [detail]        NVARCHAR (400) NULL,
    CONSTRAINT [PK_adba_rollup_inbox] PRIMARY KEY CLUSTERED ([inbox_id] ASC),
    CONSTRAINT [CK_adba_rollup_inbox_result]
        CHECK ([result]=N'accepted' OR [result]=N'pending_approval' OR [result]=N'duplicate'
            OR [result]=N'rejected_identity' OR [result]=N'rejected_payload')
);
GO

CREATE NONCLUSTERED INDEX [IX_adba_rollup_inbox_received]
    ON [adba].[rollup_inbox] ([received_utc] ASC) INCLUDE ([key_id], [result]);
GO
