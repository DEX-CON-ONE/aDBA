-- =============================================================================
-- adba.notification_route — canon §3 severity/tier -> channel routing (config-as-data).
-- =============================================================================
-- The escalation matrix (canon §3 / ADR-008) as DATA, not code, so an operator can
-- re-route a tier without a redeploy. One row per (escalation_tier x channel) that should fire for
-- that tier, plus the ack/SLA/throttle behaviour for the tier.
--
-- The consumer (adba.usp_process_notifications) reads this to fan a single notification
-- out to the right channels. A channel listed here but whose SECRET is absent on the
-- sender host is enqueued anyway and SKIPPED at send time (logged) — routing is a DB
-- concern; secret availability is a host concern (ADR-010). Email is the always-available
-- floor; chat/pager channels are best-effort by secret presence.
--
-- Canon §3 default fan-out (seeded by Seed.NotificationRouting.sql):
--   Info      -> (digest only; no immediate channel rows — rolled into the daily digest)
--   Warning   -> EMAIL + chat (TEAMS/SLACK/DISCORD)            ack 4h
--   Critical  -> EMAIL + chat + PAGER (page on-call)           ack 30m, re-page if unacked
--   Emergency -> EMAIL + chat + PAGER + ROLLUP (all + page)    ack 15m, never throttle 1st
--
-- explicit-OR normalized CHECKs (re-publish no-op delta).
CREATE TABLE [adba].[notification_route]
(
    [escalation_tier]   NVARCHAR (16)   NOT NULL,
    [channel]           NVARCHAR (16)   NOT NULL,
    -- Page a human for this (tier,channel)? (canon §3 "Human-DBA escalation?").
    [is_human_priority] BIT             NOT NULL CONSTRAINT [DF_adba_route_human] DEFAULT ((0)),
    -- Require an explicit ack via the magic-link endpoint?
    [ack_required]      BIT             NOT NULL CONSTRAINT [DF_adba_route_ack] DEFAULT ((0)),
    -- Ack SLA in minutes (canon §3 Ack/SLA). NULL = no SLA (Info/Warning FYI).
    [ack_sla_minutes]   INT             NULL,
    -- Dedup throttle window in minutes: suppress a repeat with the same dedup_key inside
    -- this window. 0/NULL = no throttle (the consumer NEVER throttles a first Emergency
    -- regardless of this value — that rule is hard-coded, canon §3 / ADR-008).
    [throttle_minutes]  INT             NULL,
    -- Re-fire even if deduped after this many minutes (canon §3 "re-page if unacked 30m" /
    -- "re-alert every 12h"). NULL = never re-fire on its own.
    [refire_minutes]    INT             NULL,
    [enabled]           BIT             NOT NULL CONSTRAINT [DF_adba_route_enabled] DEFAULT ((1)),
    CONSTRAINT [PK_adba_notification_route] PRIMARY KEY CLUSTERED ([escalation_tier] ASC, [channel] ASC),
    CONSTRAINT [CK_adba_route_tier]
        CHECK ([escalation_tier]=N'Emergency' OR [escalation_tier]=N'Critical' OR [escalation_tier]=N'Warning' OR [escalation_tier]=N'Info'),
    CONSTRAINT [CK_adba_route_channel]
        CHECK ([channel]=N'EMAIL' OR [channel]=N'TEAMS' OR [channel]=N'SLACK'
            OR [channel]=N'DISCORD' OR [channel]=N'ROLLUP' OR [channel]=N'PAGER')
);
GO
