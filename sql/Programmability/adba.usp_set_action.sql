-- adba.usp_set_action — choose how one fix is handled: automatic, ask or off.
-- Automatic is refused for an action outside the ADR-005 allowlist (action_catalog.auto_allowed).
CREATE PROCEDURE [adba].[usp_set_action]
    @action_code NVARCHAR (64),
    @setting     NVARCHAR (16),
    @actor       SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF @setting IS NULL OR @setting NOT IN (N'automatic', N'ask', N'off')
        THROW 50100, 'Choose automatic, ask or off.', 1;
    DECLARE @auto_allowed BIT = (SELECT auto_allowed FROM adba.action_catalog WHERE action_code = @action_code);
    IF @auto_allowed IS NULL
        THROW 50100, 'There is no such fix.', 1;
    IF @setting = N'automatic' AND @auto_allowed = 0
        THROW 50100, 'This fix always needs a person''s approval.', 1;

    SET @actor = ISNULL(@actor, ORIGINAL_LOGIN());
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = @actor;
    UPDATE a
    SET enabled = n.enabled, tier = n.tier, modified_utc = SYSUTCDATETIME(), modified_by = @actor
    FROM adba.action_catalog a
    CROSS APPLY (SELECT enabled = CONVERT(BIT, CASE WHEN @setting = N'off' THEN 0 ELSE 1 END),
                        tier = CASE @setting WHEN N'automatic' THEN N'SAFE_AUTO' WHEN N'ask' THEN N'APPROVAL' ELSE a.tier END) n
    WHERE a.action_code = @action_code AND (a.enabled <> n.enabled OR a.tier <> n.tier);
    EXEC adba.usp_change_withdraw @actor = @actor;
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = NULL;
END;
GO
