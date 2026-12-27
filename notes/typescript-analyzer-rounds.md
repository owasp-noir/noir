# TypeScript analyzer improvement rounds

Initial base: `main` at `b2455969bbd52ed26faa7473c685966790aabf50`.
Final integration and benchmark base: `main` at
`48097aa73d6995c5a0723be0282c1d56668c9ad9`.
Branch: `improve/typescript-analyzer`.

Each round records a distinct investigation and its regression case or
measurement. Counts and measurements below are filled from actual runs.
The scope is the shared ts-rest, oRPC and Effect contract reader, and the
TypeScript decorator adapters that share the NestJS engine.

## Round log

| Round | Investigation | Evidence |
| --- | --- | --- |
| 01 | Resolve the current remote main and inspect analyzer boundaries | Clean branch created at the base above; parser work stays in the miniparser. |
| 02 | Establish failing contract cases before changing production code | 31 examples: 25 failures and six passing controls on the original parser. |
| 03 | Resolve literal method/path bindings and shorthand properties | Constant and shorthand regression. |
| 04 | Resolve concatenated paths without evaluating unknown operands | Literal concatenation regression. |
| 05 | Look through asserted aliases in template substitutions | Template and alias regression. |
| 06 | Decode string and template escape sequences | Hex and Unicode path regression. |
| 07 | Unwrap schema assertions and named object shapes | Asserted schema and shape regression. |
| 08 | Read spread route metadata and prefix options | Spread configuration regression. |
| 09 | Distinguish computed literal keys from dynamic keys | Computed-key regression. |
| 10 | Apply the final configuration property after spreads | Property precedence regression. |
| 11 | Consume named router objects and their aliases under one prefix | Named router and duplicate-root regressions. |
| 12 | Restrict ts-rest route wrappers to query/mutation | Arbitrary function decoy regression. |
| 13 | Validate HTTP methods and distinguish defaults from unknown values | Invalid and dynamic method regressions. |
| 14 | Resolve named oRPC route configuration | Named oRPC config regression. |
| 15 | Exclude Hapi-style handlers hidden in spreads | Hapi spread decoy regression. |
| 16 | Collect request fields from Zod union branches | Union and repeated-field regression. |
| 17 | Collect discriminated union fields | Discriminated union regression. |
| 18 | Read both Zod intersection operands | Intersection regression. |
| 19 | Collect Effect Schema.Union fields | Effect union regression. |
| 20 | Support Zod safeExtend | Safe extension regression. |
| 21 | Resolve named pick masks and false entries | Named pick-mask and spread-override regressions. |
| 22 | Preserve fields masked with false in omit | Omit-mask regression. |
| 23 | Deduplicate composite fields and preserve a literal ellipsis key | Merge, repeated input and literal-key regressions; hash-based dedup avoids quadratic comparisons. |
| 24 | Preserve header/cookie locations when their names also occur in the URL | Wire-location collision regression. |
| 25 | Cache shared schema declarations without retaining every inline node | Pick/merge isolation regression; benchmark checks all field counts. |
| 26 | Resolve longer schema aliases and terminate cycles | Alias-depth, schema-cycle and config-cycle regressions. |
| 27 | Respect mutable bindings, local declarations, parameters and defaults | Mutable-binding, parameter, local-binding and default-value controls. |
| 28 | Check generator, loop, switch, named-function, computed-method and hoisted var bindings | Five additional scope regressions, including nested-function and computed-method controls. |
| 29 | Bound repeated spreads and expanded literal output | A 16-level ternary spread graph and expanded-string regressions. |
| 30 | Build path-name indexes once per field batch without retaining empty route caches | Prefix/field-batch regression; empty routes keep their original object layout. |
| 31 | Skip undecorated sources and preserve grammar/member boundaries | Three new decorator cases and three existing decorator cases. |
| 32 | Admit spaced oRPC route calls built on a local base | Source fixture contains no direct oRPC import and uses `.route (`. |
| 33 | Align decorator adapters, detector gates and cross-file literal indexes | Source-only tsoa fixture uses .mts, .cts and .tsx, including an imported .mts path constant; 18 detector examples. |
| 34 | Investigate the existing 60,000-endpoint Effect performance bound | An initial full run exceeded three seconds. Avoid generic chain work for plain endpoints and group links; isolated follow-up is 1.90 seconds with the same three-second limit. |
| 35 | Review class-expression, local generator, abstract-class and enum shadowing | Three additional regression cases, including an unrelated-class positive control; all three first failed before the scope fix. |
| 36 | Compare performance and allocation with fixed generated inputs | 11 alternating release process pairs, nine iterations per scenario; exact counts verified in every iteration. Results are recorded below. |
| 37 | Review the final diff and integrate the latest main | Integrated 48097aa73 without conflicts; application build, 57 focused examples, exact CLI assertions and lint of 2,424 files pass. Full staged timing failure and baseline control are recorded below. |

## Validation

The final focused parser run passes 57 examples. The original 31-case
reproduction executable reports 25 assertion failures. Later cases cover
review findings and controls rather than changing the original baseline.
Tests are compiled together so the investigation rounds do not require one
application compilation per case.

The original scan's new TypeScript fixtures report zero oRPC endpoints,
two ts-rest decoys, one correct computed-method control and zero tsoa
endpoints. Eight of the nine expected endpoints are absent; the two
decoys are extra. The baseline's four computed-method endpoint assertions
pass. All pre-existing TypeScript fixture count checks pass in that run.

The final CLI reports all nine expected endpoints and all 15 expected
parameters, with no extra endpoints or parameters, across the three new
fixtures. The basic Crystal scan still reports 136 endpoints. A separate
CLI scope-decoy input reports zero endpoints.

The complete staged run before the final upstream integration executes
57,170 examples: runner 44,302 passes, components 1,752 passes and core
11,116 examples with one failure. That failure is the existing Effect
60,000-endpoint three-second timing guard (7.436 seconds); its endpoint
count assertion passes. The same timing guard also fails on the original
main in a 14-example control group (3.331 seconds). An isolated candidate
run is 3.362 seconds, while an earlier focused run is 1.903 seconds.

An additional core run with GC free-space divisor 4 reports timing failures
in Effect and the unchanged Java DTO index ratio guard. The normal staged
core recipe uses divisor 1; the system library default is 3. These are
reported failures, not passing results. Timing thresholds are unchanged.
The final PR's complete CI is required before merging.

After integrating the final main base, `just build-compact`, the 57 focused
examples and `just check` (2,424 files) pass. The exact CLI assertions above
were rerun against that newly built application.

## Performance results

| Scenario | Main ms | Candidate ms | Time change | Faster pairs |
| --- | ---: | ---: | ---: | ---: |
| Shared schema (400 routes, 80 fields) | 79.923 | 19.458 | -75.7% | 11/11 |
| Inline schemas (400 routes, 80 fields) | 419.400 | 394.416 | -6.0% | 7/11 |
| No decorators (400 functions) | 8.677 | 0.001876 | -99.978% | 11/11 |
| Decorated class (400 methods) | 11.638 | 9.707 | -16.6% | 7/11 |
| Effect chain (60,000 endpoints) | 1719.000 | 1495.632 | -13.0% | 9/11 |

| Scenario | Main reported GC bytes | Candidate reported GC bytes | Change |
| --- | ---: | ---: | ---: |
| Shared schema (400 routes, 80 fields) | 22,983,616 | 5,970,864 | -74.0% |
| Inline schemas (400 routes, 80 fields) | 22,901,872 | 13,640,400 | -40.4% |
| No decorators (400 functions) | 141,088 | 0 | -100.0% |
| Decorated class (400 methods) | 585,344 | 585,408 | +0.0% |
| Effect chain (60,000 endpoints) | 105,178,400 | 69,658,176 | -33.8% |

Median whole-process peak RSS: main 152.0 MiB, candidate 151.6 MiB (-0.3%).

## Performance method

Both revisions use the same `scripts/benchmark_typescript.cr` harness,
Crystal 1.22.0 and LLVM 22 on Linux x86-64. The harness is copied unchanged
into the isolated main worktree. Both binaries use `--release --no-debug`
and `--link-flags=-Wl,--no-export-dynamic`.

The comparison alternates main/candidate order across 11 process pairs.
Each process runs nine iterations per scenario with 400 routes or methods;
the two schema scenarios have 80 fields per route, and the Effect scenario
uses a chain of 60,000 endpoints. Each iteration collects
garbage before timing and asserts route and field counts. The summary uses
the median of the 11 per-process medians, after compiler and test processes
have stopped.

Allocation figures are changes in `GC.stats.total_bytes`, rather than live
heap size, and exclude Tree-sitter's native allocations. RSS is the median
of 11 fresh-process peak readings for the whole five-scenario harness.
These generated inputs measure specific parser paths, not every project.

To build and run one revision's harness:

```sh
scripts/compile_gate.sh crystal build scripts/benchmark_typescript.cr \
  --release --no-debug --link-flags=-Wl,--no-export-dynamic \
  -o bin/typescript_benchmark
./bin/typescript_benchmark 400 9
```

## Resolution limits

Literal/object propagation resolves immutable top-level declarations in
the same file. A nearer unresolved binding hides an outer constant. Local
constant evaluation, imported contract/schema evaluation and arbitrary
runtime object mutations are outside this reader's scope. Pick/omit mask
selection reads literal booleans; it does not evaluate runtime predicates.

Schema depth is capped at 32, object/string alias depth at 16, spread
visits at 10,000 per property lookup and constructed strings at 65,536
bytes. A cycle or depth-truncated schema result never seeds the cache.
Tree nodes and caches stay inside the parse that owns them.
