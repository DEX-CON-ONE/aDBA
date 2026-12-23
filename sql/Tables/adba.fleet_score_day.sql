-- adba.fleet_score_day — one health score per server per day, for the trend on the central view.
-- Expired by adba.usp_housekeeping after adba.config 'fleet_score_retention_days'.
CREATE TABLE [adba].[fleet_score_day]
(
    [sql_instance] VARCHAR (32) NOT NULL,
    [day_utc]      DATE         NOT NULL,
    [last_score]   INT          NOT NULL,
    [lowest_score] INT          NOT NULL,
    CONSTRAINT [PK_adba_fleet_score_day] PRIMARY KEY CLUSTERED ([sql_instance] ASC, [day_utc] ASC)
);
GO
