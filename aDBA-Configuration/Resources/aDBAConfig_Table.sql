IF NOT EXISTS (SELECT * FROM sys.tables WHERE name = 'aDBAConfig')
BEGIN
    CREATE TABLE aDBAConfig (
        ConfigID INT IDENTITY(1,1) PRIMARY KEY,  -- Auto-incremented integer for the primary key
        ConfigName NVARCHAR(100) NOT NULL UNIQUE,  -- Name of the configuration option
        ConfigValue NVARCHAR(255) NOT NULL,        -- Value of the configuration option
        DateAdded DATETIME2 DEFAULT GETDATE(),     -- Date the config was added
        DateModified DATETIME2 NULL                -- Date the config was modified
    );

    CREATE INDEX IDX_aDBAConfig_ConfigName ON aDBAConfig (ConfigName);
END
