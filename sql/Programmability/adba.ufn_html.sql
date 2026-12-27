-- =============================================================================
-- adba.ufn_html — a value made safe to place in the HTML of an email.
-- =============================================================================
-- Names of databases, jobs and programs come from anyone with a login. The sender fills
-- {{..._URL}} placeholders in the finished message, so none may arrive from a name either.
-- =============================================================================
CREATE FUNCTION [adba].[ufn_html] (@text NVARCHAR (MAX))
RETURNS TABLE
AS
RETURN
(
    SELECT html = REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(ISNULL(@text, N''), N'_URL}}', N'_URL} }'),
                          N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'), N'"', N'&quot;')
);
GO
