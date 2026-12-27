-- adba.usp_risk_revoke — end an accepted risk now, so the finding counts and alerts again.
CREATE PROCEDURE [adba].[usp_risk_revoke]
    @acceptance_id BIGINT,
    @actor         SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET @actor = ISNULL(@actor, ORIGINAL_LOGIN());
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = @actor;
    UPDATE adba.risk_acceptance SET revoked_utc = SYSUTCDATETIME(), revoked_by = @actor
    WHERE acceptance_id = @acceptance_id AND revoked_utc IS NULL;
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = NULL;
END;
GO
