# TypeScript analyzer validation

Base: `c0932b9b6e3e55d3e08ece9abee50c5b56829230` on `main`.
The numbered changes and their focused regression results are recorded in
[typescript_rounds.md](typescript_rounds.md), with one English commit per round.

## Accuracy and review

The changes cover DTO keys, imported and inherited field metadata, mapped types,
finite projections, nullable and tuple annotations, and proven Zod compositions.
Negative cases cover mutable or shadowed bindings, foreign helper imports,
callable fields, asynchronous factories, unresolved generic substitutions, and
static or runtime-private decorated methods. Dynamic dictionaries and unproven
wrappers remain opaque instead of contributing guessed fields.

The added `nestjs_dto_precision` fixture has three expected routes and seven
expected named input parameters. Scanning the same fixture at the base revision
and at the final analyzer source produced:

| Fixture result | Base | Final source |
| --- | ---: | ---: |
| Expected routes found | 3 / 3 | 3 / 3 |
| Extra static-method route | 1 | 0 |
| Expected named parameters found | 0 / 7 | 7 / 7 |
| Opaque body placeholders | 1 | 0 |

These are fixture results, not corpus-wide precision or recall measurements.
The final parser suite also checks the fixture's registered cross-file imports,
default export, nullable array items, and inherited enum metadata. The YAML
functional tester checks its complete endpoint and parameter inventory in CI.
The fixture's Zod 4.1.0 `pick` mask and `safeExtend(Extra.shape)` expression were
also executed against the published package: the resulting keys were exactly
`name` and `active`. This is not a runtime NestJS route census.

Source review checked AST lifetimes, import provenance, recursive cutoffs,
module-read locking, projection ordering, and cache result isolation. It found
an unlabeled tuple-rest schema defect, fixed with a regression in round 81.
The four new resolver result caches are capped at 512 entries each and belong
to one resolver instance. Returned field arrays and mutable schema collections
are detached from cached values. Module parsing still uses the existing source
reader; no framework adapter gained file walking or source reads.

## Local checks

| Check | Result |
| --- | --- |
| Base full suite | 16,670 unit and 47,793 functional examples; zero failures or errors |
| Final `just test-typescript` | 581 examples; zero failures, errors, or pending examples |
| `just test-low-memory` at round 83 | CLI: 108; runner: 50,434; core: 14,016 examples; all passed |
| Final `just check` | Formatting and Ameba passed |
| Fresh CLI build and scans at round 83 | Exact three-route/seven-parameter TypeScript inventory and a nonempty Crystal smoke scan |
| Crystal 1.22 CI on round 84 | 65,860 examples each in default and randomized order; all passed |
| Crystal 1.21 CI on round 84 | 17,140 unit and 48,720 functional examples; all passed |
| Windows CI on round 84 | 17,137 unit examples (12 platform skips) and 48,720 functional examples; zero failures or errors |

Round 84 integrates `main` at `a8acf2691` and applies the constrained compiler
profile (2 GiB initial heap, divisor 32, two markers) to the shared CI build.
The TypeScript parser source is unchanged by this integration.
Round 85 also compiles CI images with one LLVM module after repeated ARM64
compiler allocation failures. Published images retain their release default.

The local full run uses the repository's supported memory-constrained partitions.
CI retains the shared suite for checks across groups and example orders. The
final-head result, including Crystal 1.21 and fresh CLI compilation, is tracked on
the pull request and must pass before merge.

## Reproducible performance comparison

`scripts/bench_typescript.cr` checks output counts before reporting each sample.
Both revisions used Crystal 1.22.0, the same script, the default development
optimization level, and `--link-flags=-Wl,--no-export-dynamic`. Compile through
`scripts/compile_gate.sh`. For the base revision, use the same script with only
its relative require paths adjusted to the base checkout.

There were three alternating baseline/current pairs on the same pinned CPU.
Each process warmed up every case once, then measured five samples with an
explicit GC before each sample. The table reports the median of 15 samples per
case and revision, with `GC_MARKERS=2` and `GC_FREE_SPACE_DIVISOR=32`.
No local compiler or test worker was running during the final measurements.
Allocations are Crystal GC total allocated bytes, not peak RSS or retained memory.

| Case and checked count per sample | Base ms | Final ms | Base allocated bytes | Final allocated bytes |
| --- | ---: | ---: | ---: | ---: |
| 1,000 cached DTO field lookups; 100,000 fields | 758.080 | 0.923 | 164,546,016 | 1,056,032 |
| 1,000 DTO metadata lookups; 80,000 members | 57.619 | 73.079 | 17,263,952 | 17,200,608 |
| 400 decorated controllers | 13.375 | 15.079 | 1,293,184 | 1,530,800 |
| 1,000 routes sharing a contract schema | 18.604 | 20.230 | 1,120,304 | 1,132,608 |
| 20,000 contract path-slot checks; zero query fields | 20.693 | 2.028 | 8,319,776 | 0 |
| 20 projections of 2,400-field DTO; 24,000 members | 580.423 | 50.110 | 5,285,920 | 7,407,440 |

Repeated DTO field expansion allocated 99.36% fewer bytes. Reused path-slot
checks eliminated measured steady-state allocations. Wide projections traded
40.14% more allocation for indexed membership and lower time. Decorator parsing
allocated 18.37% more and took 12.74% longer; shared-contract parsing allocated
1.10% more and took 8.74% longer; metadata lookups took 26.83% longer while
allocating 0.37% less. These costs are retained explicitly. The results do not
establish an overall scan speedup or a peak-memory reduction.
