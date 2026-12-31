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
and at round 79 produced:

| Fixture result | Base | Round 79 |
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
| Final `just check` | Formatting and Ameba passed |
| CLI build and fixture comparison | Passed at round 79; later source changes require fresh CI coverage |
| Final local full-suite attempt | Compiler remained in code generation; tests had not started at report time |

The large local suite compilation was started before the last source changes,
so its output cannot validate the final tree. The repository's no-cancellation
instruction was respected. Final-head full CI, including fresh CLI compilation
and the functional fixture, must pass before merge; its result is tracked on
the pull request rather than inferred from the base run or a stale binary.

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
A concurrent local full-suite compiler was active during these measurements;
wall times are provisional microbenchmark observations. Allocations are Crystal
GC total allocated bytes, not peak RSS or retained memory.

| Case and checked count per sample | Base ms | Final ms | Base allocated bytes | Final allocated bytes |
| --- | ---: | ---: | ---: | ---: |
| 1,000 cached DTO field lookups; 100,000 fields | 787.090 | 1.002 | 164,549,104 | 1,056,032 |
| 1,000 DTO metadata lookups; 80,000 members | 66.974 | 74.709 | 17,264,368 | 17,200,096 |
| 400 decorated controllers | 16.483 | 15.787 | 1,293,184 | 1,530,784 |
| 1,000 routes sharing a contract schema | 23.112 | 17.353 | 1,120,128 | 1,132,592 |
| 20,000 contract path-slot checks; zero query fields | 33.802 | 2.158 | 8,319,936 | 0 |
| 20 projections of 2,400-field DTO; 24,000 members | 598.981 | 42.619 | 5,285,968 | 7,407,440 |

Repeated DTO field expansion allocated 99.36% fewer bytes. Reused path-slot
checks eliminated measured steady-state allocations. Wide projections traded
40.13% more allocation for indexed membership and lower time. Decorator parsing
allocated 18.37% more, shared-contract parsing allocated 1.11% more, and metadata
lookups took 11.55% longer in this run. These costs are retained explicitly;
the results do not establish an overall scan speedup or a peak-memory reduction.
