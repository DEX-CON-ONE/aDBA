-- adba.fleet_instance_state — the latest summary from each approved server (ADR-003).
--
-- One row per server, replaced by every new summary. The columns are what a list of servers is
-- sorted and filtered by; summary_json is the whole summary, read by adba.vw_fleet_finding and
-- by the server pages.
CREATE TABLE [adba].[fleet_instance_state]
(
    [sql_instance]             VARCHAR  (32)  NOT NULL,
    [received_utc]             DATETIME2 (3)  NOT NULL,
    -- By the reporting server's clock. A summary is accepted only if this moves forward.
    [generated_utc]            DATETIME2 (3)  NOT NULL,
    [health_score]             INT            NULL,
    [health_grade]             CHAR     (1)   NULL,
    [emergency_count]          INT            NOT NULL,
    [critical_count]           INT            NOT NULL,
    [warning_count]            INT            NOT NULL,
    [info_count]               INT            NOT NULL,
    [checks_evaluated]         INT            NOT NULL,
    [last_check_utc]           DATETIME2 (3)  NULL,
    [pending_approvals]        INT            NOT NULL,
    [fixes_succeeded_24h]      INT            NOT NULL,
    [fixes_failed_24h]         INT            NOT NULL,
    [outbound_pending]         INT            NOT NULL,
    [outbound_oldest_minutes]  INT            NULL,
    [summary_json]             NVARCHAR (MAX) NOT NULL,
    CONSTRAINT [PK_adba_fleet_instance_state] PRIMARY KEY CLUSTERED ([sql_instance] ASC)
);
GO
