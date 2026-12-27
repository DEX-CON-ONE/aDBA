-- Records changes to adba.baseline_metric in adba.catalog_audit.
CREATE TRIGGER [adba].[trg_baseline_metric_audit] ON [adba].[baseline_metric] AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @actor SYSNAME = ISNULL(CONVERT(NVARCHAR (128), SESSION_CONTEXT(N'adba_actor')), ORIGINAL_LOGIN());

    INSERT INTO adba.catalog_audit (object_kind, action_code, column_name, old_value, new_value, actor)
    SELECT N'baseline_metric', COALESCE(i.[metric_key], d.[metric_key]), v.column_name,
           v.old_value,
           v.new_value, @actor
    FROM inserted i
    FULL OUTER JOIN deleted d ON i.[metric_key] = d.[metric_key]
    CROSS APPLY (VALUES
        (N'is_pinned', CONVERT(NVARCHAR (4000), d.[is_pinned]), CONVERT(NVARCHAR (4000), i.[is_pinned])),
        (N'pinned_warn', CONVERT(NVARCHAR (4000), d.[pinned_warn]), CONVERT(NVARCHAR (4000), i.[pinned_warn])),
        (N'pinned_crit', CONVERT(NVARCHAR (4000), d.[pinned_crit]), CONVERT(NVARCHAR (4000), i.[pinned_crit])),
        (N'default_sensitivity', CONVERT(NVARCHAR (4000), d.[default_sensitivity]), CONVERT(NVARCHAR (4000), i.[default_sensitivity])),
        (N'static_floor', CONVERT(NVARCHAR (4000), d.[static_floor]), CONVERT(NVARCHAR (4000), i.[static_floor])),
        (N'static_ceiling', CONVERT(NVARCHAR (4000), d.[static_ceiling]), CONVERT(NVARCHAR (4000), i.[static_ceiling])),
        (N'static_floor_crit', CONVERT(NVARCHAR (4000), d.[static_floor_crit]), CONVERT(NVARCHAR (4000), i.[static_floor_crit])),
        (N'enabled', CONVERT(NVARCHAR (4000), d.[enabled]), CONVERT(NVARCHAR (4000), i.[enabled]))
    ) v (column_name, old_value, new_value)
    WHERE EXISTS (SELECT v.old_value EXCEPT SELECT v.new_value)
      AND NOT (d.[metric_key] IS NULL AND @actor = N'aDBA publish' AND IS_ROLEMEMBER(N'db_owner') = 1);
END;
GO
