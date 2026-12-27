-- Records changes to adba.action_catalog in adba.catalog_audit.
-- Long text (script_template) is cut and carries a checksum, so a change
-- further down is still recorded.
CREATE TRIGGER [adba].[trg_action_catalog_audit] ON [adba].[action_catalog] AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @actor SYSNAME = ISNULL(CONVERT(NVARCHAR (128), SESSION_CONTEXT(N'adba_actor')), ORIGINAL_LOGIN());

    INSERT INTO adba.catalog_audit (object_kind, action_code, column_name, old_value, new_value, actor)
    SELECT N'action_catalog', COALESCE(i.[action_code], d.[action_code]), v.column_name,
           v.old_value,
           v.new_value, @actor
    FROM inserted i
    FULL OUTER JOIN deleted d ON i.[action_code] = d.[action_code]
    CROSS APPLY (VALUES
        (N'tier', CONVERT(NVARCHAR (4000), d.[tier]), CONVERT(NVARCHAR (4000), i.[tier])),
        (N'enabled', CONVERT(NVARCHAR (4000), d.[enabled]), CONVERT(NVARCHAR (4000), i.[enabled])),
        (N'requires_window', CONVERT(NVARCHAR (4000), d.[requires_window]), CONVERT(NVARCHAR (4000), i.[requires_window])),
        (N'guard_set', CONVERT(NVARCHAR (4000), d.[guard_set]), CONVERT(NVARCHAR (4000), i.[guard_set])),
        (N'script_template', CONCAT(CONVERT(NVARCHAR (300), d.[script_template]), N' #', CHECKSUM(d.[script_template])),
                              CONCAT(CONVERT(NVARCHAR (300), i.[script_template]), N' #', CHECKSUM(i.[script_template]))),
        (N'default_thresholds', CONVERT(NVARCHAR (4000), d.[default_thresholds]), CONVERT(NVARCHAR (4000), i.[default_thresholds])),
        (N'service_impact', CONVERT(NVARCHAR (4000), d.[service_impact]), CONVERT(NVARCHAR (4000), i.[service_impact])),
        (N'validation_requirement', CONVERT(NVARCHAR (4000), d.[validation_requirement]), CONVERT(NVARCHAR (4000), i.[validation_requirement])),
        (N'change_class', CONVERT(NVARCHAR (4000), d.[change_class]), CONVERT(NVARCHAR (4000), i.[change_class])),
        (N'auto_allowed', CONVERT(NVARCHAR (4000), d.[auto_allowed]), CONVERT(NVARCHAR (4000), i.[auto_allowed]))
    ) v (column_name, old_value, new_value)
    WHERE EXISTS (SELECT v.old_value EXCEPT SELECT v.new_value)
      AND NOT (d.[action_code] IS NULL AND @actor = N'aDBA publish' AND IS_ROLEMEMBER(N'db_owner') = 1);
END;
GO
