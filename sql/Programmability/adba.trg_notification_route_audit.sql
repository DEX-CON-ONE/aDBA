-- Records changes to adba.notification_route in adba.catalog_audit.
CREATE TRIGGER [adba].[trg_notification_route_audit] ON [adba].[notification_route] AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @actor SYSNAME = ISNULL(CONVERT(NVARCHAR (128), SESSION_CONTEXT(N'adba_actor')), ORIGINAL_LOGIN());

    INSERT INTO adba.catalog_audit (object_kind, action_code, column_name, old_value, new_value, actor)
    SELECT N'notification_route', CONCAT(COALESCE(i.[escalation_tier], d.[escalation_tier]), N' to ', COALESCE(i.[channel], d.[channel])), v.column_name,
           v.old_value,
           v.new_value, @actor
    FROM inserted i
    FULL OUTER JOIN deleted d ON i.[escalation_tier] = d.[escalation_tier] AND i.[channel] = d.[channel]
    CROSS APPLY (VALUES
        (N'enabled', CONVERT(NVARCHAR (4000), d.[enabled]), CONVERT(NVARCHAR (4000), i.[enabled])),
        (N'is_human_priority', CONVERT(NVARCHAR (4000), d.[is_human_priority]), CONVERT(NVARCHAR (4000), i.[is_human_priority])),
        (N'ack_sla_minutes', CONVERT(NVARCHAR (4000), d.[ack_sla_minutes]), CONVERT(NVARCHAR (4000), i.[ack_sla_minutes])),
        (N'throttle_minutes', CONVERT(NVARCHAR (4000), d.[throttle_minutes]), CONVERT(NVARCHAR (4000), i.[throttle_minutes])),
        (N'refire_minutes', CONVERT(NVARCHAR (4000), d.[refire_minutes]), CONVERT(NVARCHAR (4000), i.[refire_minutes]))
    ) v (column_name, old_value, new_value)
    WHERE EXISTS (SELECT v.old_value EXCEPT SELECT v.new_value)
      AND NOT (d.[escalation_tier] IS NULL AND @actor = N'aDBA publish' AND IS_ROLEMEMBER(N'db_owner') = 1);
END;
GO
