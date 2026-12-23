-- demo/04_induce_frag.sql
-- =============================================================================
-- aDBA demo step 04 - induce a J2 index-fragmentation breach inside aDBA_demo.
--
--   J2 (check_meta -120) 'Index fragmentation' -> metric index_frag_pct ->
--   action index_rebuild -> tier APPROVAL (NOT SAFE_AUTO). J2 raises an APPROVAL
--   incident + magic-link, NOT an auto-fix. This is the HUMAN-INTERVENTION path.
--
-- Mechanism (REWORKED after the first live run - finding C): building the index and
-- then bulk-inserting + deleting yielded ~0.09%% logical fragmentation (bulk loads
-- fill pages in allocation order; deletes leave EMPTY space, not OUT-OF-ORDER pages),
-- while the old script still PRINTed 'frag > pinned crit 30%'. The working recipe,
-- live-verified at ~64%% frag / ~2400 pages:
--   1. build + populate the table (any order);
--   2. ALTER INDEX ... REBUILD WITH (FILLFACTOR = 70)  -> tidy pages, 30%% headroom;
--   3. UPDATE every row's GUID key TWICE                -> mass key relocation forces
--      page splits => genuine logical fragmentation.
-- The J2 check reads MAX(avg_fragmentation_in_percent) from dm_db_index_physical_stats.
--
-- HONESTY CONTRACT: this script MEASURES the induced fragmentation and THROWs if
-- frag < 30 (the pinned crit) or pages <= 1000 (the J2 check's page_count floor).
-- It never claims success it did not measure.
--
-- SINGLE-J1-OBJECT DISCIPLINE (finding F): the two UPDATE passes above also spike
-- modification_counter on THIS table's stats - a SECOND J1 stale-stats object would
-- keep J1 breaching after the auto-fix updated 03's table, muddying the
-- auto-remediated -> Info story. So this script ENDS by refreshing its own stats
-- (UPDATE STATISTICS dbo.aDBA_demo_frag): 03_induce_stats stays the ONLY J1 source.
--
-- Idempotent (DROP...CREATE), guarded. Run INSIDE aDBA_demo:
--   sqlcmd -S <inst> -d aDBA_demo -E -b -v TargetDb=aDBA_demo -i demo\04_induce_frag.sql
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

:setvar TargetDb "aDBA_demo"
DECLARE @TargetDb sysname = N'$(TargetDb)';
:r demo\_guard.sql

PRINT '';
PRINT '== 04_induce_frag: building dbo.aDBA_demo_frag + IX_frag and fragmenting it ==';

IF OBJECT_ID(N'dbo.aDBA_demo_frag', N'U') IS NOT NULL
    DROP TABLE dbo.aDBA_demo_frag;

CREATE TABLE dbo.aDBA_demo_frag
(
    id     INT IDENTITY(1,1) NOT NULL,
    g      UNIQUEIDENTIFIER  NOT NULL DEFAULT NEWID(),
    filler CHAR(1000)        NOT NULL DEFAULT ('x')
);

-- Non-clustered index keyed on the random GUID, intentionally low FILLFACTOR.
CREATE INDEX IX_frag ON dbo.aDBA_demo_frag(g) WITH (FILLFACTOR = 70);

-- ~200,000 rows; g defaults to NEWID() per row => random insert order fragments IX_frag.
INSERT dbo.aDBA_demo_frag (g, filler)
SELECT TOP (200000) NEWID(), 'x'
FROM   sys.all_objects a
CROSS JOIN sys.all_objects b;

-- Bloat: delete every 3rd row by id to leave gaps (page density; NOT logical frag).
DELETE FROM dbo.aDBA_demo_frag WHERE id % 3 = 0;

-- LIVE-RUN FIX (finding C): the insert+delete above measures ~0.09% LOGICAL
-- fragmentation - bulk loads fill pages in allocation order and deletes only empty
-- them. Force REAL out-of-order pages: rebuild compact at FILLFACTOR 70, then
-- relocate every key TWICE (NEWID() moves each row to a random slot; the 30% headroom
-- absorbs the first wave, the second wave splits pages). Live-verified: ~64% frag,
-- ~2400 pages.
ALTER INDEX IX_frag ON dbo.aDBA_demo_frag REBUILD WITH (FILLFACTOR = 70);
UPDATE dbo.aDBA_demo_frag SET g = NEWID();
UPDATE dbo.aDBA_demo_frag SET g = NEWID();

-- MEASURE - and be HONEST about it. Same predicate the J2 check uses
-- (index_id > 0, page_count > 1000). No hardcoded success claims: if the induction
-- did not actually clear the pinned crit (30%) and the page floor (1000), THROW so
-- the run stops HERE instead of J2 silently never breaching two steps later.
DECLARE @max_frag FLOAT, @pages BIGINT;
SELECT @max_frag = MAX(ips.avg_fragmentation_in_percent),
       @pages    = MAX(ips.page_count)
FROM   sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.aDBA_demo_frag'), NULL, NULL, 'LIMITED') ips
WHERE  ips.index_id > 0 AND ips.page_count > 1000;

PRINT CONCAT('[04] MEASURED J2 induction: MAX(avg_fragmentation_in_percent) on IX_frag = ',
             CONVERT(varchar(20), ISNULL(@max_frag, 0)), '%  page_count = ',
             ISNULL(@pages, 0), '.');

IF ISNULL(@max_frag, 0) < 30.0 OR ISNULL(@pages, 0) <= 1000
BEGIN
    DECLARE @msg NVARCHAR (400) = CONCAT(
        N'[04] INDUCTION FAILED: measured frag = ', CONVERT(NVARCHAR(20), ISNULL(@max_frag, 0)),
        N'% (need >= 30) with page_count = ', ISNULL(@pages, 0),
        N' (need > 1000). J2 would never breach - stopping the run here.');
    RAISERROR(@msg, 16, 1) WITH NOWAIT;
    ;THROW 51004, N'04_induce_frag: measured fragmentation below the J2 breach contract.', 1;
END;
PRINT '[04] frag >= pinned crit 30% and pages > 1000 - J2 breach contract MET (measured, not assumed).';

-- SINGLE-J1-OBJECT DISCIPLINE (finding F): the two UPDATE passes spiked this table's
-- modification_counter (~2x rowcount). Refresh OUR OWN stats so dbo.aDBA_demo_frag is
-- NOT a second J1 stale-stats object - 03_induce_stats.sql's dbo.aDBA_demo_stats must
-- stay the ONLY J1 source, or J1 never fully clears after the auto-fix and the
-- auto-remediated -> Info story is muddied (exactly what the first live run hit).
UPDATE STATISTICS dbo.aDBA_demo_frag;
PRINT '[04] refreshed stats on dbo.aDBA_demo_frag (single-J1-object discipline: 03''s table stays the only J1 source).';

PRINT '== 04_induce_frag: done. J2 will breach -> APPROVAL incident on the next tick. ==';
GO
