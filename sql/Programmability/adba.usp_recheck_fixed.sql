-- =============================================================================
-- adba.usp_recheck_fixed — look again soon at every check that a fix has just finished for.
-- =============================================================================
-- Some checks run only every few hours, and until then the page and the alerts would go on
-- reporting a problem that is gone. Clearing last_check_date makes the check due at once.
-- Called by the worker after it has run something, and by adba.usp_process_remediations.
--
-- Only the worker fills completed_utc on a success; the row written at dispatch leaves it NULL.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_recheck_fixed]
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql_instance VARCHAR (32) = CONVERT(VARCHAR(32), SERVERPROPERTY('ServerName'));

    UPDATE mc
        SET last_check_date = NULL
    FROM dbo.sqlwatch_meta_check mc
    LEFT JOIN dbo.sqlwatch_config_check cfg ON cfg.check_id = mc.check_id
    JOIN adba.check_meta m
        ON m.check_id = mc.check_id OR m.check_template_id = cfg.check_template_id
    WHERE mc.sql_instance = @sql_instance
      AND EXISTS (SELECT 1 FROM adba.remediation_audit ra
                  WHERE ra.sql_instance = @sql_instance
                    AND ra.action_code = m.action_code
                    AND ra.outcome = N'success'
                    AND ra.completed_utc > mc.last_check_date
                    AND ( mc.base_object_name IS NULL
                          OR ra.trigger_ref = CONCAT(N'chk:', m.canon_ref, N':', mc.base_object_name)
                          OR ra.trigger_ref LIKE N'manual:%'
                             AND EXISTS (SELECT 1 FROM adba.change_request cr
                                         WHERE cr.change_id = ra.change_id
                                           AND JSON_VALUE(cr.params, N'$.database_name') = mc.base_object_name) ));
END;
GO
