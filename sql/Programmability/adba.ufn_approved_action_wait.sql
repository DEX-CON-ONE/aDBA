-- =============================================================================
-- adba.ufn_approved_action_wait — must this queued fix wait for its maintenance window?
-- =============================================================================
-- An approval says WHAT may run. The maintenance window says WHEN. An action whose catalog
-- row has requires_window = 1 therefore waits for a window after a human approves it. An automatic
-- fix is dispatched inside a window, but waits too if that window closes before the worker reaches
-- it. One evaluator for every caller: the worker (the authoritative gate, at
-- pickup), adba.usp_approval_decide and the approvals page (to say when it will run) and
-- adba.usp_health_report (a waiting fix is not a stuck one).
--
-- INPUTS:
--   @action_exec   the ADBA_REMEDIATE / ADBA_NOTIFY descriptor (action_code, approval_id, params).
--   @sql_instance  the instance the action targets.
--   @at_local      server-local evaluation instant.
--
-- One row out:
--   must_wait      1 when the action needs a window and no window is open at @at_local.
--   next_open_utc  when the next window opens; NULL when nothing waits, when none will open,
--                  or when only a blackout holds up something that need not wait for a window.
--
-- params.run_now is set only by adba.usp_change_raise, when the person asking chose not to wait. It
-- was shown to whoever approved it. It lifts the wait for a window, never a blackout.
--
-- Window scope matches the dispatcher: an app-mapped database uses its application's windows.
-- Not schemabound, so tSQLt.FakeTable works on the tables it reads.
-- =============================================================================
CREATE FUNCTION [adba].[ufn_approved_action_wait]
(
    @action_exec  NVARCHAR (MAX),
    @sql_instance VARCHAR (32),
    @at_local     DATETIME2 (0)
)
RETURNS TABLE
AS
RETURN
(
    SELECT must_wait     = CONVERT(BIT, CASE WHEN need.requires_window = 1 AND wr.is_open = 0 AND NOT (need.run_now = 1 AND wr.blackout_window_id IS NULL) THEN 1 ELSE 0 END),
           next_open_utc = CASE WHEN need.requires_window = 1 AND wr.is_open = 0 AND need.run_now = 0 THEN wr.next_open_utc END
    FROM (SELECT doc = CASE WHEN ISJSON(@action_exec) = 1 THEN @action_exec ELSE N'{}' END) j
    CROSS APPLY
    (
        SELECT requires_window = CASE WHEN EXISTS
            (
                SELECT 1 FROM adba.action_catalog ac
                WHERE ac.action_code = JSON_VALUE(j.doc, N'$.action_code') AND ac.requires_window = 1
            ) THEN 1 ELSE 0 END,
            run_now = CASE WHEN JSON_VALUE(j.doc, N'$.params.run_now') = N'true' THEN 1 ELSE 0 END
    ) need
    OUTER APPLY
    (
        SELECT TOP (1) ae.application_id
        FROM adba.app_environment ae
        JOIN adba.application app ON app.application_id = ae.application_id AND app.enabled = 1
        WHERE ae.enabled = 1
          AND ae.sql_instance = @sql_instance
          AND ae.database_name = JSON_VALUE(j.doc, N'$.params.database_name')
        ORDER BY ae.app_env_id ASC
    ) app
    CROSS APPLY adba.ufn_window_resolve(@at_local, app.application_id,
                    CASE WHEN app.application_id IS NULL THEN N'instance' ELSE N'app' END) wr
);
GO
