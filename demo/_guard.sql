-- demo/_guard.sql
-- =============================================================================
-- SHARED LIVE-aDBA REFUSAL GUARD (Safety layer 1 of the demo tooling).
--
-- :r-included at the TOP of every mutating demo .sql that declares @TargetDb.
-- The product auto-modifies servers, so this tooling is built to be INCAPABLE
-- of touching production. This fragment:
--   * defaults @TargetDb to N'aDBA_demo' when unset/blank;
--   * HARD-REFUSES (THROW) if @TargetDb = N'aDBA' OR the connected DB is aDBA;
--   * loudly PRINTs the resolved target for the walkthrough.
--
-- Every caller runs its DML through QUOTENAME(@TargetDb) + sys.sp_executesql (or
-- a guarded USE), so a mis-set variable cannot silently land in aDBA / master.
--
-- Idempotent + side-effect-free except the guard PRINT. Safe to :r anywhere.
-- =============================================================================
SET NOCOUNT ON;

IF @TargetDb IS NULL OR LTRIM(RTRIM(@TargetDb)) = N''
    SET @TargetDb = N'aDBA_demo';

IF UPPER(@TargetDb) = N'ADBA' OR UPPER(DB_NAME()) = N'ADBA'
BEGIN
    RAISERROR(
        N'aDBA DEMO SAFETY GUARD: refusing to run against the live aDBA database. TargetDb=%s, DB_NAME=%s',
        16, 1, @TargetDb, @TargetDb) WITH NOWAIT;
    -- THROW guarantees the batch stops even if RAISERROR severity were lowered.
    ;THROW 51001, N'aDBA demo safety guard tripped: the live aDBA database is forbidden.', 1;
END;

PRINT CONCAT(N'[guard] OK - operating on TargetDb=', @TargetDb,
             N' (connected DB_NAME=', DB_NAME(), N').');
-- NOTE: deliberately NO trailing GO. This fragment is :r-included into a caller batch
-- that has already DECLAREd @TargetDb; a GO here ends that batch and drops @TargetDb,
-- so the caller body would fail with "Must declare the scalar variable @TargetDb".
