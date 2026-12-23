-- adba.maintenance_window — DB-configured weekly maintenance windows (ADR-005 "Maintenance windows").
--
-- Window-gated SAFE-AUTO actions (action_catalog.requires_window = 1) only fire inside an OPEN
-- window. Requested outside an open window they are DEFERRED (audited outcome 'deferred'), not
-- skipped; if they cannot run before their deadline (e.g. backup RPO breach) the engine escalates
-- rather than letting them silently lapse.
--
-- Matching: a window is OPEN now when (a) enabled, (b) today's day-of-week bit is set in
-- days_of_week, and (c) the current local time-of-day is within [start_time, end_time).
-- Overnight windows (start_time > end_time) wrap past midnight and are handled by the dispatcher.
--
--   * days_of_week : 7-bit mask, bit 0 = Sunday .. bit 6 = Saturday (1..127). Matches the
--                    POWER(2, weekday-1) convention so a single bit test resolves "is today in?".
--   * timezone     : informational note for operators; the engine evaluates against the SERVER's
--                    local time (windows are authored in server-local terms). Stored so a multi-TZ
--                    fleet can document intent; no implicit conversion is performed.
--
-- CHANGE-MANAGEMENT EXTENSION (ADR-013 / CHANGE_MANAGEMENT.md §3.1, D9d):
--   * application_id   : NULL = instance-wide (today's semantics — every pre-existing row
--                        becomes an instance-wide window BY CONSTRUCTION on upgrade).
--                        Non-NULL = the window belongs to one adba.application (logical ref,
--                        no enforced FK — house rule so tSQLt.FakeTable keeps working).
--   * window_type      : 'maintenance' = changes MAY run inside; 'blackout' = changes MUST NOT
--                        run inside (freeze). Blackout beats maintenance at any scope; an app
--                        blackout beats an instance-wide maintenance window.
--                        'quiet' = alerts and repeat pages are held back (instance-wide only). It
--                        says nothing about changes; adba.usp_quiet_start opens a one-off one.
--   * active_from/to_date : one-off / bounded windows. Both NULL = perpetual weekly recurrence
--                        (today's behaviour). Bounds apply to the day the window STARTS; an
--                        overnight window starting on active_to_date keeps its post-midnight
--                        tail (§8.1). For a single dated freeze set days_of_week=127 + range.
--   Evaluated ONLY by adba.ufn_window_resolve (one evaluator — ADR-013 §3.2).
CREATE TABLE [adba].[maintenance_window]
(
    [window_id]      INT            IDENTITY (1, 1) NOT NULL,
    [name]           NVARCHAR (128) NOT NULL,
    -- 7-bit day mask, bit0=Sun .. bit6=Sat. e.g. 0x7F (127) = every day; 0x3E (62) = Mon-Fri.
    [days_of_week]   TINYINT        NOT NULL,
    [start_time]     TIME (0)       NOT NULL,
    [end_time]       TIME (0)       NOT NULL,
    [timezone]       NVARCHAR (64)  NULL,
    -- NULL = instance-wide (today's semantics); non-NULL = scoped to one adba.application.
    [application_id] INT            NULL,
    -- 'maintenance' = changes MAY run inside; 'blackout' = changes MUST NOT (freeze);
    -- 'quiet' = no alerts except Emergency.
    [window_type]    NVARCHAR (16)  NOT NULL CONSTRAINT [DF_adba_maintenance_window_type] DEFAULT (N'maintenance'),
    -- One-off / bounded recurrence (both NULL = perpetual weekly — today's behaviour).
    [active_from_date] DATE         NULL,
    [active_to_date]   DATE         NULL,
    [enabled]        BIT            NOT NULL CONSTRAINT [DF_adba_maintenance_window_enabled]     DEFAULT ((1)),
    [modified_utc]   DATETIME2 (3)  NOT NULL CONSTRAINT [DF_adba_maintenance_window_modified_utc] DEFAULT (SYSUTCDATETIME()),
    [modified_by]    SYSNAME        NOT NULL CONSTRAINT [DF_adba_maintenance_window_modified_by]  DEFAULT (SUSER_SNAME()),
    CONSTRAINT [PK_adba_maintenance_window] PRIMARY KEY CLUSTERED ([window_id] ASC),
    CONSTRAINT [CK_adba_maintenance_window_days] CHECK ([days_of_week]>=(1) AND [days_of_week]<=(127)),
    -- explicit-OR normalized form so a re-publish is a true no-op delta (DacFx churn lesson).
    CONSTRAINT [CK_adba_maintenance_window_type]
        CHECK ([window_type]=N'quiet' OR [window_type]=N'blackout' OR [window_type]=N'maintenance')
);
GO

-- A window name should be unique so config/seed can MERGE on it idempotently.
CREATE UNIQUE NONCLUSTERED INDEX [UX_adba_maintenance_window_name]
    ON [adba].[maintenance_window] ([name] ASC);
GO
