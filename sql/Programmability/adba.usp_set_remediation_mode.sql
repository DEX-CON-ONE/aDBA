-- =============================================================================
-- adba.usp_set_remediation_mode — how much aDBA may do without a person (ADR-005).
-- =============================================================================
--   detect_only          report problems, make no automatic change; a person may still ask for one
--   approval             every fix waits for a person
--   auto_within_windows  the allowlisted fixes (action_catalog.auto_allowed) run on their own,
--                        behind their guards and maintenance windows; the rest wait for a person
--
-- The one place the mode is set: the app, Set-aDBAConfig.ps1 and Install-aDBA.ps1 call it.
-- It sets every allowlisted action, so a choice made for one action (adba.usp_set_action) starts
-- again from the mode. An action outside the allowlist that someone set to SAFE_AUTO is turned
-- down by the first two modes and never turned up.
-- Requests aDBA made under the old mode and that the new one does not call for are withdrawn.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_set_remediation_mode]
    @mode  NVARCHAR (30),
    @actor SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @mode IS NULL OR @mode NOT IN (N'detect_only', N'approval', N'auto_within_windows')
        THROW 50100, 'Choose detect_only, approval or auto_within_windows.', 1;

    SET @actor = ISNULL(@actor, ORIGINAL_LOGIN());
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = @actor;
    BEGIN TRANSACTION;

    UPDATE a
    SET enabled = n.enabled, tier = n.tier, modified_utc = SYSUTCDATETIME(), modified_by = @actor
    FROM adba.action_catalog a
    CROSS APPLY (SELECT enabled = CONVERT(BIT, CASE WHEN @mode = N'detect_only' THEN 0 WHEN a.auto_allowed = 1 THEN 1 ELSE a.enabled END),
                        tier = CASE @mode WHEN N'approval' THEN N'APPROVAL' WHEN N'auto_within_windows' THEN N'SAFE_AUTO' ELSE a.tier END) n
    WHERE (a.auto_allowed = 1 OR (a.tier = N'SAFE_AUTO' AND @mode <> N'auto_within_windows'))
      AND (a.enabled <> n.enabled OR a.tier <> n.tier);

    UPDATE adba.config
    SET config_value = @mode, modified_utc = SYSUTCDATETIME(), modified_by = @actor
    WHERE config_key = N'remediation_mode' AND (config_value <> @mode OR config_value IS NULL);
    IF NOT EXISTS (SELECT 1 FROM adba.config WHERE config_key = N'remediation_mode')
        INSERT INTO adba.config (config_key, config_value, data_type, description, modified_by)
        VALUES (N'remediation_mode', @mode, N'string',
                N'How much aDBA may do without a person: detect_only | approval | auto_within_windows (adba.usp_set_remediation_mode).', @actor);

    EXEC adba.usp_change_withdraw @actor = @actor;

    COMMIT TRANSACTION;
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = NULL;
END;
GO
