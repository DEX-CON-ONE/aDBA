-- adba.risk_acceptance — "we know, and we accept it until this date".
--
-- For a finding that is a decision and not a fault: an old certificate on a test server, mixed
-- authentication that an application needs. While an acceptance is active its check
--   * is left out of the open findings and the score (adba.usp_health_report), which lists it
--     as accepted with the reason, the person and the end date, so it is never simply missing
--   * sends no alert and proposes no fix (adba.usp_process_alerts, usp_process_remediations)
-- The check keeps running. A finding accepted as a warning counts again while it is critical. When the acceptance ends, a problem that is still there comes back.
--
-- Written by adba.usp_risk_accept and adba.usp_risk_revoke. Rows are kept as the record.
-- An acceptance is for one check_id: where a check runs per database, for one database.
CREATE TABLE [adba].[risk_acceptance]
(
    [acceptance_id] BIGINT         IDENTITY (1, 1) NOT NULL,
    [check_id]      BIGINT         NOT NULL,          -- logical ref -> dbo.sqlwatch_config_check
    [canon_ref]     VARCHAR (8)    NOT NULL,
    [check_name]    NVARCHAR (256) NULL,
    [reason]        NVARCHAR (1000) NOT NULL,
    [accepted_by]   SYSNAME        NOT NULL,
    [accepted_utc]  DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_risk_acceptance_accepted_utc] DEFAULT (SYSUTCDATETIME()),
    [expires_utc]   DATETIME2 (3)  NOT NULL,
    -- WARNING or CRITICAL: how bad it was when accepted. If it gets worse than that, it counts again.
    [accepted_status] VARCHAR (50) NULL,
    [revoked_by]    SYSNAME        NULL,
    [revoked_utc]   DATETIME2 (3)  NULL,
    CONSTRAINT [PK_adba_risk_acceptance] PRIMARY KEY CLUSTERED ([acceptance_id] ASC),
    CONSTRAINT [CK_adba_risk_acceptance_dates] CHECK ([expires_utc]>[accepted_utc])
);
GO

CREATE NONCLUSTERED INDEX [IX_adba_risk_acceptance_check]
    ON [adba].[risk_acceptance] ([check_id] ASC, [expires_utc] DESC)
    INCLUDE ([revoked_utc]);
GO
