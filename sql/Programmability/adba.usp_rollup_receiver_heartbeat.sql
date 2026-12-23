-- =============================================================================
-- adba.usp_rollup_receiver_heartbeat — the summary receiver says that it is running.
-- =============================================================================
-- Called every minute by scripts/Start-aDBARollupReceiver.ps1. Without it, a stopped receiver
-- would look like every server going silent at once. After a gap it also records when the
-- receiver came back, so adba.usp_fleet_watch gives the servers time to report again.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_rollup_receiver_heartbeat]
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @now DATETIME2 (3) = SYSUTCDATETIME(), @text NVARCHAR (30), @last DATETIME2 (3);
    SET @text = CONVERT(NVARCHAR (30), @now, 126);
    SET @last = TRY_CONVERT(DATETIME2 (3), (SELECT config_value FROM adba.config WHERE config_key = N'rollup_receiver_last_seen_utc'), 126);

    MERGE adba.config AS tgt
    USING (SELECT k = N'rollup_receiver_last_seen_utc', d = N'When the summary receiver last said it was running (written by the receiver).'
           UNION ALL
           SELECT N'rollup_receiver_resumed_utc', N'When the summary receiver last came back after a gap (written by the receiver).'
           WHERE @last IS NULL OR @last < DATEADD(MINUTE, -5, @now)) AS src
       ON tgt.config_key = src.k
    WHEN MATCHED THEN UPDATE SET config_value = @text, modified_utc = @now
    WHEN NOT MATCHED THEN INSERT (config_key, config_value, data_type, description, is_secret_ref, modified_utc, modified_by)
        VALUES (src.k, @text, N'string', src.d, 0, @now, SUSER_SNAME());
END;
GO
