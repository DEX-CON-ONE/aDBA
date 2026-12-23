# ADR-006 — Proactive performance detect-and-fix loop

- Status: **Accepted.** Delivered through the check catalogue, adaptive thresholds (ADR-012) and the remediation engine; the separate `perf_signal` / `perf_finding` objects were not needed
- Date: 2026-06-27
- Source: D5, [R4](../research/R4-operational-canon.md) Domains E/J + Catalog 2

## Context
D5 asks aDBA to detect emerging performance issues *before they become a problem*, **auto-apply safe fixes**, **propose risky ones**, and emit a **detailed notification of what was done and why**.

## Decision
Layer a proactive loop on the existing collectors, classifying findings into `SAFE_FIX` (auto, via ADR-005 SAFE-AUTO) vs `PROPOSE` (APPROVAL card).

### Signals in (from existing `sqlwatch_logger_*` + targeted DMVs)
- Wait-stat deltas (`sqlwatch_logger_*wait*`); file IO latency snapshots (`sys.dm_io_virtual_file_stats`); plan-cache churn / single-use plan %; missing-index DMV impact; unused-index usage stats; stats staleness (`sys.dm_db_stats_properties.modification_counter`); **PLE vs per-box baseline** (never the 300 myth).

### Detect (`adba.usp_perf_evaluate`)
Compare each signal to its **baseline** (`ufn_sqlwatch_get_check_baseline` + aDBA rolling baselines) → write `adba.perf_finding` rows with: signal, evidence (the query + values), confidence, baseline deviation, and classification.

### Auto-fix (SAFE_FIX → ADR-005 SAFE-AUTO, window/guard-aware)
- Stale stats → `UPDATE STATISTICS` (concurrency-capped, window-aware).
- One regressed/bloated plan → single-plan eviction by `plan_handle`.
- Index reorg/rebuild stays **APPROVAL** but can be **pre-staged as a 1-click** for in-window execution.
Each safe fix → audited + a **detailed notification** (see below).

### Propose (PROPOSE → APPROVAL card)
Missing index, file growth, config drift, index rebuild → an actionable card with the exact script, guards, expected impact, and rollback. **Never auto-applied.**

### Verify (close the loop)
After a safe fix, the next cycle re-samples the same signal and records whether it improved; the result is appended to the finding and to the audit row.

### Detailed-notification model
A distinct template family in `adba.notification_template` (ADR-007). Every proactive action — auto or proposed — produces a notification containing: **what** was detected (signal + baseline deviation), **why** it matters, **evidence** (the underlying query/DMV values), **what was done** (or proposed), **before/after** estimate, **reversibility**, and **next review**.

## Consequences
- Performance detection is **baseline-aware** rather than relying on one fixed number for every server (R4).
- Safe perf fixes share ADR-005's window/guard/audit envelope — no new safety machinery.
- Risky perf fixes flow through the same approval/escalation fabric (ADR-008).
- The recoverability and availability checks (A, B, C, D, F, G) came first; the performance, index and statistics signals (E, J) feed this loop.
