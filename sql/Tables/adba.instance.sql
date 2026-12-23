-- adba.instance — the servers this central server knows about (ADR-003).
--
-- One row per SQL Server that has sent a summary. A new server arrives with approved = 0: it is
-- listed, but its summaries are not stored and it raises no alerts until an operator approves it
-- (scripts/Set-aDBAFleetServer.ps1). Used only when adba.config 'node_role' is 'central'.
--
-- A server is tied to the key that signed its first summary. Another key cannot report under the
-- same name, so one server cannot pose as another.
--
-- SECURITY (ADR-010): hmac_key_id is the NAME of a key, never the key. Keys are in the receiver's
-- local key file. 'local' is this server reporting on itself, without the network.
CREATE TABLE [adba].[instance]
(
    [sql_instance]           VARCHAR  (32)  NOT NULL,
    [display_name]           NVARCHAR (128) NULL,
    [environment]            NVARCHAR (64)  NULL,
    [node_role]              NVARCHAR (16)  NULL,
    [hmac_key_id]            VARCHAR  (64)  NOT NULL,
    [registered_utc]         DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_instance_registered_utc] DEFAULT (SYSUTCDATETIME()),
    [approved]               BIT            NOT NULL CONSTRAINT [DF_adba_instance_approved] DEFAULT ((0)),
    [approved_utc]           DATETIME2 (3)  NULL,
    [approved_by]            SYSNAME        NULL,
    -- When a summary last arrived, by this server's clock, so a wrong clock elsewhere cannot hide an outage.
    [last_heartbeat_utc]     DATETIME2 (3)  NULL,
    [adba_version]           NVARCHAR (50)  NULL,
    [product_version]        NVARCHAR (64)  NULL,
    [edition]                NVARCHAR (128) NULL,
    -- The machine SQL Server runs on now. On a failover cluster it changes; sql_instance does not.
    [host_name]              NVARCHAR (128) NULL,
    [is_clustered]           BIT            NULL,
    [payload_schema_version] INT            NULL,
    -- NULL = use adba.config 'fleet_stale_after_minutes'.
    [stale_after_minutes]    INT            NULL,
    -- Planned work: no "stopped reporting" alerts until this time.
    [muted_until_utc]        DATETIME2 (3)  NULL,
    [approvals_url]          NVARCHAR (400) NULL,
    -- What adba.usp_fleet_watch last alerted on, so an outage is one alert and not one per run.
    [alert_state]            NVARCHAR (16)  NOT NULL CONSTRAINT [DF_adba_instance_alert_state] DEFAULT (N'ok'),
    [alert_incident_id]      BIGINT         NULL,
    [last_alert_utc]         DATETIME2 (3)  NULL,
    CONSTRAINT [PK_adba_instance] PRIMARY KEY CLUSTERED ([sql_instance] ASC),
    CONSTRAINT [CK_adba_instance_alert_state]
        CHECK ([alert_state]=N'checks_stopped' OR [alert_state]=N'stopped' OR [alert_state]=N'ok'),
    CONSTRAINT [CK_adba_instance_stale_after] CHECK ([stale_after_minutes]>(0))
);
GO

-- One key, one server.
CREATE UNIQUE NONCLUSTERED INDEX [UX_adba_instance_hmac_key_id]
    ON [adba].[instance] ([hmac_key_id] ASC);
GO
