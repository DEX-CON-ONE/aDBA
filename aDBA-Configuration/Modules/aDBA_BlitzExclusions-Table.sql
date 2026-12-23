USE [aDBA]
GO

IF EXISTS (SELECT 1 FROM sys.objects WHERE name LIKE 'aDBA_BlitzExclusions')
BEGIN
	DROP TABLE dbo.aDBA_BlitzExclusions 
END
--	Create Exclusions Table
CREATE TABLE dbo.aDBA_BlitzExclusions
	(
	ServerName nvarchar(128) NULL,
	DatabaseName nvarchar(128) NULL,
	CheckID int NULL,
	CheckDesc nvarchar(256) NOT NULL,
	ReasonDesc nvarchar(256) NOT NULL,
	ExclID int NOT NULL IDENTITY (1, 1)
	)  ON [PRIMARY]

ALTER TABLE dbo.aDBA_BlitzExclusions ADD CONSTRAINT
	PK_BlitzExclusions PRIMARY KEY CLUSTERED 
	(
	ExclID
	) WITH( STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]

--	Insert Default Exclusions
INSERT INTO dbo.aDBA_BlitzExclusions VALUES (
	NULL,
	'aDBA',
	NULL,
	'Check aDBA - Runs sp_Blitz against database',
	'This is a mgmt database, no checks needed')
INSERT INTO dbo.aDBA_BlitzExclusions VALUES (
	@@SERVERNAME,
	NULL,
	1,
	'Check Backups - Checks if databases have recent backup recorded in msdb',
	'Blitz reporting false negative, diabling check, alerts configured')
INSERT INTO dbo.aDBA_BlitzExclusions VALUES (
	@@SERVERNAME,
	NULL,
	119,
	'Check TDE Certificate Backup - Checks if TDE Cert has been backed up',
	'Blitz reporting false negative, diabling check')
INSERT INTO dbo.aDBA_BlitzExclusions VALUES (
	NULL,
	NULL,
	24,
	'Check DBs ON C - Checks for database files on the C Drive',
	'Not perturbed on databases on C presently - may change.')

PRINT 'Table recreated with default values'