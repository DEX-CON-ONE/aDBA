-- adba.change_validation — non-prod validation evidence for a change_request (ADR-013 §5,
-- CHANGE_MANAGEMENT.md §4/§5, D9b, CM-3a landed dark / CM-5a activates it in v1.1).
--
-- An RFC may have several validation runs (retry after a fix, re-run after a waiver is
-- revoked, etc.) — one row per run, not one column on change_request. Landed DARK in v1:
-- zero writers (the validation relay/standalone toolkit is CM-5a/CM-5b, v1.1).
--
-- comparability is copied from adba.app_environment.comparability AT RUN TIME (not a live
-- join) so evidence is honest even if the source env's metadata later drifts or is deleted —
-- HONESTY REQUIRED (design docs): a NULL or stale comparability record renders as
-- "COMPARABILITY UNKNOWN/STALE" on the evidence pack, never silently as a good match.
--
-- change_id / nonprod_app_env_id are LOGICAL references (no enforced FK — house rule so
-- tSQLt.FakeTable keeps working on the parent tables).
CREATE TABLE [adba].[change_validation]
(
    [validation_id]      BIGINT         IDENTITY (1, 1) NOT NULL,
    [change_id]          BIGINT         NOT NULL,       -- logical ref -> adba.change_request
    [nonprod_app_env_id] INT            NOT NULL,       -- logical ref -> adba.app_environment (where it ran)
    [nonprod_audit_ref]  NVARCHAR (128) NULL,           -- instance:audit_id on the NON-PROD instance (rolled up)
    [outcome]            NVARCHAR (16)  NOT NULL,       -- success|failed|blocked
    [duration_ms]        BIGINT         NULL,
    [evidence]           NVARCHAR (MAX) NULL,           -- JSON: before/after, blocking observed, log growth
    [comparability]      NVARCHAR (MAX) NULL,           -- JSON copied from app_environment at run time:
                                                         -- {size_ratio, edition_match, rowcount_ratio} — HONESTY REQUIRED
    [executed_utc]       DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_change_validation_utc] DEFAULT (SYSUTCDATETIME()),
    CONSTRAINT [PK_adba_change_validation] PRIMARY KEY CLUSTERED ([validation_id] ASC),
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_change_validation_outcome]
        CHECK ([outcome]=N'blocked' OR [outcome]=N'failed' OR [outcome]=N'success')
);
GO

CREATE NONCLUSTERED INDEX [IX_adba_change_validation_change]
    ON [adba].[change_validation] ([change_id] ASC)
    INCLUDE ([outcome], [executed_utc]);
GO
