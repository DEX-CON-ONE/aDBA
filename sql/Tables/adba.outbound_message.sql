-- =============================================================================
-- adba.outbound_message — the channel-neutral outbound notification queue (ADR-007).
-- =============================================================================
-- The notification fabric's durable spool. The ADBA_NOTIFY consumer
-- (adba.usp_process_notifications) turns ADBA_NOTIFY queue items + open incidents /
-- approvals + check alerts into ONE ROW PER (channel x notification), already rendered
-- to the per-channel JSON the signed PowerShell sender posts verbatim. The sender is a
-- DUMB dispatcher: it drains rows, posts to the channel, and records exec_status — it
-- does NO routing or rendering (ADR-007: "all rendering happens at enqueue time").
--
-- WHY a dedicated aDBA table (not the vendored varchar action_exec queue): we need typed
-- columns for severity / tier / dedup_key / retry bookkeeping and the rendered payload,
-- plus an index to drain pending rows cheaply. The vendored dbo.sqlwatch_meta_action_queue
-- remains the INGRESS seam (ADBA_NOTIFY items land there); this is the per-channel EGRESS
-- spool the sender reads.
--
-- SECURITY (ADR-010): NO SECRETS HERE. rendered_payload is the channel BODY (HTML / card /
-- block JSON) and may embed a magic-LINK, but never the SMTP creds, the webhook URL, or the
-- HMAC signing key — those live only in the sender's local secret store. The magic-link
-- token itself is minted by the sender at send time (the token's hash, not the token, is
-- written to adba.approval); rendered_payload carries a {{APPROVE_URL}} / {{DENY_URL}} /
-- {{ACK_URL}} placeholder the sender substitutes after minting. So even the spooled body
-- never holds a live token at rest.
--
-- dedup_key is the (instance+check+object[+tier]) dedup/flap key (canon §3): the consumer
-- refuses to enqueue a second pending/sent row with the same dedup_key inside the throttle
-- window — EXCEPT a first Emergency, which is never throttled (ADR-008).
CREATE TABLE [adba].[outbound_message]
(
    [outbound_id]       BIGINT          IDENTITY (1, 1) NOT NULL,
    [sql_instance]      VARCHAR  (32)   NOT NULL,
    -- Target channel for THIS row. ROLLUP = fleet rollup push (ADR-003); PAGER = on-call page.
    [channel]           NVARCHAR (16)   NOT NULL,
    -- 4-tier escalation model (canon §3 / ADR-008).
    [severity]          NVARCHAR (16)   NOT NULL,
    [escalation_tier]   NVARCHAR (16)   NOT NULL,
    -- Logical source linkage (no enforced FK — see note below): the incident / approval /
    -- check this notification is about. Any may be NULL (e.g. a pure digest row).
    [incident_id]       BIGINT          NULL,
    [approval_id]       BIGINT          NULL,
    [canon_ref]         VARCHAR  (8)    NULL,
    -- Dedup / flap key: instance+check+object(+tier). The consumer collapses repeats.
    [dedup_key]         NVARCHAR (256)  NOT NULL,
    -- Channel-neutral core (ADR-007): the product's voice, channel-agnostic.
    [subject]           NVARCHAR (400)  NOT NULL,
    [body_md]           NVARCHAR (MAX)  NULL,
    -- The per-channel JSON the sender posts verbatim (Email HTML / Teams Adaptive Card /
    -- Slack Block Kit / Discord embed). Rendered at enqueue time. May contain magic-link
    -- PLACEHOLDERS ({{APPROVE_URL}} etc.) the sender fills after minting the token.
    [rendered_payload]  NVARCHAR (MAX)  NULL,
    -- Send lifecycle: pending -> sending -> sent | failed | skipped(no-secret) | suppressed(dedup)
    -- | expired (undelivered for too long, reported in the summary row rolled_into_id).
    [exec_status]       NVARCHAR (16)   NOT NULL CONSTRAINT [DF_adba_outbound_exec_status] DEFAULT (N'pending'),
    [retry_count]       SMALLINT        NOT NULL CONSTRAINT [DF_adba_outbound_retry_count] DEFAULT ((0)),
    [last_error]        NVARCHAR (MAX)  NULL,
    -- Ack / SLA bookkeeping (canon §3): when a human acknowledged, and the SLA deadline by
    -- which an ack/work must happen (set from the tier). The escalation tick reads these.
    [ack_required]      BIT             NOT NULL CONSTRAINT [DF_adba_outbound_ack_required] DEFAULT ((0)),
    [acknowledged_utc]  DATETIME2 (3)   NULL,
    [acknowledged_by]   SYSNAME         NULL,
    [sla_deadline_utc]  DATETIME2 (3)   NULL,
    -- Digest grouping: Info rows are batched into a daily digest. NULL until rolled up.
    [digest_batch]      DATE            NULL,
    [created_utc]       DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_outbound_created_utc] DEFAULT (SYSUTCDATETIME()),
    [sent_utc]          DATETIME2 (3)   NULL,
    -- When the sender claimed the row; a claim older than 15 minutes means the sender died.
    [claimed_utc]       DATETIME2 (3)   NULL,
    -- Earliest next try after a failure (the delay doubles up to an hour).
    [next_attempt_utc]  DATETIME2 (3)   NULL,
    -- For an 'expired' row: outbound_id of the summary that reports it.
    [rolled_into_id]    BIGINT          NULL,
    CONSTRAINT [PK_adba_outbound_message] PRIMARY KEY CLUSTERED ([outbound_id] ASC),
    -- incident_id / approval_id / canon_ref are LOGICAL references (no enforced FK): an
    -- enforced FK onto adba.incident / adba.approval would block tSQLt.FakeTable (sp_rename)
    -- on those parents, and the spool must survive incident/approval pruning. Intent documented.
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_outbound_channel]
        CHECK ([channel]=N'EMAIL' OR [channel]=N'TEAMS' OR [channel]=N'SLACK'
            OR [channel]=N'DISCORD' OR [channel]=N'ROLLUP' OR [channel]=N'PAGER'),
    CONSTRAINT [CK_adba_outbound_severity]
        CHECK ([severity]=N'Emergency' OR [severity]=N'Critical' OR [severity]=N'Warning' OR [severity]=N'Info'),
    CONSTRAINT [CK_adba_outbound_tier]
        CHECK ([escalation_tier]=N'Emergency' OR [escalation_tier]=N'Critical' OR [escalation_tier]=N'Warning' OR [escalation_tier]=N'Info'),
    CONSTRAINT [CK_adba_outbound_exec_status]
        CHECK ([exec_status]=N'pending' OR [exec_status]=N'sending' OR [exec_status]=N'sent'
            OR [exec_status]=N'failed' OR [exec_status]=N'skipped' OR [exec_status]=N'suppressed'
            OR [exec_status]=N'expired')
);
GO

-- Drain index: the sender claims pending rows oldest-first; the dedup probe matches on
-- (sql_instance, dedup_key) among still-live rows.
CREATE NONCLUSTERED INDEX [IX_adba_outbound_pending]
    ON [adba].[outbound_message] ([exec_status] ASC, [created_utc] ASC)
    INCLUDE ([channel], [severity], [escalation_tier], [retry_count]);
GO

CREATE NONCLUSTERED INDEX [IX_adba_outbound_dedup]
    ON [adba].[outbound_message] ([sql_instance] ASC, [dedup_key] ASC, [channel] ASC)
    INCLUDE ([exec_status], [escalation_tier], [created_utc]);
GO

CREATE NONCLUSTERED INDEX [IX_adba_outbound_rolled_into]
    ON [adba].[outbound_message] ([rolled_into_id] ASC)
    INCLUDE ([canon_ref], [created_utc]);
GO
