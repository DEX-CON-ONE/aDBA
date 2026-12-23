# Adaptive baseline + dynamic-threshold subsystem — implementation (ADR-012)

This is the **engine** that lets a check compare a signal to a **per-instance dynamic
threshold** computed from that instance's own rolling history, instead of a hardcoded
constant. It is **deterministic / statistical only** (closed-form maths, no AI — D3).
It implements ADR-012 §a/§b/§c and is the baseline input ADR-006's proactive loop
consumes. It is **not** the check catalog or remediation engine — only the baseline /
threshold core, with three representative metrics wired to prove it end-to-end.

All objects live in schema **`adba`**; vendored SQLWATCH stays in `dbo`. No CLR,
TRUSTWORTHY OFF. Everything is idempotent (MERGE upserts; re-publish-safe CHECK form).

## Objects added

| Type | Object | Role |
|------|--------|------|
| Table (config) | `adba.baseline_metric` | One row per baselined metric: where to read it (`source_object`/`value_column`/`filter_predicate`), how to reduce it (`aggregation`, `baseline_window_days`, `use_seasonality`, `ewma_alpha`), how to threshold it (`direction`, `threshold_method`, `default_sensitivity`), the static `static_floor`/`static_ceiling` guard, and the operator pin (`is_pinned`/`pinned_warn`/`pinned_crit`). |
| Table (computed) | `adba.metric_baseline` | Computed rolling baseline per `(metric_key, sql_instance, database_name, seasonal_bucket)`: `mean, stddev, p50, p95, p99, ewma, min/max, sample_count, window bounds, computed_utc`. |
| Procedure | `adba.usp_baseline_refresh` | Recompute baselines from SQLWATCH history over each enabled metric's rolling window; idempotent MERGE; zero-history-safe. |
| Function (inline TVF) | `adba.ufn_dynamic_threshold` | Given metric + instance (+ optional db/bucket/current value/sensitivity) returns the effective warn/crit thresholds. |
| Function (scalar) | `adba.ufn_clamp_threshold` | The static floor/ceiling guard (NULL = unbounded on that side). |
| View | `adba.vw_metric_threshold` | Current effective threshold per metric/instance/bucket — the read surface for checks + the ADR-006 proactive loop. |
| Seed | `Scripts/PostDeploy/Seed.BaselineMetric.sql` | Idempotent MERGE seeding the three representative metrics. |

### Where the samples come from

A baseline is only useful in the unit its check compares. So one procedure holds the formula for
each metric, and both sides use it:

| Object | Role |
|--------|------|
| `adba.usp_metric_value` | The current value of one metric. The only place a formula lives. |
| `adba.usp_collect_metric_samples` | Runs at the start of every `aDBA - ProcessChecks` job and stores each metric in `adba.metric_sample` (most every 5 minutes, fragmentation daily). Counters are stored as the change since the previous sample. |
| `adba.usp_baseline_refresh` | Builds `adba.metric_baseline` from those samples. |
| `adba.ufn_metric_limits` | The thresholds in force now: pinned, learned, or none yet. |
| `adba.usp_metric_check` | What a check query calls: 0 = OK, 0.5 = warning, 1 = critical. |

`adba.metric_sample` keeps `metric_sample_retention_days` (default 35). The 13 metrics and their
floors are in `Seed.BaselineMetric.sql`.

### When a check starts to use its baseline

- **Free space (D1, D2) is pinned**: 20%/10% per database file, 15%/7% per volume. How much space
  is enough does not depend on how much there usually is. D1 counts space the file can grow into.
- **Page Life Expectancy and blocking (E3, F1)** use their fixed floor from the first minute.
- **Every other adaptive check stays silent** until its baseline has at least 20 samples and its
  first sample is 7 days old. Metrics with a weekly pattern (E1, D3, E2) need 20 samples for that
  hour of the week, which takes about two weeks.
- A value must go **beyond** a threshold. A metric that never moves cannot breach itself.

The floors keep a quiet server from alerting on trivial activity. They are starting points to tune
per instance, not measured limits.

## Threshold formula (the core)

`default_sensitivity` (overridable per call) maps to factors:

| sensitivity | k_warn | k_crit | pct_warn | pct_crit |
|-------------|--------|--------|----------|----------|
| low  | 3.0 | 4.0 | p95 | p99 |
| med  | 2.0 | 3.0 | p95 | p99 |
| high | 1.5 | 2.0 | p50 | p95 |

Higher sensitivity = fires sooner (smaller tolerated deviation).

**`threshold_method = 'stddev'`** — band around the EWMA-tracked centre
(`center = COALESCE(ewma, mean)`):

- direction `high` (larger worse): `warn = center + k_warn·stddev`, `crit = center + k_crit·stddev`
- direction `low` (smaller worse, e.g. PLE): `warn = center − k_warn·stddev`, `crit = center − k_crit·stddev`

**`threshold_method = 'percentile'`** — cut at an observed percentile:

- direction `high`: `warn = pct_warn`, `crit = pct_crit`
- direction `low`: the same cuts from the other end: `warn = p05`, `crit = p01` (`high`
  sensitivity: `p50` / `p05`)

**Guard (always last):** every raw threshold is clamped into `[static_floor, static_ceiling]`
via `adba.ufn_clamp_threshold` (NULL bound = unbounded that side). A sparse/pathological
baseline can never emit an absurd threshold.

**Pin / override:** `is_pinned = 1` returns `pinned_warn`/`pinned_crit` verbatim
(source `pinned`), ignoring the baseline (ADR-012 operator pin).

**Cold start:** no baseline row (or `sample_count = 0`) → this function returns the static guard
itself, source `floor_ceiling`. The checks do not act on that: they go through
`adba.ufn_metric_limits`, which gives no threshold until the baseline is mature (see above).

`ufn_dynamic_threshold` also accepts an optional `@current_value` and returns an
`is_breaching` flag (value past the crit threshold for that direction), so a check can
resolve threshold + verdict in one call.

## How seasonality is computed (ADR-012 §a)

When `use_seasonality = 1`, samples are bucketed by **day-of-week × hour-of-day**:
`adba.ufn_seasonal_bucket(snapshot_time)`, range `0..167`. Each bucket gets its own mean/stddev/percentiles/EWMA, so "normal at 02:00
Sunday" thresholds independently from "10:00 Monday". Non-seasonal metrics use the sentinel
bucket `-1`. The bucket does not depend on the connection's `DATEFIRST` or language.

## How EWMA is computed (ADR-012 §a)

EWMA weights recent behaviour over stale history so the baseline tracks gradual workload
drift. Computed **closed-form** (no recursion/CLR) over the window's time-ordered samples:

```
rn   = ROW_NUMBER() OVER (PARTITION BY bucket ORDER BY snapshot_time DESC) - 1   -- 0 = newest
ewma = SUM( (1-alpha)^rn · v ) / SUM( (1-alpha)^rn )
```

The most-recent sample carries weight 1; each older sample is decayed by `(1-alpha)`.
`alpha` is per-metric (`ewma_alpha`, default 0.3). This is the normalized steady form of the
recursive EWMA and is fully deterministic/reproducible.

## Refresh proc safety

- **Source whitelist:** `source_object` must resolve to **`adba.metric_sample`** or a real
  **`dbo.sqlwatch_*`** table/view, else the metric is skipped — config-as-data cannot widen the read surface beyond the
  vendored logger layer.
- **Column validation:** `value_column` (and the optional db column) are checked against
  `sys.columns` and quoted with `QUOTENAME`; `filter_predicate` rejects `;`, comment and
  `xp_` tokens before being appended inside the generated `WHERE`.
- **Idempotent:** MERGE keyed on the full grain; buckets that fall out of the window are
  pruned for the processed metric(s).
- **Zero-history safe:** a metric with no in-window rows contributes no buckets — a no-op,
  never an error. Per-metric failures are caught and logged so one bad metric can't abort
  the run.

## Consumed by

- **Check framework (R4 / E2)** — resolve each check's threshold through
  `adba.vw_metric_threshold` / `ufn_dynamic_threshold` at evaluation time.
- **Proactive perf loop (ADR-006)** — feeds from these dynamic thresholds (ADR-006 amendment
  is a listed ADR-012 follow-up).

## Tests (tSQLt, in `tests/sql/TestClass.aDBA.sql`)

Object existence + seed presence; clamp floor/ceiling/NULL behaviour; stddev/high band maths;
ceiling-guard clamp; pin override; cold-start fallback; refresh zero-history no-op; refresh
happy-path stats (mean/sample_count) from a synthetic series. `tests/sql/EndToEnd.aDBA.sql` proves
that all 13 metrics collect, that a young or steady baseline raises nothing, and that a real change
does.

## Known limits

- Per-DB > instance > global precedence for sensitivity/floor/ceiling/pin overrides (ADR-012
  models the pin only; precedence is not implemented yet).
- Per-domain cold-start / minimum-history policy (ADR-012).
- `data_file_read_latency_ms` has a baseline but no shipped check compares it yet.
