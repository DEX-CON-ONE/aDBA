-- =============================================================================
-- adba.usp_metric_check — score one adaptive check: 0 = OK, 0.5 = warning, 1 = critical.
-- =============================================================================
-- @lookback_minutes = 0 measures now. Otherwise the worst recorded sample in that period is
-- used: for counters that only make sense as a change (waits, deadlocks), for events that a
-- check would miss between two runs, and for the index scan, which is too heavy to repeat.
--
-- The value must be BEYOND the threshold. A metric that sits still equals its own percentiles,
-- and must not alert for being normal.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_metric_check]
    @metric_key       NVARCHAR (128),
    @database_name    NVARCHAR (128) = N'',
    @lookback_minutes INT = 0,
    @output           DECIMAL (28, 5) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @output = 0;

    DECLARE @value FLOAT, @warn FLOAT, @crit FLOAT, @direction NVARCHAR (4);
    SELECT @direction = direction, @warn = warn_threshold, @crit = crit_threshold
    FROM adba.ufn_metric_limits(@metric_key, @database_name);
    IF @direction IS NULL RETURN;   -- nothing to compare with yet

    IF @lookback_minutes = 0
        EXEC adba.usp_metric_value @metric_key = @metric_key, @database_name = @database_name, @value = @value OUTPUT;
    ELSE
        SELECT @value = CASE WHEN @direction = N'low' THEN MIN(sample_value) ELSE MAX(sample_value) END
        FROM adba.metric_sample
        WHERE metric_key = @metric_key AND sql_instance = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName'))
          AND database_name = @database_name
          AND snapshot_time > DATEADD(MINUTE, -@lookback_minutes, SYSUTCDATETIME());

    SET @output = CASE WHEN @direction = N'low'  AND @value < @crit THEN 1
                       WHEN @direction = N'low'  AND @value < @warn THEN 0.5
                       WHEN @direction = N'high' AND @value > @crit THEN 1
                       WHEN @direction = N'high' AND @value > @warn THEN 0.5
                       ELSE 0 END;
END;
GO
