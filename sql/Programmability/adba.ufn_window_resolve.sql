-- =============================================================================
-- adba.ufn_window_resolve — THE window evaluator (ADR-013 §3.2, CM-0/CM-1).
-- =============================================================================
-- Replaces the boolean-only adba.ufn_window_is_open contract (which is now a thin
-- wrapper over this function — ONE evaluator, one set of matching rules). Returns:
--
--   is_open            1 iff a maintenance window matches at the requested scope AND no
--                      matching blackout window is in force.
--   matched_window_id  THE maintenance_window row that matched — this is what dispatch
--                      records into remediation_audit.window_id. Fixes the CM-0 mis-audit:
--                      the old dispatch block recorded the first *enabled* window
--                      (TOP(1) ORDER BY window_id), not the *matching* one.
--   blackout_window_id the blackout row that forced closed (NULL when none). Blackout
--                      beats maintenance at ANY scope; an app blackout beats an
--                      instance-wide maintenance window and vice versa.
--   quiet_window_id    the instance-wide 'quiet' row in force (NULL when none). It never affects
--                      is_open: it holds back alerts, not changes.
--   next_open_utc      next instant a maintenance window at the requested scope OPENS
--                      strictly after @at_local (UTC, converted with the server's CURRENT
--                      offset). Supports v1.1 scheduled_for computation + 'unschedulable'
--                      detection. ADVISORY (§8.1): the authoritative gate is always a
--                      re-resolve at pickup, so DST skew can delay but never mis-fire.
--                      Search horizon 63 days; blackouts are NOT subtracted (documented —
--                      the sweep re-resolves and skips a blacked-out instant).
--
-- PARAMETERS:
--   @at_local        server-local evaluation instant (passed in for testability).
--   @application_id  owning application, NULL = unmanaged/instance-only evaluation.
--   @scope           N'instance' = instance-wide rows only (today's semantics; what an
--                    unmanaged target gets by construction).
--                    N'app'      = the application's OWN maintenance windows; falls back
--                    to instance-wide rows when the app has no enabled maintenance
--                    windows of its own (ADR-013 §3.2 rule 2). With @application_id NULL,
--                    'app' degrades to 'instance'.
--
-- MATCHING RULES (unchanged from ufn_window_is_open, plus the ADR-013 §3.1 columns):
--   * day match: weekday bit (Sun..Sat = bit0..bit6) set in days_of_week. Days are counted from
--     a known Sunday (1900-01-07), because DATEPART(WEEKDAY) depends on the login's language.
--   * same-day window  (start_time <= end_time): start_time <= t < end_time.
--   * overnight window (start_time >  end_time): evening segment on the start day's bit;
--     post-midnight tail on the PREVIOUS day's bit.
--   * date bounds (active_from/to_date) apply to the day the window STARTS — an overnight
--     window starting on active_to_date keeps its post-midnight tail (§8.1). Both NULL =
--     perpetual weekly recurrence (today's behaviour, and every pre-existing row).
--   * app-scoped rows (application_id NOT NULL) are only ever visible to their own
--     application; instance-wide rows are visible to every evaluation.
--
-- Inline TVF, NOT schemabound (tSQLt.FakeTable on adba.maintenance_window must work).
-- Deterministic given @at_local except next_open_utc's local->UTC conversion (current
-- server offset) — callers that need determinism test next_open against the local value.
-- =============================================================================
CREATE FUNCTION [adba].[ufn_window_resolve]
(
    @at_local       DATETIME2 (0),
    @application_id INT,
    @scope          NVARCHAR (24)
)
RETURNS TABLE
AS
RETURN
(
    WITH t AS
    (
        SELECT
            today_bit  = POWER(2, DATEDIFF(DAY, '19000107', @at_local) % 7),
            -- previous day's bit, for the post-midnight tail of an overnight window.
            prev_bit   = POWER(2, DATEDIFF(DAY, '19000106', @at_local) % 7),
            t_now      = CONVERT(TIME(0), @at_local),
            today_date = CONVERT(DATE, @at_local),
            prev_date  = CONVERT(DATE, DATEADD(DAY, -1, @at_local))
    ),
    -- Does the app have ANY enabled maintenance window of its own? (scope fallback rule)
    app_has AS
    (
        SELECT has_app_windows = CASE WHEN @scope = N'app' AND @application_id IS NOT NULL AND EXISTS
            (
                SELECT 1 FROM adba.maintenance_window w
                WHERE w.enabled = 1
                  AND w.window_type = N'maintenance'
                  AND w.application_id = @application_id
            ) THEN 1 ELSE 0 END
    ),
    -- Every enabled window VISIBLE to this evaluation that covers @at_local.
    matching AS
    (
        SELECT w.window_id, w.window_type, w.application_id,
               scope_rank = CASE WHEN w.application_id IS NOT NULL THEN 0 ELSE 1 END
        FROM adba.maintenance_window w
        CROSS JOIN t
        WHERE w.enabled = 1
          AND (w.application_id IS NULL
               OR (@application_id IS NOT NULL AND w.application_id = @application_id))
          AND
          (
            -- same-day window (starts today; date bounds tested on TODAY)
            ( w.start_time <= w.end_time
              AND (w.days_of_week & t.today_bit) = t.today_bit
              AND t.t_now >= w.start_time AND t.t_now < w.end_time
              AND (w.active_from_date IS NULL OR t.today_date >= w.active_from_date)
              AND (w.active_to_date   IS NULL OR t.today_date <= w.active_to_date) )
            -- overnight window, evening segment (starts today) — today's bit + today's date
            OR
            ( w.start_time > w.end_time
              AND (w.days_of_week & t.today_bit) = t.today_bit
              AND t.t_now >= w.start_time
              AND (w.active_from_date IS NULL OR t.today_date >= w.active_from_date)
              AND (w.active_to_date   IS NULL OR t.today_date <= w.active_to_date) )
            -- overnight window, morning tail (STARTED yesterday) — previous day's bit + date
            OR
            ( w.start_time > w.end_time
              AND (w.days_of_week & t.prev_bit) = t.prev_bit
              AND t.t_now < w.end_time
              AND (w.active_from_date IS NULL OR t.prev_date >= w.active_from_date)
              AND (w.active_to_date   IS NULL OR t.prev_date <= w.active_to_date) )
          )
    ),
    -- Any matching enabled blackout (app-scoped or instance-wide) forces closed.
    blackout AS
    (
        SELECT TOP (1) window_id
        FROM matching
        WHERE window_type = N'blackout'
        ORDER BY scope_rank ASC, window_id ASC
    ),
    -- Maintenance rows at the REQUESTED scope: the app's own set when it has one,
    -- else instance-wide rows (also the 'instance' scope by construction).
    maint AS
    (
        SELECT m.window_id
        FROM matching m
        CROSS JOIN app_has ah
        WHERE m.window_type = N'maintenance'
          AND ( (ah.has_app_windows = 1 AND m.application_id = @application_id)
             OR (ah.has_app_windows = 0 AND m.application_id IS NULL) )
    ),
    -- Every maintenance window at the requested scope, and every blackout visible to it, day by day.
    days AS
    (
        SELECT n = lo.n + hi.n - 1      -- from yesterday, whose overnight windows may still be open
        FROM (VALUES (0),(1),(2),(3),(4),(5),(6),(7)) lo(n)
        CROSS JOIN (VALUES (0),(8),(16),(24),(32),(40),(48),(56),(64)) hi(n)
    ),
    span AS
    (
        SELECT w.window_type, x.start_dt,
               end_dt = DATEADD(DAY, CASE WHEN w.start_time > w.end_time THEN 1 ELSE 0 END,
                            CONVERT(DATETIME2(0), CONVERT(DATETIME, dd.day_date) + CONVERT(DATETIME, w.end_time)))
        FROM adba.maintenance_window w
        CROSS JOIN app_has ah
        CROSS JOIN days d
        CROSS JOIN t
        CROSS APPLY (SELECT day_date = DATEADD(DAY, d.n, t.today_date)) dd
        CROSS APPLY (SELECT start_dt = CONVERT(DATETIME2(0),
                            CONVERT(DATETIME, dd.day_date) + CONVERT(DATETIME, w.start_time))) x
        WHERE w.enabled = 1
          AND ( ( w.window_type = N'maintenance'
                  AND ( (ah.has_app_windows = 1 AND w.application_id = @application_id)
                     OR (ah.has_app_windows = 0 AND w.application_id IS NULL) ) )
             OR ( w.window_type = N'blackout'
                  AND (w.application_id IS NULL OR w.application_id = @application_id) ) )
          AND (w.days_of_week & POWER(2, DATEDIFF(DAY, '19000107', dd.day_date) % 7))
              = POWER(2, DATEDIFF(DAY, '19000107', dd.day_date) % 7)
          AND (w.active_from_date IS NULL OR dd.day_date >= w.active_from_date)
          AND (w.active_to_date   IS NULL OR dd.day_date <= w.active_to_date)
    ),
    -- A window opens when it starts, or when a blackout over it ends. A start inside a blackout
    -- opens nothing, so a time returned here is one at which fixes really can run.
    next_open AS
    (
        SELECT TOP (1) next_open_local = c.at_dt
        FROM (SELECT at_dt = s.start_dt FROM span s WHERE s.window_type = N'maintenance'
              UNION ALL
              SELECT s.end_dt FROM span s WHERE s.window_type = N'blackout') c
        WHERE c.at_dt > @at_local
          AND EXISTS (SELECT 1 FROM span m WHERE m.window_type = N'maintenance' AND c.at_dt >= m.start_dt AND c.at_dt < m.end_dt)
          AND NOT EXISTS (SELECT 1 FROM span b WHERE b.window_type = N'blackout' AND c.at_dt >= b.start_dt AND c.at_dt < b.end_dt)
        ORDER BY c.at_dt
    )
    SELECT
        is_open = CONVERT(BIT, CASE WHEN EXISTS (SELECT 1 FROM blackout) THEN 0
                                    WHEN EXISTS (SELECT 1 FROM maint) THEN 1
                                    ELSE 0 END),
        matched_window_id = CASE WHEN EXISTS (SELECT 1 FROM blackout) THEN NULL
                                 ELSE (SELECT TOP (1) m.window_id FROM maint m ORDER BY m.window_id ASC) END,
        blackout_window_id = (SELECT b.window_id FROM blackout b),
        quiet_window_id = (SELECT MIN(m.window_id) FROM matching m
                           WHERE m.window_type = N'quiet' AND m.application_id IS NULL),
        next_open_utc = (SELECT DATEADD(MINUTE,
                                DATEDIFF(MINUTE, SYSDATETIME(), SYSUTCDATETIME()),
                                no.next_open_local)
                         FROM next_open no)
);
GO
