-- Records changes to adba.risk_acceptance in adba.catalog_audit.
CREATE TRIGGER [adba].[trg_risk_acceptance_audit] ON [adba].[risk_acceptance] AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @actor SYSNAME = ISNULL(CONVERT(NVARCHAR (128), SESSION_CONTEXT(N'adba_actor')), ORIGINAL_LOGIN());

    INSERT INTO adba.catalog_audit (object_kind, action_code, column_name, old_value, new_value, actor)
    SELECT N'risk_acceptance', LEFT(COALESCE(i.[check_name], d.[check_name], i.[canon_ref], d.[canon_ref]), 128), v.column_name,
           v.old_value,
           v.new_value, @actor
    FROM inserted i
    FULL OUTER JOIN deleted d ON i.[acceptance_id] = d.[acceptance_id]
    CROSS APPLY (VALUES
        (N'reason', CONVERT(NVARCHAR (4000), d.[reason]), CONVERT(NVARCHAR (4000), i.[reason])),
        (N'expires_utc', CONVERT(NVARCHAR (4000), d.[expires_utc]), CONVERT(NVARCHAR (4000), i.[expires_utc])),
        (N'revoked_utc', CONVERT(NVARCHAR (4000), d.[revoked_utc]), CONVERT(NVARCHAR (4000), i.[revoked_utc]))
    ) v (column_name, old_value, new_value)
    WHERE EXISTS (SELECT v.old_value EXCEPT SELECT v.new_value)
      AND NOT (d.[acceptance_id] IS NULL AND @actor = N'aDBA publish' AND IS_ROLEMEMBER(N'db_owner') = 1);
END;
GO
