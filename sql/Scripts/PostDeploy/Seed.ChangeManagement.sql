/*
  Seed.ChangeManagement.sql — idempotent CM-2/CM-3a seed content (ADR-013 / CHANGE_MANAGEMENT.md).
  Included by Script.PostDeployment.sql via :r. Safe to run repeatedly.

  SCOPE:
    1. CM-2 §2.2(a): stamp service_impact / validation_requirement / change_class on the TEN
       action codes that exist today (Seed.RemediationEngine.sql). Unlike script_template /
       guard_set (operator-tunable content, never overwritten on re-publish), these are pure
       governance CLASSIFICATION columns this design introduces — every publish re-asserts the
       shipped classification so a customer who edited script_template keeps their edit while
       the impact model stays in sync with the documented canon. This mirrors how tier itself
       is a fixed part of the shipped catalog, not an operator-tunable field.
    2. CM-3a config keys: change_managed rung + friends, seeded as their v1 DEFAULT (documented
       "reserved — activates in v1.1"). Zero behaviour change: change_request_always defaults 0,
       remediation_mode is untouched by this seed (Seed.Config.sql already owns it and this file
       must not fight that ownership — so these are ADDITIVE new keys only).

  SECURITY (ADR-010): no secrets. No instance-specific data.
*/

-------------------------------------------------------------------------------
-- CM-2 §2.2(a): impact classification for the ten action codes shipped today.
-- Unseeded/unknown action codes keep the table DEFAULT (SERVICE_AFFECTING / advisory /
-- normal) — the conservative fallback per §2.2.
-------------------------------------------------------------------------------
UPDATE tgt
    SET tgt.service_impact         = src.service_impact,
        tgt.validation_requirement = src.validation_requirement,
        tgt.change_class           = src.change_class
FROM [adba].[action_catalog] AS tgt
JOIN (VALUES
        -- action_code           service_impact             validation_requirement  change_class
        (N'update_statistics', N'PERFORMANCE_IMPACTING', N'advisory',      N'standard'),
        (N'clear_single_plan', N'NON_IMPACTING',          N'not_applicable', N'standard'),
        (N'cycle_errorlog',    N'NON_IMPACTING',          N'not_applicable', N'standard'),
        (N'retry_job',         N'NON_IMPACTING',          N'not_applicable', N'standard'),
        -- grow_file: CONDITIONAL in the design (data+IFI=NON_IMPACTING, log/large=PERFORMANCE);
        -- v1 resolves CONDITIONAL to its documented worst-case class statically (no guard probe
        -- yet — v1.1), so it is seeded PERFORMANCE_IMPACTING (not the maximal SERVICE_AFFECTING:
        -- a file-grow is never service-affecting on its own, per the design's own rationale).
        (N'grow_file',         N'PERFORMANCE_IMPACTING', N'not_applicable', N'standard'),
        (N'run_backup',        N'PERFORMANCE_IMPACTING', N'not_applicable', N'standard'),
        (N'run_checkdb',       N'PERFORMANCE_IMPACTING', N'advisory',      N'standard'),
        (N'index_rebuild',     N'SERVICE_AFFECTING',     N'required',      N'normal'),
        (N'kill_blocker',      N'SERVICE_AFFECTING',     N'not_applicable', N'emergency'),
        (N'repair_corruption', N'SERVICE_AFFECTING',     N'not_applicable', N'emergency'),
        (N'fix_config_drift',  N'PERFORMANCE_IMPACTING', N'advisory',      N'normal'),
        (N'remove_crash_dumps', N'NON_IMPACTING',        N'not_applicable', N'standard')
     ) AS src ([action_code], [service_impact], [validation_requirement], [change_class])
    ON tgt.[action_code] = src.[action_code]
WHERE tgt.[service_impact]         <> src.[service_impact]
   OR tgt.[validation_requirement] <> src.[validation_requirement]
   OR tgt.[change_class]           <> src.[change_class];
GO

-------------------------------------------------------------------------------
-- CM-3a config keys (adba.config): change_managed rung + scheduling/validation dials.
-- All ADDITIVE — Seed.Config.sql owns remediation_mode itself and is not touched here.
-- Every key documented "reserved" is accepted by the config surface but has ZERO live
-- reader in v1 (CM-3a AC2: no code path writes/reads these for behaviour yet).
-------------------------------------------------------------------------------
MERGE [adba].[config] AS tgt
USING (VALUES
        -- key                                       value   data_type  description                                                                          is_secret_ref
        (N'change_request_always',                   N'0',   N'bool',   N'Reserved (v1.1): create adba.change_request rows even below change_managed mode.',    0),
        (N'change_authority_default',                 N'native', N'string', N'Reserved (v1.1): instance default change_authority (native|external|dual_mirror).', 0),
        (N'change_approvals_required_default',        N'1',   N'int',    N'Reserved (v1.1): default native CAB size (adba.application.approvals_required).',     0),
        (N'change_validation_enforce',                N'1',   N'bool',   N'Reserved (v1.1): honour action_catalog.validation_requirement (0 = advisory-only).',  0),
        (N'change_max_schedule_horizon_hours',        N'168', N'int',    N'Reserved (v1.1): approved-but-unexecuted staleness bound before re-approval.',         0),
        (N'change_unschedulable_escalate_hours',      N'24',  N'int',    N'Reserved (v1.1): empty-window-intersection escalation deadline.',                      0),
        (N'change_pir_cycles',                        N'3',   N'int',    N'Reserved (v1.1): collection cycles to re-sample for the post-implementation review.', 0),
        (N'change_attestation_period_days',           N'90',  N'int',    N'Reserved (v1.1): catalog re-attestation digest cadence.',                              0),
        (N'change_health_gate',                       N'0',   N'bool',   N'Reserved (v1.x, DevOps preset): suppress optional changes while instance unhealthy.',  0)
      ) AS src ([config_key], [config_value], [data_type], [description], [is_secret_ref])
    ON tgt.[config_key] = src.[config_key]
WHEN NOT MATCHED BY TARGET THEN
    INSERT ([config_key], [config_value], [data_type], [description], [is_secret_ref])
    VALUES (src.[config_key], src.[config_value], src.[data_type], src.[description], src.[is_secret_ref]);
GO
