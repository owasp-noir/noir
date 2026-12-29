# Effect cross-file resolution cost

## What changed

The Effect analyzer looks up imports in the scan's existing file index. Within a project it caches each importing directory and specifier, including failed resolutions. Consumers below the same workspace manifest can share one sibling lookup. The standalone extractor still builds an index from its input paths.

An endpoint file now keeps its directly exported names. A star lookup can rule out a name without parsing that file again unless the file also forwards exports. A direct schema lookup may defer validation to schema extraction. A subsequent star lookup still checks the provider's actual exports. The [regression tests](../spec/unit_test/miniparser/ts_effect_link_cost_spec.cr) count source reads and path probes separately from elapsed time.

## Accuracy checks

The reference is the Effect runtime registry for the five contract scopes pinned in the [first evaluation](typescript-effect-projects.md) and the [re-export evaluation](typescript-effect-reexports.md). Use the same source directories, versions and [reader](../scripts/evaluate_effect_projects.mjs). Compare exact method and path pairs, then top-level request keys and locations per pair. This sample measures declared contracts only.

Both revisions in [#4858](https://github.com/owasp-noir/noir/pull/4858) matched all 147 routes and 293 fields in the five unmodified projects, with zero extra or missing entries. Count each project separately. One method and path combination occurred in three projects and the other 144 occurred in one project each. Dropping the project from the key would collapse 147 observations into 145 distinct pairs. The archived reports contained no duplicate route or field keys within a project.

A default CLI scan retained the same Effect paths, fields and source locations as the baseline Effect-only scan. Excluding each of the five files of the `effect_exports` fixture individually preserved the baseline results, including the unprefixed groups when the index was excluded.

For two controlled experiments, start each run with a fresh copy of JSON Resume's source tree. Select one of the 30 groups in the order of the parent API's `.add` calls. Preserve other imports, including other names imported from the same file. Compare the entire result with the original 110 routes and 177 fields each time.

1. Repeat the [30 forwarding variations](typescript-effect-reexports.md#independent-regression-checks), alternating a renamed export with a namespace import.
2. In another 30 runs, use a namespace import from a new module with two star exports. One forwards the selected group's module. The other forwards a file containing only `export default function GroupName() {}`, substituting the selected identifier. Mount the group through the namespace. A star omits the default export, so that function's local name cannot hide the group. Two distinct named exports would be ambiguous.

The [archived counts](typescript-effect-accuracy-runs.csv) have one row per experiment, revision and run. Each experiment compares all 110 JSON Resume routes in each of 30 runs. Each route belongs to exactly one of the 30 groups, so it is selected once and serves as a control in the other 29 runs. These repeated observations are separate from the five project totals.

| Experiment | Revision | Exact runs (routes and fields) | Selected routes matched | All route observations (TP / FP / FN) |
|---|---|---:|---:|---:|
| Forwarding | Before | 30/30 | 110/110 | 3,300 / 0 / 0 |
| Forwarding | After | 30/30 | 110/110 | 3,300 / 0 / 0 |
| Default function | Before | 0/30 | 0/110 | 3,190 / 110 / 110 |
| Default function | After | 30/30 | 110/110 | 3,300 / 0 / 0 |

For each experiment and revision, count rows with `differing_keys = 0` to get exact runs. Sum `selected_matched` and `selected` for the selected-route fraction. A matched route requires the same method and path. A differing key is a method and path present on only one side or one whose request fields differ. A field-only difference can fail an exact run even when every route matches, so the difference count alone cannot recover route FP and FN.

The default-function baseline matched all 3,190 control observations and missed every selected prefix. This gives 96.67% recall across all observations and 0% recall on the selected groups. Each misplaced route counts once as an extra and once as missing. Thus 110 false positives and 110 false negatives describe 110 misplaced routes.

## Benchmark

Use Crystal 1.22.0 on Linux. Build the [same benchmark](../scripts/benchmark_effect_projects.cr) against the extractor at `f3616f08e` and against the updated extractor. Copy the current harness into a disposable baseline checkout. Both builds use project mode.

```bash
scripts/compile_gate.sh crystal build scripts/benchmark_effect_projects.cr --release \
  --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/benchmark_effect_projects
taskset -c 3 bin/benchmark_effect_projects "$work"/{resume,motel,warehouse,warp,worker}/src --links
```

The optional `--links` argument adds 30 generated cases. Each layout uses 2, 4, 8, 16, 32 and 64 groups or consumers. Named and star exports use one index and one source per group. The remaining layouts share a schema locally, through a sibling workspace or alongside 100 unrelated files per consumer. Each timed extraction must return every expected GET path in order and exactly the expected query fields. The checks run outside the timer.

Run 30 pairs of processes on one pinned CPU, alternating which build runs first. Each process warms up once and takes the median of nine extractions per input. The table reports medians across processes, before → after. Timings include in-memory extraction and standalone path indexing. They exclude file reads, input generation and CLI startup. Allocated bytes measure managed allocations during extraction. Native allocations and peak RSS are outside this measurement.

| Input | Wall ms | CPU ms | Allocated bytes |
|---|---:|---:|---:|
| JSON Resume | 43.119 → 44.392 | 43.115 → 44.376 | 1,005,480 → 829,248 |
| Motel | 7.918 → 6.879 | 7.912 → 6.874 | 106,872 → 92,744 |
| Effect Warehouse App | 1.489 → 1.329 | 1.487 → 1.325 | 49,304 → 45,208 |
| TeamWarp | 2.791 → 2.170 | 2.787 → 2.165 | 83,048 → 55,792 |
| Effect Worker | 2.061 → 1.806 | 2.057 → 1.734 | 104,248 → 81,280 |
| named/64 | 3.397 → 2.541 | 3.391 → 2.538 | 404,968 → 312,112 |
| stars/64 | 40.607 → 3.361 | 40.603 → 3.358 | 5,665,064 → 439,264 |
| shared/64 | 4.378 → 3.587 | 4.374 → 3.584 | 442,592 → 348,496 |
| workspace/64 | 5.678 → 4.168 | 5.674 → 4.165 | 825,704 → 397,184 |
| unrelated/64 | 28.559 → 10.120 | 28.553 → 10.115 | 2,690,416 → 2,160,224 |

All 30 generated cases had lower median wall time, CPU time and managed allocations. With 64 star exports the new version took less time in every pair. It still checks each potential conflicting export. The reduction comes from avoiding repeated module resolution and parsing.

All five projects allocated fewer managed bytes in every pair. JSON Resume allocated 17.5% less at the median. Its wall time median increased by 3.0% overall, but the first 15 pairs showed a 1.4% increase and the second 15 showed a 6.7% decrease.

## How much does pairing matter?

The [archived measurements](typescript-effect-link-pairs.csv) contain the five projects from the same 30 process pairs as the table above. Each row gives the before and after process medians for wall time, CPU time and managed bytes. Odd pairs ran the baseline first and even pairs ran the updated build first.

The original comparison uses `100 × (median(after_ms) / median(before_ms) − 1)`. Those two medians can come from different rounds. To keep each comparison within one round, compute `100 × (after_ms / before_ms − 1)` for each pair and take the median of the 30 changes. A negative change means less time. The order columns use the same calculation on 15 pairs each.

| Project | Change in wall medians | Median paired change | Baseline first | Updated first | Faster pairs |
|---|---:|---:|---:|---:|---:|
| JSON Resume | +2.95% | +2.28% | +3.34% | −1.30% | 13/30 |
| Motel | −13.12% | −8.26% | +1.33% | −11.42% | 17/30 |
| Effect Warehouse App | −10.80% | +0.93% | +5.73% | −6.87% | 14/30 |
| TeamWarp | −22.25% | −28.09% | −30.36% | −26.15% | 25/30 |
| Effect Worker | −12.35% | −18.35% | −15.69% | −20.08% | 20/30 |

TeamWarp and Effect Worker had negative median paired changes in both orders. The other three projects changed direction across orders. Effect Warehouse App also changed direction with the choice of summary. The measurements alone cannot separate execution order from changes in load on the shared machine.

For JSON Resume, omitting one pair at a time gave 30 estimates of the paired median, ranging from +1.71% to +2.84%. No single pair explains the increase, but the difference between orders makes a consistent slowdown uncertain. Managed bytes fell in all 30 pairs, with a median paired change of −17.52%. These checks reuse the original measurements and add no independent runs.

### How sensitive are the wall-time estimates?

Omitting one pair leaves 14 observations in one execution order and 15 in the other. To keep the counts equal, omit one pair from each order and take the median of the remaining 28 percentage changes. The 15 × 15 choices give 225 overlapping subsets, each with 14 pairs in each order. Their range describes sensitivity to omissions in this archive. It cannot estimate uncertainty across new runs.

For a separate check, sort all 30 paired percentage changes for each project and take the 10th and 21st values, counting from one. For independent continuous observations with a common median, this interval covers that median with probability 95.72% under repeated sampling. This coverage applies to each project separately. Shared load and alternating execution order can violate those assumptions, so treat these bounds as descriptive.

| Project | Paired median | Range after balanced omissions | Subsets with a negative median | 10th to 21st values |
|---|---:|---:|---:|---:|
| JSON Resume | +2.28% | +1.57% to +3.09% | 0/225 | −15.48% to +16.25% |
| Motel | −8.26% | −11.29% to −3.63% | 225/225 | −27.01% to +5.20% |
| Effect Warehouse App | +0.93% | −3.14% to +2.54% | 63/225 | −17.36% to +22.40% |
| TeamWarp | −28.09% | −29.98% to −26.36% | 225/225 | −37.99% to −8.99% |
| Effect Worker | −18.35% | −20.27% to −16.15% | 225/225 | −32.29% to +2.85% |

JSON Resume's median stayed positive in all 225 subsets, yet the interval from the full sample spans zero. The data leave both a slowdown and a speedup plausible. TeamWarp is the only project whose wall-time interval lies entirely below zero. Effect Warehouse App is the only one whose median changed sign across the subsets.
