-- =============================================================================
-- adba.ufn_server_label — a server's name, as a person would say it.
-- =============================================================================
-- For the words in messages only. Keys, links and stored rows keep the real name.
-- This server's comes from adba.config 'server_label', which is empty unless someone sets it.
-- Useful where the real name says nothing, such as SQL Server in a container.
-- =============================================================================
CREATE FUNCTION [adba].[ufn_server_label] (@sql_instance VARCHAR (32))
RETURNS TABLE
AS
RETURN
(
    SELECT label = COALESCE(
        CASE WHEN @sql_instance = CONVERT(VARCHAR (32), SERVERPROPERTY('ServerName'))
             THEN (SELECT LEFT(NULLIF(LTRIM(RTRIM(c.config_value)), N''), 128) FROM adba.config c WHERE c.config_key = N'server_label') END,
        (SELECT NULLIF(i.display_name, N'') FROM adba.instance i WHERE i.sql_instance = @sql_instance),
        CONVERT(NVARCHAR (128), @sql_instance))
);
GO
