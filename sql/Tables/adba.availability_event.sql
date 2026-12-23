-- adba.availability_event — when this instance started or changed place, and where it ran.
--
-- Written by adba.usp_record_availability at the start of every ProcessChecks run. A row is
-- added only when something changed, so the newest row per subject is its current state.
--
--   subject     'instance', or 'group:<name>' for an availability group.
--   event_type  first_seen    first time aDBA looked; not a change
--               restart       SQL Server started again on the same computer
--               failover      SQL Server started on another computer (failover cluster), or this
--                             server became the primary of an availability group
--               role_change   this server stopped being the primary
--   from_value / to_value     computer name, or availability group role.
--   event_time                server-local. For 'instance' it is the SQL Server start time; for a
--                             group it is when aDBA noticed.
CREATE TABLE [adba].[availability_event]
(
    [event_id]     BIGINT         IDENTITY (1, 1) NOT NULL,
    [sql_instance] VARCHAR (32)   NOT NULL,
    [subject]      NVARCHAR (140) NOT NULL,
    [event_type]   NVARCHAR (16)  NOT NULL,
    [from_value]   NVARCHAR (128) NULL,
    [to_value]     NVARCHAR (128) NULL,
    [event_time]   DATETIME2 (0)  NOT NULL,
    [recorded_utc] DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_availability_event_recorded_utc] DEFAULT (SYSUTCDATETIME()),
    CONSTRAINT [PK_adba_availability_event] PRIMARY KEY CLUSTERED ([event_id] ASC),
    CONSTRAINT [CK_adba_availability_event_type]
        CHECK ([event_type]=N'role_change' OR [event_type]=N'failover' OR [event_type]=N'restart' OR [event_type]=N'first_seen')
);
GO

CREATE NONCLUSTERED INDEX [IX_adba_availability_event_subject]
    ON [adba].[availability_event] ([sql_instance] ASC, [subject] ASC, [event_id] DESC);
GO
