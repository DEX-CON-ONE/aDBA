-- =============================================================================
-- adba.usp_guard_evaluate — evaluate an action's guard_set (ADR-005 "Guards").
-- =============================================================================
-- Given an @action_code and a JSON @context (live facts the dispatcher gathered:
-- e.g. blocker log bytes, victim count, blocking duration, blocker app/login),
-- run every guard named in adba.action_catalog.guard_set and report whether ALL
-- passed. ANY fail => the caller downgrades the action to APPROVAL.
--
-- OUTPUTS:
--   @all_passed  BIT          1 only if every named guard passed (or there are none).
--   @results_json NVARCHAR(MAX) audit JSON: an array of {guard, kind, passed, reason}
--                              — written verbatim into remediation_audit.guard_results.
--
-- DESIGN: guard_set is a comma-separated list of guard_definition.guard_name. Each
-- guard is evaluated by name against live facts in @context and tunables in the guard's
-- config_json. The four kill_blocker guards are all worked here:
--   * small_rollback : adba.ufn_guard_small_rollback(@context.log_bytes, cfg.max_rollback_log_bytes)
--   * app_allowlist  : @context.blocker_app must be in cfg.allowed_apps (empty list => fail safe)
--   * not_system     : @context.blocker_app/spid/is_system must NOT be a system session
--                      (matched against cfg.deny_programs + reserved spid range)
--   * victim_count   : @context.victim_count AND @context.block_seconds must both exceed
--                      cfg.min_victims / cfg.min_block_seconds
--
-- FAIL-SAFE: a guard that is named but not found, disabled, has no evaluator, or whose
-- live facts are missing returns passed = 0 with a reason — uncertainty NEVER passes,
-- so an action always DOWNGRADES to APPROVAL rather than running on incomplete evidence.
-- No dynamic SQL; @context / config_json are parsed with JSON_VALUE / OPENJSON only.
-- No secrets.
-- =============================================================================
CREATE PROCEDURE [adba].[usp_guard_evaluate]
    @action_code   NVARCHAR (64),
    @context       NVARCHAR (MAX) = NULL,   -- JSON of live facts for guards
    @all_passed    BIT            OUTPUT,
    @results_json  NVARCHAR (MAX) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @guard_set NVARCHAR (400) =
        (SELECT guard_set FROM adba.action_catalog WHERE action_code = @action_code);

    -- Results accumulator.
    DECLARE @results TABLE
    (
        guard_name NVARCHAR (64),
        guard_kind NVARCHAR (16),
        passed     BIT,
        reason     NVARCHAR (400)
    );

    -- No guards configured => trivially passes (an action with no guard_set is
    -- gated only by tier + window).
    IF @guard_set IS NULL OR LTRIM(RTRIM(@guard_set)) = N''
    BEGIN
        SET @all_passed = 1;
        SET @results_json = N'[]';
        RETURN;
    END;

    -- Split the comma-separated guard_set into individual guard names.
    DECLARE @names TABLE (guard_name NVARCHAR (64));
    INSERT INTO @names (guard_name)
        SELECT LTRIM(RTRIM(value))
        FROM STRING_SPLIT(@guard_set, N',')
        WHERE LTRIM(RTRIM(value)) <> N'';

    DECLARE @gname NVARCHAR (64), @gkind NVARCHAR (16), @gcfg NVARCHAR (MAX), @genabled BIT;

    DECLARE g CURSOR LOCAL FAST_FORWARD FOR
        SELECT n.guard_name, d.guard_kind, d.config_json, d.enabled
        FROM @names n
        LEFT JOIN adba.guard_definition d ON d.guard_name = n.guard_name;

    OPEN g;
    FETCH NEXT FROM g INTO @gname, @gkind, @gcfg, @genabled;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        -- Named guard not in the registry => fail safe.
        IF @gkind IS NULL
        BEGIN
            INSERT INTO @results VALUES (@gname, NULL, 0, N'guard not found in registry');
        END
        -- Disabled guard => treat as fail safe (operator explicitly turned the gate off,
        -- so the action should NOT run unattended; it routes to APPROVAL instead).
        ELSE IF @genabled = 0
        BEGIN
            INSERT INTO @results VALUES (@gname, @gkind, 0, N'guard disabled — routing to APPROVAL');
        END
        -- ---- WORKED GUARD: small_rollback -------------------------------------
        ELSE IF @gname = N'small_rollback'
        BEGIN
            DECLARE @log_bytes BIGINT =
                TRY_CONVERT(BIGINT, JSON_VALUE(@context, N'$.log_bytes'));
            DECLARE @max_log_bytes BIGINT =
                TRY_CONVERT(BIGINT, JSON_VALUE(@gcfg, N'$.max_rollback_log_bytes'));

            DECLARE @ok BIT = adba.ufn_guard_small_rollback(@log_bytes, @max_log_bytes);
            INSERT INTO @results VALUES
            (
                @gname, @gkind, @ok,
                CASE WHEN @ok = 1
                     THEN N'open-tran log footprint within threshold'
                     ELSE N'open-tran log footprint exceeds threshold or unknown' END
            );
        END
        -- ---- WORKED GUARD: app_allowlist --------------------------------------
        -- The blocker's program/app (context $.blocker_app) must appear in the guard's
        -- allowed_apps list (config_json $.allowed_apps). Empty/absent list => fail safe
        -- (nothing is allow-listed yet, so an auto-kill must route to APPROVAL). Unknown
        -- blocker app => fail safe.
        ELSE IF @gname = N'app_allowlist'
        BEGIN
            DECLARE @blocker_app NVARCHAR (256) = JSON_VALUE(@context, N'$.blocker_app');
            DECLARE @allow_count INT =
                (SELECT COUNT(*) FROM OPENJSON(@gcfg, N'$.allowed_apps'));
            DECLARE @app_ok BIT =
                CASE
                    WHEN @blocker_app IS NULL OR @allow_count = 0 THEN 0   -- unknown app / empty allowlist => fail safe
                    WHEN EXISTS (SELECT 1 FROM OPENJSON(@gcfg, N'$.allowed_apps')
                                 WHERE [value] = @blocker_app) THEN 1
                    ELSE 0
                END;
            INSERT INTO @results VALUES
            (
                @gname, @gkind, @app_ok,
                CASE WHEN @app_ok = 1 THEN N'blocker app is on the safe allowlist'
                     WHEN @blocker_app IS NULL THEN N'blocker app unknown — fail safe'
                     WHEN @allow_count = 0 THEN N'allowlist empty — fail safe (route to APPROVAL)'
                     ELSE N'blocker app not on the safe allowlist' END
            );
        END
        -- ---- WORKED GUARD: not_system -----------------------------------------
        -- The blocker must NOT be a system/backup/replication/Agent/HADR session. We fail
        -- the guard if EITHER the context flags a system spid ($.blocker_is_system = true /
        -- spid <= 50) OR the blocker app matches a denied program prefix (config $.deny_programs).
        -- Unknown app => fail safe.
        ELSE IF @gname = N'not_system'
        BEGIN
            DECLARE @ns_app  NVARCHAR (256) = JSON_VALUE(@context, N'$.blocker_app');
            DECLARE @ns_spid INT            = TRY_CONVERT(INT, JSON_VALUE(@context, N'$.blocker_spid'));
            DECLARE @ns_is_system BIT       =
                CASE WHEN LOWER(ISNULL(JSON_VALUE(@context, N'$.blocker_is_system'), N'')) = N'true' THEN 1 ELSE 0 END;

            DECLARE @denied BIT =
                CASE WHEN @ns_app IS NULL THEN 1   -- unknown app => treat as possibly-system => fail safe
                     WHEN EXISTS (SELECT 1 FROM OPENJSON(@gcfg, N'$.deny_programs')
                                  WHERE @ns_app LIKE N'%' + [value] + N'%') THEN 1
                     ELSE 0 END;
            DECLARE @sys_ok BIT =
                CASE WHEN @ns_is_system = 1 THEN 0
                     WHEN @ns_spid IS NOT NULL AND @ns_spid <= 50 THEN 0   -- reserved/system spid range
                     WHEN @denied = 1 THEN 0
                     ELSE 1 END;
            INSERT INTO @results VALUES
            (
                @gname, @gkind, @sys_ok,
                CASE WHEN @sys_ok = 1 THEN N'blocker is a non-system user session'
                     WHEN @ns_app IS NULL THEN N'blocker app unknown — cannot prove non-system — fail safe'
                     ELSE N'blocker is (or may be) a system/backup/replication/Agent/HADR session' END
            );
        END
        -- ---- WORKED GUARD: victim_count ---------------------------------------
        -- Blocking duration AND victim count must BOTH exceed the configured thresholds
        -- (config $.min_victims, $.min_block_seconds) before an auto-kill is worth it.
        -- Missing either live fact => fail safe.
        ELSE IF @gname = N'victim_count'
        BEGIN
            DECLARE @victims       INT = TRY_CONVERT(INT, JSON_VALUE(@context, N'$.victim_count'));
            DECLARE @block_seconds INT = TRY_CONVERT(INT, JSON_VALUE(@context, N'$.block_seconds'));
            DECLARE @min_victims   INT = TRY_CONVERT(INT, JSON_VALUE(@gcfg, N'$.min_victims'));
            DECLARE @min_seconds   INT = TRY_CONVERT(INT, JSON_VALUE(@gcfg, N'$.min_block_seconds'));
            DECLARE @vc_ok BIT =
                CASE WHEN @victims IS NULL OR @block_seconds IS NULL
                       OR @min_victims IS NULL OR @min_seconds IS NULL THEN 0   -- missing facts => fail safe
                     WHEN @victims >= @min_victims AND @block_seconds >= @min_seconds THEN 1
                     ELSE 0 END;
            INSERT INTO @results VALUES
            (
                @gname, @gkind, @vc_ok,
                CASE WHEN @vc_ok = 1 THEN N'victim count and blocking duration exceed thresholds'
                     ELSE N'victim count / blocking duration below threshold or unknown — fail safe' END
            );
        END
        -- ---- any other named guard: fail safe ---------------------------------
        ELSE
        BEGIN
            INSERT INTO @results VALUES
            (
                @gname, @gkind, 0,
                N'guard has no evaluator — failing safe (route to APPROVAL)'
            );
        END;

        FETCH NEXT FROM g INTO @gname, @gkind, @gcfg, @genabled;
    END;

    CLOSE g;
    DEALLOCATE g;

    -- All passed only if no row failed.
    SET @all_passed = CASE WHEN EXISTS (SELECT 1 FROM @results WHERE passed = 0) THEN 0 ELSE 1 END;

    -- Build the audit JSON array.
    SET @results_json =
    (
        SELECT
            guard  = guard_name,
            kind   = guard_kind,
            passed = CONVERT(BIT, passed),
            reason = reason
        FROM @results
        FOR JSON PATH
    );
    SET @results_json = ISNULL(@results_json, N'[]');
END;
GO
