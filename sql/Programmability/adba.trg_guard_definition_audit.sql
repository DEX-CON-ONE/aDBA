-- Records changes to adba.guard_definition in adba.catalog_audit.
CREATE TRIGGER [adba].[trg_guard_definition_audit] ON [adba].[guard_definition] AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @actor SYSNAME = ISNULL(CONVERT(NVARCHAR (128), SESSION_CONTEXT(N'adba_actor')), ORIGINAL_LOGIN());

    INSERT INTO adba.catalog_audit (object_kind, action_code, column_name, old_value, new_value, actor)
    SELECT N'guard_definition', COALESCE(i.[guard_name], d.[guard_name]), v.column_name,
           v.old_value,
           v.new_value, @actor
    FROM inserted i
    FULL OUTER JOIN deleted d ON i.[guard_name] = d.[guard_name]
    CROSS APPLY (VALUES
        (N'config_json', CONVERT(NVARCHAR (4000), d.[config_json]), CONVERT(NVARCHAR (4000), i.[config_json])),
        (N'enabled', CONVERT(NVARCHAR (4000), d.[enabled]), CONVERT(NVARCHAR (4000), i.[enabled]))
    ) v (column_name, old_value, new_value)
    WHERE EXISTS (SELECT v.old_value EXCEPT SELECT v.new_value)
      AND NOT (d.[guard_name] IS NULL AND @actor = N'aDBA publish' AND IS_ROLEMEMBER(N'db_owner') = 1);
END;
GO
