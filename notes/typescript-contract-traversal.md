# TypeScript contract traversal and schema composition

## Reproduction and review

The baseline is main at `86bb46bcf` (#4738). The branch fast-forwarded
to `51908003e` before the final build. The intervening Java change did
not touch the measured code.

Each round uses one example in
[`ts_contract_schema_spec.cr`](../spec/unit_test/miniparser/ts_contract_schema_spec.cr).
Each filter was run separately against each applicable build and had
to run exactly one example. A dash indicates an example added later.
The baseline column includes the final examples run against the old
extractor. Reproduce a round with the built suite and `-e` followed by
the example name.

| Round | Example | Baseline | Schema changes | Grammar changes | Review | Final |
| ---: | --- | --- | --- | --- | --- | --- |
| 1 | expands a Zod shape spread in source order | fail | pass | pass | pass | pass |
| 2 | reads strict object shapes used directly | fail | pass | pass | pass | pass |
| 3 | follows an alias of a shape | fail | pass | pass | pass | pass |
| 4 | reads an inline shape after a pick | fail | pass | pass | pass | pass |
| 5 | retains fields of a shape inside extend | fail | pass | pass | pass | pass |
| 6 | merges both alternatives of a chained or | fail | pass | pass | pass | pass |
| 7 | merges named alternatives in a longer or chain | fail | pass | pass | pass | pass |
| 8 | does not copy keys of arbitrary objects with a shape property | pass | pass | pass | pass | pass |
| 9 | does not infer the entire schema for a non-shape member | pass | pass | pass | pass | pass |
| 10 | ignores a shadowed shape receiver | pass | pass | pass | pass | pass |
| 11 | bounds shape cycles and keeps direct keys | pass | pass | pass | pass | pass |
| 12 | keeps rewrites of a shared shape independent | fail | pass | pass | pass | pass |
| 13 | reads named ts-rest query arguments | fail | pass | pass | pass | pass |
| 14 | resolves nested ts-rest mutations with named argument aliases | fail | pass | pass | pass | pass |
| 15 | ignores a shadowed named query argument | pass | pass | pass | pass | pass |
| 16 | does not promote nested metadata of a wrapper without a route | fail | pass | pass | pass | pass |
| 17 | selects the correct grammar across alternating parses | fail | — | pass | pass | pass |
| 18 | keeps JSX siblings away from TSX route fields | fail | — | pass | pass | pass |
| 19 | ignores comments in argument positions on Effect calls | pass | — | pass | pass | pass |
| 20 | unwraps typed Effect receivers and asserted paths | pass | — | pass | pass | pass |
| 21 | keeps literal Unicode and escaped bytes intact | pass | — | pass | pass | pass |
| 22 | reports each duplicate union field in its original position | pass | — | pass | pass | pass |
| 23 | keeps query and header keys independent on the same route | pass | — | pass | pass | pass |
| 24 | retains keys selected with a computed string literal inside a spread | fail | — | pass | pass | pass |
| 25 | respects path names for a composed oRPC input | fail | — | pass | pass | pass |
| 26 | does not spread a schema instance as a shape | pass | — | pass | pass | pass |
| 27 | keeps unresolved spreads out of a named shape | pass | — | pass | pass | pass |
| 28 | uses explicit keys after a fan-out of repeated aliases | pass | — | pass | pass | pass |
| 29 | skips inferred keys on a mutable spread binding | pass | — | pass | pass | pass |
| 30 | handles named Hono input shapes with a computed field | fail | — | pass | pass | pass |
| 31 | preserves valid neighboring calls after a parser error | pass | — | pass | pass | pass |
| 32 | does not read configuration keys from a non-schema builder | pass | — | — | fail | pass |
| 33 | does not read a shape from a scalar field value | pass | — | — | pass | pass |
| 34 | preserves spread members after an aliased extension | fail | — | — | pass | pass |
| 35 | keeps keys after skipping a dynamic spread and a cyclic alias | pass | — | — | pass | pass |
| 36 | keeps inline schema field allocations bounded | fail | — | — | — | pass |
| 37 | keeps allocations bounded when scanning plain Effect endpoints | fail | — | — | — | pass |

The original parser failed 17 accuracy examples and both allocation
checks. These counts describe selected examples, including related
variants. They are not estimates of corpus-wide precision or recall.

- Round 32 caught an intermediate false positive. Following any call
  with a `.shape` property could copy private configuration keys. The
  final reader follows supported operations back to an object schema.
- Schema expansion shares a 10,000-visit budget across aliases, shape
  spreads and combinators, with a depth bound of 32. Truncated results
  stay out of the declaration cache. Dynamic or imported shapes and
  arbitrary builders are not evaluated.
- Only grammar metadata is shared across files. Field IDs and symbol
  names come from each linked grammar. Error symbols fall back to
  Tree-sitter. JS, TypeScript and TSX calls are interleaved in round 17.
- Routes deduplicate fields by location. Shared schema declarations
  compact their fields before caching. Inline objects only read keys
  and spreads, leaving their validators untouched.

## Release benchmark

Use the updated harness on both revisions. The three arguments specify
the number of schema routes, samples per process and largest template
chain. Each schema contains 80 fields. The literal chain is 150 times
the first argument.

```sh
scripts/compile_gate.sh crystal build scripts/benchmark_typescript.cr \
  --release --no-debug --link-flags=-Wl,--no-export-dynamic \
  -o bin/typescript_benchmark
./bin/typescript_benchmark 400 5 200
```

The comparison ran nine pairs of fresh release processes in alternating
order on Linux x86-64 with Crystal 1.22.0 and LLVM 22. Each process ran
five iterations per workload. All route methods, paths and ordered
parameter lists were checked outside the timed section. The decorator
controls check method counts. Values are medians of process medians.
The faster column counts pairs with a lower elapsed time.

| Workload | Size | Main ms | New ms | Faster | Main CPU ms | New CPU ms | Main GC bytes | New GC bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| shared_schema | 400 | 35.88035 | 29.19545 | 6/9 | 36.89500 | 29.49900 | 5,917,600 | 3,474,208 |
| inline_schema | 400 | 674.82233 | 607.97190 | 7/9 | 680.48300 | 610.51600 | 13,483,968 | 5,010,288 |
| no_decorators | 400 | 0.00312 | 0.00309 | 4/9 | 0.00600 | 0.00600 | 0 | 0 |
| decorated | 400 | 26.68562 | 16.39626 | 7/9 | 26.98400 | 16.46800 | 585,792 | 586,032 |
| effect_chain | 60,000 | 2215.93833 | 2189.23623 | 7/9 | 2314.04500 | 2201.73100 | 55,262,912 | 26,461,040 |
| effect_template | 50 | 2.61497 | 1.87270 | 7/9 | 2.65600 | 1.88400 | 85,728 | 43,584 |
| effect_template | 100 | 4.53237 | 4.38322 | 6/9 | 4.55000 | 4.45000 | 170,304 | 84,240 |
| effect_template | 200 | 8.93321 | 8.83242 | 5/9 | 8.96500 | 8.99500 | 332,128 | 162,512 |

Managed allocation counters exclude native Tree-sitter memory. Median
peak RSS for the whole process was 175,600 KiB on main and
160,748 KiB with the changes. The decorator implementation
was unchanged. For the very short no-decorator case, timer overhead
can dominate. The numbers apply to the specified synthetic inputs.

The two workloads that had slower elapsed medians in #4738 used less
managed memory in all nine pairs. Inline schema elapsed time fell 9.9%.
At 60,000 literal Effect endpoints, elapsed time fell 1.2% and CPU time
fell 4.9%. Treat the small timing changes cautiously given the variation
in the unchanged decorator controls.

## Integration checks

- The focused suite passed 125 examples. Replaying the additional Effect
  prefix test from upstream main with the same parser brought this to
  126 passing examples.
- The CLI returned 14 routes and 23 parameters across the ts-rest, oRPC
  and tsoa fixtures. The Crystal smoke scan returned 136 routes.
- An additional local CLI check generated 96 schema inputs across TS,
  TSX, MTS, CTS, JS, JSX, CJS and MJS. It checked 909 parameter names
  and locations, and excluded incomplete wrapper metadata. The previous
  19 review cases and 128 generated router files also matched.
- The staged suite ran 44,635 runner, 2,166 component and 11,546 core
  examples. Runner and core passed on the first run. Fastify took 5.20 s
  against a 5 s limit in the first component run. The second run passed
  Fastify but failed the optimizer scaling check. Each passed alone.
  The third run of the same component binary passed all 2,166 examples.
  Existing timing thresholds were unchanged.
- Formatting and lint passed with `just check`.
