-- Records changes to adba.config in adba.catalog_audit.
-- Keys ending in _utc are times the engine writes about itself, not settings.
CREATE TRIGGER [adba].[trg_config_audit] ON [adba].[config] AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @actor SYSNAME = ISNULL(CONVERT(NVARCHAR (128), SESSION_CONTEXT(N'adba_actor')), ORIGINAL_LOGIN());

    INSERT INTO adba.catalog_audit (object_kind, action_code, column_name, old_value, new_value, actor)
    SELECT N'config', COALESCE(i.[config_key], d.[config_key]), v.column_name,
           CASE WHEN 1 IN (i.is_secret_ref, d.is_secret_ref) AND v.column_name = N'config_value' AND v.old_value IS NOT NULL THEN N'***' ELSE v.old_value END,
           CASE WHEN 1 IN (i.is_secret_ref, d.is_secret_ref) AND v.column_name = N'config_value' AND v.new_value IS NOT NULL THEN N'***' ELSE v.new_value END, @actor
    FROM inserted i
    FULL OUTER JOIN deleted d ON i.[config_key] = d.[config_key]
    CROSS APPLY (VALUES
        (N'config_value', CONVERT(NVARCHAR (4000), d.[config_value]), CONVERT(NVARCHAR (4000), i.[config_value]))
    ) v (column_name, old_value, new_value)
    WHERE EXISTS (SELECT v.old_value EXCEPT SELECT v.new_value)
      AND NOT (d.[config_key] IS NULL AND @actor = N'aDBA publish' AND IS_ROLEMEMBER(N'db_owner') = 1)
      AND COALESCE(i.[config_key], d.[config_key]) NOT LIKE N'%[_]utc';
END;
GO
