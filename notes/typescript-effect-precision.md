# Effect route precision

This pass covers factory identity, mounting and tagged paths. The unit and benchmark baseline is `334265533`. The before/after CLI comparison used the previous CLI build with the same Effect extractor and a fresh build of this branch.

## Runtime reference

The evaluation generates small JavaScript modules and executes their exported APIs in Node. It reads every endpoint's method and path from the runtime group registry. Noir scans the generated modules separately. Each version contributes 64 files and each file has a distinct prefix.

| Runtime | Registered | Correct before | Extra before | Missing before | Correct after | Extra after | Missing after |
|---|---:|---:|---:|---:|---:|---:|---:|
| Effect 3 | 384 | 44 | 84 | 340 | 384 | 0 | 0 |
| Effect 4 | 448 | 22 | 44 | 426 | 448 | 0 | 0 |

This sample deliberately concentrates on alias calls, `.addHttpApi`, tuple spreads, and shadowed functions. A wrong prefix causes both an extra and a missing pair. The counts describe generated cases, so they do not estimate prevalence across real projects. The evaluator compares distinct method/path pairs. The separate functional tester also checks counts and input parameters.

To reproduce, build the CLI and run the following commands from the repository root. The installations stay outside the checkout. The evaluator imports only its generated modules and the local dependencies. It exits with a nonzero status for any mismatch. Use `--noir` to select another build.

```sh
work=$(mktemp -d)
npm install --prefix "$work/v3" --ignore-scripts @effect/platform@0.97.2 effect@3.22.6
npm install --prefix "$work/v4" --ignore-scripts effect@4.2.2
python3 scripts/evaluate_effect_routes.py --v3 "$work/v3" --v4 "$work/v4"
```

The two checked-in examples in `spec/functional_test/fixtures/typescript/effect_precision` were also executed separately against the matching major versions. Their ten routes matched and the CLI produced all six expected parameters.

## Scope and review

- Resolve supported verbs through immutable declarations, direct module imports, destructuring and static bracket access. Preserve the line of the call. Ignore type-only bindings and shadowed functions.
- Mount named APIs and tuple spreads with bounded resolution. Keep prefixes local to the owning chain. The reader cannot infer every dynamic factory or follow imported groups across files.
- Preserve optional markers and assign unnamed supported Effect schemas the substitution index used at runtime. Explicit numeric path parameters remain local to this extractor.
- Mid-review, three previously passing cases regressed. The fixes preserve an empty API superclass, keep an empty group through metadata and avoid consuming a declaration when a spread cannot be expanded. See rounds 51, 54 and 55.
- A separate 3,000-case schema comparison against forced AST extraction matched, as did the earlier CLI checks for 1,536 endpoints and 1,696 parameters across 256 generated files.

## Performance check

The [Effect input benchmark](typescript-effect-inputs.md) was run with release builds on the same machine. For each row, the table shows the median of process medians. Execution alternated between revisions. Each timed extraction was followed by checks of methods, paths, line numbers and fields. The parse row is a control. These synthetic inputs measure extraction only.

| Case | Routes | Wall ms before → after | CPU ms before → after | GC bytes before → after | Faster pairs |
|---|---:|---:|---:|---:|---:|
| parse | 4,000 | 84.09 → 89.52 | 84.39 → 89.88 | 432 → 432 | 6/9 |
| literal | 4,000 | 5.05 → 4.05 | 5.50 → 4.09 | 957,200 → 957,824 | 4/9 |
| templates | 4,000 | 3.79 → 5.12 | 3.80 → 5.25 | 1,084,864 → 1,086,464 | 5/9 |
| schemas | 4,000 | 12.56 → 10.37 | 12.30 → 12.19 | 2,497,568 → 2,496,800 | 6/9 |
| wrapped | 4,000 | 3.78 → 3.53 | 3.97 → 3.79 | 959,952 → 959,216 | 6/9 |
| shared | 4,000 | 13.03 → 10.61 | 14.30 → 11.28 | 2,497,344 → 2,497,216 | 8/9 |
| nested | 4,000 | 11.30 → 10.91 | 12.32 → 10.96 | 3,069,024 → 3,069,456 | 5/9 |
| general | 4,000 | 327.28 → 366.83 | 331.52 → 369.01 | 5,269,984 → 5,270,832 | 5/9 |
| shared | 20,000 | 83.38 → 84.85 | 89.73 → 93.69 | 12,551,072 → 12,553,184 | 2/5 |

The first run used five iterations per process at 4,000 routes and three at 20,000. The templates and general scenarios had higher wall medians despite winning five of nine pairs each. To check repeatability, each scenario was run alone on one pinned CPU for 12 alternating pairs at 4,000 routes. With 11 iterations for templates and five for general, wall medians went from 5.59 to 5.22 ms and from 371.29 to 341.44 ms respectively. The new build was faster in seven pairs for each scenario. The direction changed between runs, so these measurements do not establish a consistent speed difference. Median managed allocations changed by less than 0.2% in every extraction workload.

## Regression rounds

Each round ran a single named example from `spec/unit_test/miniparser/ts_effect_precision_spec.cr` on both revisions. Every filter matched exactly one example. The baseline failed 44 checks and the final build passed all 62.

| Round | Example | Baseline | Final |
|---:|---|---|---|
| 1 | resolves a verb imported from the endpoint subpath | fail | pass |
| 2 | keeps the call site and options of a verb alias | fail | pass |
| 3 | supports renamed destructured verbs from a module | fail | pass |
| 4 | reads a CommonJS verb directly from the endpoint module | fail | pass |
| 5 | follows a factory returned by make | fail | pass |
| 6 | follows a second immutable alias through a group mount | fail | pass |
| 7 | supports literal bracket access on an endpoint module | fail | pass |
| 8 | resolves a static computed verb without accepting an unknown one | fail | pass |
| 9 | unwraps asserted endpoint functions | fail | pass |
| 10 | preserves a tagged path through an aliased verb | fail | pass |
| 11 | keeps setter chains on a destructured factory | fail | pass |
| 12 | skips shadowed named verb imports inside callbacks | fail | pass |
| 13 | rejects a type-only factory import | pass | pass |
| 14 | rejects functions imported from unrelated endpoint subpaths | pass | pass |
| 15 | does not resolve a mutable factory | pass | pass |
| 16 | does not use a shadowed destructured factory | fail | pass |
| 17 | drops calls through a locally defined require | fail | pass |
| 18 | blocks a require hidden by a function parameter | fail | pass |
| 19 | keeps a usable sibling after circular aliases | pass | pass |
| 20 | mounts a separately declared API under both prefixes | fail | pass |
| 21 | mounts an API class through a constant alias | fail | pass |
| 22 | mounts an API twice without leaking a prefix between instances | fail | pass |
| 23 | expands a named endpoint tuple in place | fail | pass |
| 24 | expands a tuple of named groups | fail | pass |
| 25 | handles several levels of immutable spreads | fail | pass |
| 26 | applies the current prefix only to previously spread members | fail | pass |
| 27 | rejects a tuple shadowed by a parameter | pass | pass |
| 28 | does not propagate a reassigned tuple | pass | pass |
| 29 | stops cyclic tuple expansion while keeping valid operands | fail | pass |
| 30 | does not mount unrelated named endpoints on a foreign add chain | fail | pass |
| 31 | keeps an inline endpoint but rejects a foreign prefix | fail | pass |
| 32 | detects a group constructed through an imported alias | pass | pass |
| 33 | does not attach an unrelated registry prefix to a group | fail | pass |
| 34 | recognizes an explicit prefix on a named endpoint | pass | pass |
| 35 | uses positions for unnamed schema substitutions | fail | pass |
| 36 | counts named substitutions in later positional indices | fail | pass |
| 37 | follows a typed alias of an unnamed schema | fail | pass |
| 38 | keeps a named optional schema optional | fail | pass |
| 39 | preserves an unnamed optional schema from a namespace import | fail | pass |
| 40 | resolves an optional schema passed through a constant | fail | pass |
| 41 | does not guess positions for foreign schema members | pass | pass |
| 42 | rejects a local parameter masking the schema namespace | pass | pass |
| 43 | rejects an unresolved param factory without a schema | fail | pass |
| 44 | does not assign positions to arbitrary calls on the schema module | pass | pass |
| 45 | supports the v4 query factory without changing its payload location | fail | pass |
| 46 | preserves query routes in literal chains | fail | pass |
| 47 | recognizes additions on a previously empty group | pass | pass |
| 48 | does not combine a mutable group with a later mount | fail | pass |
| 49 | does not accept a user-defined function named require | fail | pass |
| 50 | blocks imported aliases hidden by a catch parameter | fail | pass |
| 51 | preserves prefixes on a class extending an empty API | pass | pass |
| 52 | keeps nested endpoints out of foreign registry prefixes | fail | pass |
| 53 | continues after a very long alias chain | pass | pass |
| 54 | keeps an empty builder through metadata before mounting | pass | pass |
| 55 | does not consume a declaration for a non-array spread | pass | pass |
| 56 | resolves group constructors accessed through a namespace | pass | pass |
| 57 | respects a foreign module that happens to call make | fail | pass |
| 58 | does not infer a builder from a foreign function argument | fail | pass |
| 59 | keeps computed verbs on the correct source line | fail | pass |
| 60 | records numeric path params without affecting the request schema | fail | pass |
| 61 | distinguishes a CommonJS Schema alias from another package | fail | pass |
| 62 | does not let a same-file declaration impersonate an imported verb | pass | pass |
