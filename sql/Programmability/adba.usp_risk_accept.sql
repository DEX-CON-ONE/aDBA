-- =============================================================================
-- adba.usp_risk_accept — accept a finding until a date, with a reason (adba.risk_acceptance).
-- =============================================================================
-- @check_id is the check as the health report lists it: where a check runs for each database,
-- that database's own check. Emergency checks (corruption) cannot be accepted, and nothing is
-- accepted for more than a year. A new acceptance replaces the one in force.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_risk_accept]
    @check_id BIGINT,
    @reason   NVARCHAR (1000),
    @days     INT,
    @actor    SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @reason = NULLIF(LTRIM(RTRIM(@reason)), N'');
    IF @reason IS NULL OR LEN(@reason) < 5
        THROW 50100, 'Say why this is acceptable.', 1;
    IF @days IS NULL OR @days NOT BETWEEN 1 AND 365
        THROW 50100, 'Choose from 1 to 365 days.', 1;

    DECLARE @ref VARCHAR (8), @name NVARCHAR (256), @severity NVARCHAR (12), @tier NVARCHAR (12);
    SELECT @ref = cm.canon_ref, @severity = cm.severity, @tier = cm.escalation_tier, @name = cfg.check_name
    FROM dbo.sqlwatch_config_check cfg
    JOIN adba.check_meta cm ON cm.check_id = cfg.check_id
         OR (cfg.check_template_id IS NOT NULL AND cm.check_template_id = cfg.check_template_id)
    WHERE cfg.check_id = @check_id;
    IF @ref IS NULL
        THROW 50100, 'There is no such check.', 1;
    IF N'Emergency' IN (@severity, @tier)
        THROW 50100, 'This check guards your data and cannot be accepted as a risk.', 1;

    SET @actor = ISNULL(@actor, ORIGINAL_LOGIN());
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = @actor;
    BEGIN TRANSACTION;
    UPDATE adba.risk_acceptance SET revoked_utc = SYSUTCDATETIME(), revoked_by = @actor
    WHERE check_id = @check_id AND revoked_utc IS NULL AND expires_utc > SYSUTCDATETIME();
    INSERT INTO adba.risk_acceptance (check_id, canon_ref, check_name, reason, accepted_by, expires_utc, accepted_status)
    VALUES (@check_id, @ref, @name, @reason, @actor, DATEADD(DAY, @days, SYSUTCDATETIME()),
            (SELECT last_check_status FROM dbo.sqlwatch_meta_check WHERE check_id = @check_id AND sql_instance = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName'))));
    COMMIT TRANSACTION;
    EXEC sys.sp_set_session_context @key = N'adba_actor', @value = NULL;
END;
GO
