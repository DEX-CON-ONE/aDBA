-- adba.incident — an open issue requiring tracking / a human decision (ADR-008).
--
-- An incident is opened when an APPROVAL-tier remediation is dispatched (or by the escalation
-- router for a serious finding). It carries the human-facing summary + severity and the
-- open/closed lifecycle. Approvals (adba.approval) hang off an incident; the audit ledger
-- (adba.remediation_audit) references the triggering finding, and an APPROVAL dispatch records
-- the incident it opened.
--
-- severity maps to the 4-tier escalation model (ADR-008): Info | Warning | Critical | Emergency.
-- status lifecycle: open -> closed (with closed_utc set). A "resolved" incident is closed.
CREATE TABLE [adba].[incident]
(
    [incident_id]   BIGINT          IDENTITY (1, 1) NOT NULL,
    [sql_instance]  VARCHAR  (32)   NOT NULL,
    [severity]      NVARCHAR (16)   NOT NULL,
    [summary]       NVARCHAR (1000) NOT NULL,
    [status]        NVARCHAR (16)   NOT NULL CONSTRAINT [DF_adba_incident_status]    DEFAULT (N'open'),
    [opened_utc]    DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_incident_opened_utc] DEFAULT (SYSUTCDATETIME()),
    [closed_utc]    DATETIME2 (3)   NULL,
    CONSTRAINT [PK_adba_incident] PRIMARY KEY CLUSTERED ([incident_id] ASC),
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_incident_severity]
        CHECK ([severity]=N'Emergency' OR [severity]=N'Critical' OR [severity]=N'Warning' OR [severity]=N'Info'),
    CONSTRAINT [CK_adba_incident_status]
        CHECK ([status]=N'closed' OR [status]=N'open')
);
GO

CREATE NONCLUSTERED INDEX [IX_adba_incident_instance_status]
    ON [adba].[incident] ([sql_instance] ASC, [status] ASC)
    INCLUDE ([severity], [opened_utc]);
GO
