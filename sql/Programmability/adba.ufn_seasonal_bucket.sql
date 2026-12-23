-- Hour-of-week bucket 0..167. Counts days from a Monday, so it does not depend on the
-- session's DATEFIRST: the baseline and the check always pick the same bucket.
CREATE FUNCTION [adba].[ufn_seasonal_bucket] (@utc DATETIME2 (3))
RETURNS TABLE
WITH SCHEMABINDING
AS
RETURN
(
    SELECT seasonal_bucket = CONVERT(SMALLINT, (DATEDIFF(DAY, '19000101', @utc) % 7) * 24 + DATEPART(HOUR, @utc))
);
GO
