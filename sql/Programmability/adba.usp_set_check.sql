-- =============================================================================
-- adba.usp_set_check — switch a check on or off.
-- =============================================================================
-- @canon_ref names the check (adba.vw_check_catalog). A check that runs for each database is
-- switched for all of them; to leave out one database for a time, accept its finding as a risk
-- instead (adba.usp_risk_accept). A check that is off raises no alert, no fix and no finding.
-- Emergency checks (corruption, service down) always run. An upgrade keeps the choice.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_set_check]
    @canon_ref VARCHAR (8),
    @enabled   BIT,
    @actor     SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @check_id BIGINT, @template_id SMALLINT, @severity NVARCHAR (12), @tier NVARCHAR (12), @was BIT;
    SELECT @check_id = cm.check_id, @template_id = cm.check_template_id, @severity = cm.severity, @tier = cm.escalation_tier,
           @was = vc.check_enabled
    FROM adba.check_meta cm
    JOIN adba.vw_check_catalog vc ON vc.canon_ref = cm.canon_ref
    WHERE cm.canon_ref = @canon_ref;
    IF @check_id IS NULL OR @enabled IS NULL
        THROW 50100, 'There is no such check.', 1;
    IF @enabled = 0 AND N'Emergency' IN (@severity, @tier)
        THROW 50100, 'This check guards your data and stays on.', 1;

    BEGIN TRANSACTION;
    UPDATE dbo.sqlwatch_config_check SET check_enabled = @enabled
    WHERE check_enabled <> @enabled AND (check_id = @check_id OR check_template_id = @template_id);
    UPDATE dbo.sqlwatch_config_check_template SET check_enabled = @enabled
    WHERE check_enabled <> @enabled AND check_template_id = @template_id;
    IF ISNULL(@was, 1) <> @enabled
        INSERT INTO adba.catalog_audit (object_kind, action_code, column_name, old_value, new_value, actor)
        VALUES (N'check', @canon_ref, N'enabled', CONVERT(NVARCHAR (1), @was), CONVERT(NVARCHAR (1), @enabled), ISNULL(@actor, ORIGINAL_LOGIN()));
    COMMIT TRANSACTION;
END;
GO
