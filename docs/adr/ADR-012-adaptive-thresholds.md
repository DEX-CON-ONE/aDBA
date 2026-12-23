# ADR-012 — Adaptive, self-tuning thresholds (deterministic baselines, no machine learning)

- Status: **Accepted**, implemented (see [adaptive-thresholds-impl.md](../adaptive-thresholds-impl.md))
- Date: 2026-06-27
- Source: **D8**; builds on D3 (no AI in v1), ADR-006 (proactive perf loop), [R4](../research/R4-operational-canon.md) baseline guidance, check catalog (R4 Domains A–J)

## Context

Static, hand-picked thresholds are wrong for almost every server: the value that means "fine" on a busy OLTP box is an emergency on an idle reporting replica, and vice-versa. The research (R4) calls for **baseline-aware** detection rather than hardcoded numbers, and ADR-006's proactive loop is explicitly written to compare each signal to its **baseline**, "never the 300-PLE myth".

D8 makes this a product-wide requirement: **aDBA must self-improve over time**, dynamically adjusting each check's threshold **per instance** so it adapts to that server's normal as workload and resources shift. The constraint is **D3 — no AI/LLM in v1**. So v1 must achieve adaptiveness with **deterministic, statistical** methods, not machine learning. Machine-learning anomaly detection is out of scope.

This ADR records *how* aDBA computes and applies dynamic thresholds in v1, and where the boundary to machine learning sits.

## Decision

Adopt **deterministic, baseline-driven dynamic thresholds** for the v1 check catalog. A check no longer compares a signal to a static constant; it compares to a **dynamic threshold computed from the metric's own rolling baseline** for that instance (and, where relevant, that database), guarded by a static floor/ceiling and overridable by an operator.

### (a) Baselines — reuse what SQLWATCH already collects

SQLWATCH already maintains baseline data (e.g. `sqlwatch_config_baseline` and the `sqlwatch_logger_*` history). aDBA computes **rolling per-metric baselines** per instance from that history rather than introducing a parallel collection path:

- **Rolling window** (e.g. trailing N days) per metric per instance/database.
- **Distribution stats:** mean, **standard deviation**, and key **percentiles** (e.g. p50/p95/p99).
- **Seasonality:** **day-of-week and hour-of-day** buckets, so "normal at 02:00 Sunday" differs from "normal at 10:00 Monday".
- **EWMA** (exponentially-weighted moving average) so recent behaviour is weighted over stale history and the baseline tracks gradual workload drift.

All of these are closed-form statistics — **no model training, no AI** (D3-safe).

### (b) Dynamic threshold function

Each check references a **dynamic threshold = f(baseline, sensitivity)** rather than a constant, e.g. a band such as `baseline_mean ± k·std-dev` or a percentile cut (`> p95`) selected per check, scaled by a per-check **sensitivity** setting in `adba.config`.

- **Static floor/ceiling guard.** Every dynamic threshold is clamped to a configured `[floor, ceiling]` so a pathological or sparse baseline can never produce an absurd threshold (e.g. free-space alerting must never relax below a hard safety floor regardless of baseline). This is the safety net on top of the statistics.
- **Self-adjusting.** As the rolling baseline shifts with workload/resource changes, the computed threshold moves with it — this is the "self-improves over time" behaviour, achieved purely by recomputation on fresh data.
- **Operator pin / override.** An operator can **pin** a check to a fixed threshold or override the sensitivity / floor / ceiling per check (DB > instance > global precedence, consistent with the config-as-data model). A pinned check ignores the baseline until unpinned.

### (c) Where it plugs in

- **Check catalog (R4 / E2).** The check framework (`adba` wrapper over SQLWATCH `usp_sqlwatch_internal_process_checks`) resolves each check's threshold through the dynamic-threshold function at evaluation time, falling back to floor/ceiling and honouring pins/overrides.
- **Proactive perf loop (ADR-006).** ADR-006 already evaluates signals against baselines; this ADR formalises and generalises that mechanism across the whole catalog and gives it the EWMA/seasonality/guard structure. ADR-006 feeds from, and should consume, these dynamic thresholds.

### (d) Determinism / D3 boundary

- **v1 (this ADR):** deterministic statistics only — rolling baselines, percentile + std-dev bands, day-of-week/hour seasonality, EWMA, static guards. Fully explainable and reproducible; no AI. **Within D3.**
- **Out of scope:** ML-based anomaly detection, learned multivariate/seasonal models, and narrative insight. The baseline tables and threshold history would be a clean input for such work later, but nothing in the product depends on it.

## Consequences

- Thresholds become **per-instance and self-tuning** without any AI, satisfying D8 while staying inside D3.
- Reuses existing SQLWATCH baseline collection — no new collector burden; aDBA adds the computation + threshold-resolution layer.
- Adds configuration surface (sensitivity, floor, ceiling, pin/override per check) that must live in `adba.config_*` with the standard DB > instance > global precedence.
- Sparse/young instances (insufficient history) must **fail safe to the static floor/ceiling** until a baseline matures — the guard makes a cold start safe.
- Explainability is preserved: every fired check can report the baseline, the computed threshold, and the deviation that triggered it (this also feeds ADR-006's detailed-notification "evidence" block).

## Follow-ups (not done in this ADR)

- **Amend ADR-006** to explicitly **consume the dynamic-threshold function** (and the EWMA/seasonality/guard structure) rather than describing baseline comparison ad hoc. Listed here as a follow-up; ADR-006 is **not** rewritten here.
- Add database > instance > global precedence for sensitivity, floor, ceiling and pin overrides.
- Define a minimum-history policy per check domain.

## Changelog
- 2026-06-27: Decision recorded.
