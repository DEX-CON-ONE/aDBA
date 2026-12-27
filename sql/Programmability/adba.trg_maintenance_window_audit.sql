-- Records changes to adba.maintenance_window in adba.catalog_audit.
CREATE TRIGGER [adba].[trg_maintenance_window_audit] ON [adba].[maintenance_window] AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @actor SYSNAME = ISNULL(CONVERT(NVARCHAR (128), SESSION_CONTEXT(N'adba_actor')), ORIGINAL_LOGIN());

    INSERT INTO adba.catalog_audit (object_kind, action_code, column_name, old_value, new_value, actor)
    SELECT N'maintenance_window', COALESCE(i.[name], d.[name]), v.column_name,
           v.old_value,
           v.new_value, @actor
    FROM inserted i
    FULL OUTER JOIN deleted d ON i.[window_id] = d.[window_id]
    CROSS APPLY (VALUES
        (N'days_of_week', CONVERT(NVARCHAR (4000), d.[days_of_week]), CONVERT(NVARCHAR (4000), i.[days_of_week])),
        (N'start_time', CONVERT(NVARCHAR (4000), d.[start_time]), CONVERT(NVARCHAR (4000), i.[start_time])),
        (N'end_time', CONVERT(NVARCHAR (4000), d.[end_time]), CONVERT(NVARCHAR (4000), i.[end_time])),
        (N'window_type', CONVERT(NVARCHAR (4000), d.[window_type]), CONVERT(NVARCHAR (4000), i.[window_type])),
        (N'application_id', CONVERT(NVARCHAR (4000), d.[application_id]), CONVERT(NVARCHAR (4000), i.[application_id])),
        (N'active_from_date', CONVERT(NVARCHAR (4000), d.[active_from_date]), CONVERT(NVARCHAR (4000), i.[active_from_date])),
        (N'active_to_date', CONVERT(NVARCHAR (4000), d.[active_to_date]), CONVERT(NVARCHAR (4000), i.[active_to_date])),
        (N'enabled', CONVERT(NVARCHAR (4000), d.[enabled]), CONVERT(NVARCHAR (4000), i.[enabled]))
    ) v (column_name, old_value, new_value)
    WHERE EXISTS (SELECT v.old_value EXCEPT SELECT v.new_value)
      AND NOT (d.[window_id] IS NULL AND @actor = N'aDBA publish' AND IS_ROLEMEMBER(N'db_owner') = 1);
END;
GO
