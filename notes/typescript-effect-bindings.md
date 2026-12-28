# Effect schema bindings

## Runtime comparison

With Effect 4, both `Schema.Struct({ user, internal }).mapFields(hide).pipe(rename)` and the same expression using an imported alias of `Struct` can accept just `user_id`. The previous extractor reported `user` and `internal` for the first expression and no fields for the second. The resolver now follows named imports, destructured members and immutable aliases, and checks the owning module. This matters because `Schema.pick` and `Struct.pick` take different arguments.

The new `--bindings` mode of [evaluate_effect_fields.py](../scripts/evaluate_effect_fields.py) uses named imports and saved transformations for the same projections as the [original field comparison](typescript-effect-fields.md). An ordinary constructor is retained for part of the input so errors in field selection can be measured independently of constructor resolution. Node executes generated modules and reads the encoded request schemas from each endpoint. A match requires the same HTTP method, URL, field name and location. The route set is checked separately.

| Runtime | Routes | Expected fields | Correct before → after | Extra before → after | Missing before → after |
|---|---:|---:|---:|---:|---:|
| Effect 3 | 64 | 384 | 192 → 384 | 0 → 0 | 192 → 0 |
| Effect 4 | 64 | 384 | 96 → 384 | 288 → 0 | 288 → 0 |

These examples concentrate on the changed syntax. They do not estimate error rates in real applications. The original 768 field matches and 832 route matches were unchanged. Separate executable fixtures in `spec/functional_test/fixtures/typescript/effect_bindings` cover six routes and nine inputs, including named and ordinal path slots and a form with a second annotation pipeline.

Resolution is local to a file and bounded. It does not execute source under analysis or infer arbitrary callbacks. The evaluator runs only the JavaScript it generates with the installed packages.

### Reproduction

Build Noir and run these commands from the repository root. Pass `--noir` to select a different binary. A mismatch exits nonzero.

```sh
work=$(mktemp -d)
npm install --prefix "$work/v3" --ignore-scripts @effect/platform@0.97.2 effect@3.22.6
npm install --prefix "$work/v4" --ignore-scripts effect@4.2.2
python3 scripts/evaluate_effect_fields.py --v3 "$work/v3" --v4 "$work/v4" --bindings
python3 scripts/evaluate_effect_fields.py --v3 "$work/v3" --v4 "$work/v4"
python3 scripts/evaluate_effect_routes.py --v3 "$work/v3" --v4 "$work/v4"
```

## Release benchmark

The comparison uses the same [benchmark harness](../scripts/benchmark_effect.cr) from `b47f5f015` on both revisions. Crystal 1.22.0 release binaries ran on one pinned CPU. Each row reports the median of process medians across nine alternating pairs of five iterations with 4,000 routes. The last row repeats the general AST workload by itself. The parse control constructs the tree only. Every extraction checks the returned methods, paths, lines and fields outside the timed interval.

| Case | Wall ms before → after | CPU ms before → after | Managed bytes before → after | Faster pairs |
|---|---:|---:|---:|---:|
| parse | 66.67 → 62.50 | 66.80 → 62.50 | 384 → 352 | 6/9 |
| literal | 3.86 → 3.28 | 3.87 → 3.29 | 957,248 → 956,864 | 6/9 |
| templates | 3.79 → 2.92 | 3.79 → 2.93 | 1,086,608 → 1,086,560 | 6/9 |
| schemas | 7.71 → 7.65 | 7.72 → 7.65 | 2,497,712 → 2,496,256 | 4/9 |
| wrapped | 2.81 → 3.11 | 2.82 → 3.12 | 957,744 → 959,456 | 5/9 |
| shared | 7.84 → 7.26 | 7.85 → 7.27 | 2,498,144 → 2,497,296 | 5/9 |
| nested | 8.60 → 8.49 | 8.61 → 8.50 | 3,069,376 → 3,067,888 | 5/9 |
| general | 224.81 → 217.55 | 222.20 → 217.50 | 5,399,840 → 5,143,360 | 5/9 |
| projected | 156.32 → 145.51 | 156.29 → 145.52 | 4,376,912 → 4,249,904 | 5/9 |
| general (isolated) | 210.44 → 209.75 | 210.42 → 209.76 | 5,397,328 → 5,145,488 | 5/9 |

Reusing the canonical module name avoids allocating an identifier string on every match. The general workload allocated about 64 fewer bytes per route (4.75% less overall, 4.67% less in isolation). The projected workload allocated 2.90% less. These figures measure managed allocations. Median peak RSS was 33,928 → 34,632 KiB across all workloads and 33,600 → 33,596 KiB for the isolated run. Timing varied even for the parse control. The wrapped median rose by 0.30 ms despite five faster pairs, so the data does not support a consistent overall speed claim.

The updated harness adds `bindings`. It verifies exactly two query fields, `title` and `item_id`, after a named constructor and two saved transformations. Run the release binary with `4000 5 bindings`. The baseline cannot return the expected fields, so this scenario reports only the new implementation. Each row uses five processes with five iterations each.

| Routes | Wall ms | CPU ms | Managed bytes |
|---:|---:|---:|---:|
| 1,000 | 32.20 | 32.20 | 990,528 |
| 4,000 | 143.77 | 143.77 | 4,254,656 |

## Regression rounds

Each round ran a named case from `spec/unit_test/miniparser/ts_effect_schema_bindings_spec.cr` against the baseline and final extractor. Each filter matched one example. The baseline failed 36 checks and all 53 passed after review.

| Round | Example | Baseline | Final |
|---:|---|---|---|
| 1 | reads a named Struct constructor | fail | pass |
| 2 | traces a renamed constructor in a JavaScript module | fail | pass |
| 3 | follows a wrapped constructor reference | fail | pass |
| 4 | follows a direct method alias | fail | pass |
| 5 | supports immutable CommonJS destructuring | fail | pass |
| 6 | resolves destructuring from an imported schema namespace | fail | pass |
| 7 | resolves the standalone legacy schema package | fail | pass |
| 8 | supports a named tagged constructor | fail | pass |
| 9 | keeps alternatives of a named union separate from metadata | fail | pass |
| 10 | combines variadic members of a named union | fail | pass |
| 11 | reads an aliased schema class factory | fail | pass |
| 12 | resolves an imported tagged class | fail | pass |
| 13 | projects a record created with an imported constructor | fail | pass |
| 14 | resolves the fields of a constructor alias | fail | pass |
| 15 | applies a named Struct utility in mapFields | fail | pass |
| 16 | resolves a shared field selector | fail | pass |
| 17 | applies a shared encoding step after projection | fail | pass |
| 18 | supports a named encodeKeys helper | fail | pass |
| 19 | resolves a destructured encoding step | fail | pass |
| 20 | reads Effect 3 pick aliases in pipe | fail | pass |
| 21 | follows immutable aliases of a constructed omit step | fail | pass |
| 22 | keeps the order of aliased pipeline steps | fail | pass |
| 23 | reads a data-first imported fromKey | fail | pass |
| 24 | reads a saved property signature transformation | fail | pass |
| 25 | keeps renamed override keys through imported schema extension | fail | pass |
| 26 | uses an imported form annotation | fail | pass |
| 27 | uses a saved multipart annotation | fail | pass |
| 28 | does not confuse a Struct utility with a schema factory | pass | pass |
| 29 | ignores a foreign factory even when named Struct | pass | pass |
| 30 | ignores type-only factory imports | pass | pass |
| 31 | rejects a reassigned constructor alias | pass | pass |
| 32 | ignores destructured functions from unrelated modules | pass | pass |
| 33 | respects shadowed factory names in callbacks | pass | pass |
| 34 | respects a shadowed transform step | pass | pass |
| 35 | does not treat Struct pick as Schema pick | pass | pass |
| 36 | does not use a foreign wire annotation | pass | pass |
| 37 | rejects annotation aliases on a foreign module | pass | pass |
| 38 | terminates cyclic operation aliases | pass | pass |
| 39 | still checks the canonical name against conflicting imports | pass | pass |
| 40 | does not confuse a longer identifier with a trusted module | pass | pass |
| 41 | preserves an encoding through a second metadata pipeline | fail | pass |
| 42 | allows a later JSON annotation to replace a form encoding | pass | pass |
| 43 | ignores a shadowed imported mapping function | pass | pass |
| 44 | resolves an asserted factory at its invocation | fail | pass |
| 45 | supports a CommonJS destructured field selector | fail | pass |
| 46 | uses the imported param helper in a tagged path | fail | pass |
| 47 | keeps the optional marker of a named path helper | fail | pass |
| 48 | uses an ordinal for directly imported primitive schemas | fail | pass |
| 49 | uses an ordinal for a destructured primitive schema | fail | pass |
| 50 | keeps ordinary imported path identifiers | pass | pass |
| 51 | skips a shadowed primitive schema import | fail | pass |
| 52 | does not use a type-only primitive schema as a runtime parameter | fail | pass |
| 53 | does not trust a param wrapper outside HttpApiSchema | pass | pass |
