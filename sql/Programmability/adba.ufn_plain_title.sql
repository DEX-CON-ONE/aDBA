-- =============================================================================
-- adba.ufn_plain_title — a check's name, as a person would say it.
-- =============================================================================
-- 'aDBA B2 Log backup age (hours, FULL recovery)'  ->  'Log backup age'
-- D1, J1 and J2 end in a database name, so a bracket at the end of those is kept.
-- =============================================================================
CREATE FUNCTION [adba].[ufn_plain_title] (@name NVARCHAR (256))
RETURNS TABLE
AS
RETURN
(
    SELECT title = CASE WHEN c.per_database = 0 AND n.t LIKE N'%_ (%)'
                        THEN LEFT(n.t, LEN(n.t) - CHARINDEX(N'( ', REVERSE(n.t)) - 1) ELSE n.t END
    FROM (SELECT per_database = CASE WHEN @name LIKE N'aDBA D1 %' OR @name LIKE N'aDBA J[12] %' THEN 1 ELSE 0 END) c
    CROSS APPLY (SELECT t = CASE WHEN @name LIKE N'aDBA [A-Z][0-9] %' THEN SUBSTRING(@name, 9, 256) ELSE @name END) n
);
GO
