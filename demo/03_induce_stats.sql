-- demo/03_induce_stats.sql
-- =============================================================================
-- aDBA demo step 03 - induce a J1 stale-statistics breach inside aDBA_demo.
--
--   J1 (check_meta -119) 'Stats staleness' -> metric stats_mod_ratio ->
--   action update_statistics -> tier SAFE_AUTO, requires_window=1 (DEFERS outside
--   an open window). This is the WINDOW-GATED auto-fix path.
--
-- Mechanism: create a table, baseline its stats, then mass-UPDATE so
-- dm_db_stats_properties.modification_counter spikes ~50000 WITHOUT refreshing the
-- statistics. The J1 check reads MAX(modification_counter) over user tables.
--
-- SINGLE-J1-OBJECT DISCIPLINE (live-run finding F): dbo.aDBA_demo_stats is the ONLY
-- table allowed to carry a stale-stats spike during the demo. J1's auto-fix
-- (update_statistics) targets the WORST object; if any OTHER demo table also has a
-- spiked modification_counter (the first live run: 04's UPDATEs created a second one),
-- J1 keeps breaching after the fix and the auto-remediated -> Info story is muddied.
-- 04_induce_frag.sql therefore ends with UPDATE STATISTICS on its own table; any new
-- demo step that mass-mutates a table must do the same.
--
-- Deterministic (tally-based insert, no RAND), idempotent (DROP...CREATE), guarded.
-- Run INSIDE aDBA_demo:
--   sqlcmd -S <inst> -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo\03_induce_stats.sql
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

:setvar TargetDb "aDBA_demo"
DECLARE @TargetDb sysname = N'$(TargetDb)';
:r demo\_guard.sql

PRINT '';
PRINT '== 03_induce_stats: building dbo.aDBA_demo_stats + spiking modification_counter ==';

IF OBJECT_ID(N'dbo.aDBA_demo_stats', N'U') IS NOT NULL
    DROP TABLE dbo.aDBA_demo_stats;

CREATE TABLE dbo.aDBA_demo_stats
(
    id     INT IDENTITY(1,1) PRIMARY KEY,
    c1     INT          NOT NULL,
    filler CHAR(200)    NOT NULL
);

-- Deterministic ~50,000-row load via a tally over sys.all_objects (no RAND).
INSERT dbo.aDBA_demo_stats (c1, filler)
SELECT TOP (50000)
       ROW_NUMBER() OVER (ORDER BY (SELECT 1)) % 1000,
       'x'
FROM   sys.all_objects a
CROSS JOIN sys.all_objects b;

-- Materialise a statistic on c1, then BASELINE it (mod_counter -> 0).
CREATE STATISTICS st_aDBA_demo_stats_c1 ON dbo.aDBA_demo_stats(c1);
UPDATE STATISTICS dbo.aDBA_demo_stats;

-- CHURN: 50k modifications WITHOUT refreshing stats -> modification_counter spikes.
UPDATE dbo.aDBA_demo_stats SET c1 = c1 + 1;

-- Evidence anchor (pre-fix): MAX modification_counter across this table's stats.
DECLARE @max_mods BIGINT;
SELECT @max_mods = MAX(sp.modification_counter)
FROM   sys.stats s
CROSS APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
WHERE  s.object_id = OBJECT_ID(N'dbo.aDBA_demo_stats');

PRINT CONCAT('[03] Induced J1: MAX(modification_counter) on dbo.aDBA_demo_stats = ',
             @max_mods, ' (>> pinned crit 500). Stats NOT refreshed.');
PRINT '== 03_induce_stats: done. J1 will breach on the next process_checks tick. ==';
GO
