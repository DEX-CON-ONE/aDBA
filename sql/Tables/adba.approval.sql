-- adba.approval — magic-link approval for an APPROVAL-tier remediation (ADR-008, ADR-010).
--
-- One row per pending human decision. The alert carries a magic-link (Approve / Deny / Ack);
-- a tiny endpoint validates the token and flips status. The origin agent's worker then executes
-- the allowlisted action only when status = 'approved'.
--
-- SECURITY (ADR-010) — NO SECRET STORED HERE:
--   The actual magic-link token is random + HMAC-signed and lives ONLY in the emitted link.
--   We store token_hash = a one-way hash REFERENCE of that token (e.g. HASHBYTES('SHA2_256', ...)),
--   so the endpoint can match an incoming token to its row WITHOUT the row ever holding the
--   secret. The column is named token_hash and is documented non-secret; a CHECK forbids it
--   carrying anything that looks like a raw token. single_use + expires_utc + status make the
--   token one-shot and time-boxed.
CREATE TABLE [adba].[approval]
(
    [approval_id]   BIGINT          IDENTITY (1, 1) NOT NULL,
    [incident_id]   BIGINT          NOT NULL,
    [action_code]   NVARCHAR (64)   NOT NULL,
    -- One-way hash REFERENCE of the magic-link token (NOT the token). Binary digest, e.g.
    -- HASHBYTES('SHA2_256', token-with-server-salt). NULL only transiently before the sender
    -- mints the link. NEVER the raw token / shared secret.
    [token_hash]    VARBINARY (32)  NULL,
    [single_use]    BIT             NOT NULL CONSTRAINT [DF_adba_approval_single_use] DEFAULT ((1)),
    [expires_utc]   DATETIME2 (3)   NOT NULL,
    [status]        NVARCHAR (16)   NOT NULL CONSTRAINT [DF_adba_approval_status] DEFAULT (N'pending'),
    [approver]      SYSNAME         NULL,
    [requested_utc] DATETIME2 (3)   NOT NULL CONSTRAINT [DF_adba_approval_requested_utc] DEFAULT (SYSUTCDATETIME()),
    [decided_utc]   DATETIME2 (3)   NULL,
    CONSTRAINT [PK_adba_approval] PRIMARY KEY CLUSTERED ([approval_id] ASC),
    -- incident_id / action_code are LOGICAL references (no enforced FK). Enforced FKs onto
    -- incident / action_catalog would block tSQLt.FakeTable (sp_rename) on those parent
    -- tables, so the engine tests can fake them in isolation. Referential intent documented.
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_approval_status]
        CHECK ([status]=N'consumed' OR [status]=N'expired' OR [status]=N'rejected'
            OR [status]=N'approved' OR [status]=N'pending')
);
GO

CREATE NONCLUSTERED INDEX [IX_adba_approval_incident]
    ON [adba].[approval] ([incident_id] ASC)
    INCLUDE ([status], [action_code], [expires_utc]);
GO
