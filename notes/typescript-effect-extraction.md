# Effect HttpApi extraction

The baseline is `a97fc9fed`. The scanner accepts complete files containing independent literal groups, optional named imports from either Effect root and simple constant paths. It records the line of the verb, even when the receiver and verb are on different lines. Unsupported syntax invalidates the entire result so later references can remount earlier groups.

The general reader handles imported aliases, CommonJS bindings, scoped names, schemas and tagged parameters. It retains bare parameter identifiers without a local definition. Dynamic expressions and unresolved parameter builders are omitted. Resolution stays within one file. Relative imports can represent local re-exports, whose identity cannot be verified here.

## Release benchmark

Build the same `scripts/benchmark_effect.cr` against each extractor with Crystal 1.22.0 on Linux. Copy the script to the baseline checkout first.

```sh
scripts/compile_gate.sh crystal build scripts/benchmark_effect.cr --release --no-debug --link-flags=-Wl,--no-export-dynamic -o /tmp/effect-bench
/tmp/effect-bench 4000 5
/tmp/effect-bench 60000 3 literal
```

Each row reports the median of fresh-process medians. Alternate execution order across nine pairs at 4,000 routes and five pairs at 60,000. Every extraction checks count, order, verb, path, line and fields outside the timer. The parse control builds and releases the literal input's Tree-sitter tree. GC bytes exclude native allocations. These measurements cover extraction on generated sources and do not predict full CLI time.

| Workload | Routes | Wall ms before → after | CPU ms before → after | GC bytes before → after | Faster pairs |
|---|---:|---:|---:|---:|---:|
| parse | 4,000 | 72.43 → 69.51 | 72.84 → 69.83 | 384 → 384 | 4/9 |
| literal | 4,000 | 93.47 → 4.20 | 93.91 → 4.65 | 1,811,760 → 958,640 | 9/9 |
| templates | 4,000 | 132.32 → 3.86 | 133.37 → 3.94 | 3,091,504 → 1,086,624 | 9/9 |
| schemas | 4,000 | 230.24 → 201.61 | 232.88 → 206.82 | 7,509,152 → 5,461,872 | 6/9 |
| wrapped | 4,000 | 99.59 → 96.29 | 109.67 → 96.73 | 1,812,432 → 1,813,632 | 5/9 |
| literal | 60,000 | 1540.37 → 75.04 | 1561.86 → 80.72 | 29,339,632 → 14,877,264 | 5/5 |

Median peak RSS in isolated 60,000-route processes went from 166,592 to 23,296 KiB, including input generation and verification. The schema and wrapped workloads use Tree-sitter. A precheck for common metadata links prevents allocating a speculative route list before a final annotation. Other unsupported suffixes can still incur a partial scan before fallback.

## Regression rounds

Each round ran one named example from `spec/unit_test/miniparser/ts_effect_spec.cr` in isolation against both revisions. Every filter matched exactly one example. The baseline failed 27 behavior checks and one allocation budget. These targeted examples do not estimate error rates across projects.

Review also caught three issues introduced during development. The setter shortcut skipped an unrelated call's argument, a final annotation increased allocations, and the scanner accepted `addprefix` as separate tokens. Rounds 45, 47 and 48 failed on intermediate builds and passed after correction.

| Round | Example | Baseline | Final |
|---:|---|---|---|
| 1 | resolves a named platform import | fail | pass |
| 2 | resolves a namespace subpath in JavaScript | fail | pass |
| 3 | resolves an unstable httpapi alias in TSX | fail | pass |
| 4 | recognizes a qualified platform namespace | fail | pass |
| 5 | does not infer an arbitrary namespace from a property | pass | pass |
| 6 | rejects an unrelated package using the canonical name | fail | pass |
| 7 | retains local re-exports | pass | pass |
| 8 | ignores whole type imports | fail | pass |
| 9 | ignores type specifiers next to value imports | fail | pass |
| 10 | excludes a local object with the canonical name | fail | pass |
| 11 | preserves a require of the endpoint module | pass | pass |
| 12 | respects shadowing by a destructured parameter | fail | pass |
| 13 | keeps a named import outside a shadowing block | fail | pass |
| 14 | follows a const endpoint alias | fail | pass |
| 15 | does not propagate a mutable endpoint alias | pass | pass |
| 16 | resolves a named group through a const alias before mounting | fail | pass |
| 17 | stops a cycle of group aliases without hiding adjacent endpoints | pass | pass |
| 18 | uses the parameter name from an inline tagged substitution | fail | pass |
| 19 | resolves a schema alias and constant parameter key | fail | pass |
| 20 | unwraps a typed reference to a parameter | fail | pass |
| 21 | keeps identifiers from imported tagged parameters | pass | pass |
| 22 | does not turn a call into path text | fail | pass |
| 23 | rejects a foreign inline param builder | fail | pass |
| 24 | omits a tagged route with a dynamic parameter key | fail | pass |
| 25 | retains the fields chained after a tagged path | fail | pass |
| 26 | keeps verb lines across CRLF and Unicode | pass | pass |
| 27 | maps every supported verb in a multi-argument add | pass | pass |
| 28 | applies prefixes only to preceding routes in the current group | pass | pass |
| 29 | matches general extraction for constants and literal punctuation | pass | pass |
| 30 | discards partial results when a later group mounts the first | pass | pass |
| 31 | handles comments and strings containing fake builders | pass | pass |
| 32 | delegates escaped literals to the general parser | pass | pass |
| 33 | does not emit unknown interpolations or drop valid siblings | pass | pass |
| 34 | respects the expanded string budget on templates | pass | pass |
| 35 | retains payload and headers on a mixed chain | pass | pass |
| 36 | handles deeply chained groups through the general parser | pass | pass |
| 37 | bounds allocations for distinct literal routes with imports | fail | pass |
| 38 | rejects a top-level function masking the endpoint module | fail | pass |
| 39 | rejects a destructured member of an unrelated object | fail | pass |
| 40 | tracks a renamed destructured CommonJS import | fail | pass |
| 41 | rejects a shadowed platform namespace | fail | pass |
| 42 | does not treat a mutable path binding as an imported parameter | fail | pass |
| 43 | does not read a shadowed tagged parameter through the outer declaration | fail | pass |
| 44 | does not propagate a shadowed schema module | fail | pass |
| 45 | keeps endpoints passed through unrelated setters | pass | pass |
| 46 | preserves explicit constant template whitespace | pass | pass |
| 47 | avoids building a second route list before a final annotation | pass | pass |
| 48 | does not split one method into add and prefix | pass | pass |
| 49 | rejects a literal-shaped group shadowing the module | fail | pass |

A separate differential run compared 3,000 generated files with a trailing comment forcing the general reader. The first 1,500 used supported syntax and the rest mixed in dynamic paths, escapes and multiple substitutions. All method, path, line and field tuples agreed. A CLI scan over 128 generated files across eight extensions returned the expected 768 endpoints with 672 parameters.
