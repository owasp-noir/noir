# Kotlin precision and allocation rounds

Baseline: latest `main` at the start, `c0932b9b6`. Work started on
`improve/kotlin-accuracy-performance-80` with a clean checkout. Subsequent
main changes to Rust and Python do not overlap the Kotlin changes; PR CI
validates the combined tree.

A round is one independently checked investigation: a source regression,
an exact end-to-end fixture comparison, or a paired performance workload.
The 89 source cases were each run separately against an isolated baseline
checkout and the candidate, selecting exactly one example by file and line.
This is 102 validation rounds, grouped into focused implementation commits;
it is not a claim of 102 distinct production fixes.

The source rounds reproduce 50 failures on the baseline (48 assertions and
two empty-result errors). All 89 pass on the candidate, including all 39
baseline controls. No expected output was weakened.

## Source rounds

| Round | Investigation | Main | Candidate |
| --- | --- | --- | --- |
| 01 | reads a positional path after a block comment | pass | pass |
| 02 | reads a named path before a trailing comment | pass | pass |
| 03 | reads a positional constant after a comment | pass | pass |
| 04 | reads a parenthesized path after a comment | pass | pass |
| 05 | joins path literals separated by comments | fail | pass |
| 06 | reads commented collection arguments | fail | pass |
| 07 | reads an array constructor argument after a comment | pass | pass |
| 08 | keeps method constraints after comments | fail | pass |
| 09 | keeps every array method after argument comments | pass | pass |
| 10 | keeps comments between a keyword and its assignment | fail | pass |
| 11 | does not read an arbitrary call's string arguments as paths | pass | pass |
| 12 | keeps comment-like text inside path literals | pass | pass |
| 13 | ends a line comment at a carriage return | fail | pass |
| 14 | preserves carriage returns when blanking comments | fail | pass |
| 15 | preserves CRLF within raw string masks | fail | pass |
| 16 | keeps live code after consecutive carriage-return comments | fail | pass |
| 17 | keeps comment markers within character literals hidden | pass | pass |
| 18 | keeps nested raw templates aligned | pass | pass |
| 19 | decodes a Kotlin backspace escape | fail | pass |
| 20 | decodes a UTF-16 surrogate pair in a constant | fail | pass |
| 21 | decodes supplementary Unicode in annotation paths | fail | pass |
| 22 | does not decode a Unicode escape after an escaped backslash | pass | pass |
| 23 | preserves unsupported escapes in recovered Kotlin | fail | pass |
| 24 | keeps raw strings free of escape decoding | pass | pass |
| 25 | preserves unmatched surrogate escapes | pass | pass |
| 26 | decodes escaped quotes and dollar signs without changing template boundaries | pass | pass |
| 27 | does not resolve conflicting explicit constants in either order | fail | pass |
| 28 | accepts a repeated explicit import of the same constant | pass | pass |
| 29 | blocks wildcard fallback for an unknown explicit constant | fail | pass |
| 30 | blocks same-package fallback for an unknown explicit constant | fail | pass |
| 31 | blocks wildcard fallback for an unknown explicit type | fail | pass |
| 32 | blocks same-package fallback for an unknown explicit type | fail | pass |
| 33 | does not resolve conflicting explicit type imports | fail | pass |
| 34 | does not resolve conflicting aliases | fail | pass |
| 35 | keeps a source-local constant ahead of an imported constant | pass | pass |
| 36 | reads import path segments separated by block comments | fail | pass |
| 37 | reads whitespace around import navigation dots | fail | pass |
| 38 | reads an import alias separated by comments | pass | pass |
| 39 | keeps an explicit alias ahead of wildcard candidates | pass | pass |
| 40 | does not expose a renamed import under its original name | pass | pass |
| 41 | keeps source-relative type aliases out of the project table | fail | pass |
| 42 | does not resolve an invisible type through the project fallback | fail | pass |
| 43 | retains qualified constants declared in the default package | pass | pass |
| 44 | resolves a type-qualified constant from its own package | pass | pass |
| 45 | reads a Ktor query key with navigation whitespace | fail | pass |
| 46 | reads a Ktor header key with navigation comments | fail | pass |
| 47 | reads a Ktor cookie key with an escaped identifier | fail | pass |
| 48 | reads a Ktor form key with a newline after the navigation dot | fail | pass |
| 49 | does not resolve a commented reference through a shadowed owner | pass | pass |
| 50 | reads an http4k query key with navigation whitespace | fail | pass |
| 51 | reads an http4k header key with navigation comments | fail | pass |
| 52 | reads an http4k form key with an escaped identifier | fail | pass |
| 53 | keeps the value of a backtick name containing spaces | fail | pass |
| 54 | reads a servlet query key with navigation whitespace | fail | pass |
| 55 | reads a servlet header key with navigation comments | fail | pass |
| 56 | reads a servlet query key with an escaped identifier | fail | pass |
| 57 | resolves a Ktor path constant with navigation comments | fail | pass |
| 58 | resolves an http4k path constant with navigation whitespace | fail | pass |
| 59 | resolves a Spring mapping constant with navigation comments | fail | pass |
| 60 | does not read arbitrary calls as constant owners | pass | pass |
| 61 | keeps a commented Micronaut controller prefix | fail | pass |
| 62 | keeps a commented Micronaut method path | fail | pass |
| 63 | keeps a commented Micronaut query name | fail | pass |
| 64 | keeps a commented JAX-RS class prefix | fail | pass |
| 65 | keeps a commented JAX-RS method path | fail | pass |
| 66 | keeps a commented JAX-RS header name | fail | pass |
| 67 | keeps a commented Armeria method path | pass | pass |
| 68 | keeps a commented Armeria prefix | fail | pass |
| 69 | keeps a commented GraphQL query field | pass | pass |
| 70 | keeps a commented GraphQL schema type and field | fail | pass |
| 71 | keeps a commented STOMP destination | pass | pass |
| 72 | keeps multiple commented WebSocket handshake paths | pass | pass |

## End-to-end rounds

Rounds 73–76 and 97 compare complete method/path and parameter name/location
sets for five fixtures. The baseline CLI was built from main before source
changes. Scan errors, duplicate routes and unexpected parameters fail the
comparison. Both builds complete every scan without errors.

On nine expected routes, main matches one, misses eight and emits five extra
routes. The candidate matches all nine with no route or parameter differences.
Parameter differences are measured only on matched routes, separately from
missing routes.

| Round | Fixture | Main route FP / FN | Candidate route FP / FN |
| --- | --- | --- | --- |
| 73 | `kotlin/ktor_import_trivia` | 0 / 1 | 0 / 0 |
| 74 | `kotlin/http4k_import_trivia` | 0 / 1 | 0 / 0 |
| 75 | `kotlin/spring_annotation_trivia` | 3 / 4 | 0 / 0 |
| 76 | `java/micronaut_kotlin_trivia` | 0 / 0 | 0 / 0 |
| 97 | `kotlin/ktor_constant_links` | 2 / 2 | 0 / 0 |

## Additional review rounds

Rounds 85–96 preserve transitive initializers in their declaring files' import
scopes, including aliases and bare imports, while retaining missing-owner,
conflicting-import, escaped-dollar, cycle-size and repeated-finalization controls.
Rounds 98–102 use the same logical identifier spelling for escaped bindings and
references. A quoted local owner cannot expose a project constant in Ktor,
http4k or servlet request reads.

| Round | Investigation | Main | Candidate |
| --- | --- | --- | --- |
| 85 | resolves templates through another object in the declaring package | pass | pass |
| 86 | resolves a template through its declaring file's explicit type import | pass | pass |
| 87 | resolves a template through its declaring file's type alias | fail | pass |
| 88 | resolves a template through a bare constant import | fail | pass |
| 89 | resolves a reverse-ordered chain across three declaring files | pass | pass |
| 90 | does not replace a missing explicit owner with a visible package constant | fail | pass |
| 91 | does not choose a conflicting wildcard owner for a constant initializer | pass | pass |
| 92 | preserves escaped dollar signs while linking declarations | pass | pass |
| 93 | links concatenated references in the declaring package | pass | pass |
| 94 | keeps an initializer's local constant ahead of an import | pass | pass |
| 95 | bounds cyclic initializer expansion | pass | pass |
| 96 | keeps linked values stable when finalized again | fail | pass |
| 98 | keeps a quoted Ktor owner from exposing a project constant | pass | pass |
| 99 | keeps a quoted http4k owner from exposing a project constant | pass | pass |
| 100 | keeps a quoted servlet owner from exposing a project constant | pass | pass |
| 101 | keeps spaces inside a quoted local key binding | pass | pass |
| 102 | reads an ordinary file constant through a quoted reference | fail | pass |

## Performance rounds

Rounds 77–84 use `scripts/benchmark_kotlin_precision.cr` copied unchanged
into the baseline checkout. The host is Linux x86-64 on an Intel Xeon
Platinum 8573C, limited to four CPU cores and 16 GiB RAM. Both drivers use
Crystal 1.22.0,
`--release --no-debug --threads 2` and
`--link-flags=-Wl,--no-export-dynamic`. Each workload checks its output
checksum on every iteration. Paired samples alternate baseline/candidate
order after warmup, pin one available CPU, and use identical GC settings:
`GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=256M GC_FREE_SPACE_DIVISOR=1`.
Fifteen pairs use 500 driver iterations, with the smaller workloads scaled
inside the driver. Allocation totals are managed allocation bytes, not peak RSS.

Build each driver from its checkout through the compile gate:

```sh
scripts/compile_gate.sh crystal build scripts/benchmark_kotlin_precision.cr \
  --release --no-debug --threads 2 --link-flags=-Wl,--no-export-dynamic \
  -o tmp/kotlin-precision
GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=256M GC_FREE_SPACE_DIVISOR=1 \
  taskset -c CPU tmp/kotlin-precision 500
```

Replace `CPU` with one CPU allowed by the host; alternate revisions for 15
pairs after one warmup of each. Compare per-workload medians.

| Round | Workload | Main CPU ms | Candidate CPU ms | CPU change | Allocation change |
| --- | --- | ---: | ---: | ---: | ---: |
| 77 | `mapping_literals` | 68.753 | 65.595 | -4.59% | -9.51% |
| 78 | `mapping_arrays` | 171.335 | 152.526 | -10.98% | -15.70% |
| 79 | `unrelated_imports` | 132.953 | 38.512 | -71.03% | -87.71% |
| 80 | `conflicting_imports` | 44.302 | 64.015 | +44.50% | -12.51% |
| 81 | `comment_mask` | 103.496 | 121.349 | +17.25% | +0.00% |
| 82 | `plain_strings` | 4.396 | 4.664 | +6.10% | +0.02% |
| 83 | `ktor_handlers` | 365.004 | 385.753 | +5.68% | +0.02% |
| 84 | `http4k_handlers` | 382.552 | 381.185 | -0.36% | +0.00% |

Negative changes mean less CPU time or fewer allocated bytes. All checksums
match. These are isolated parser/index workloads. In particular, conflict
checking, CR-aware comment masking and Ktor handlers cost more CPU in these
samples; the import and annotation improvements do not imply a universal
speedup. The plain-string sample is below 5 ms in both revisions.

## Release CLI comparison

Both complete CLIs use `just build-release` (Crystal 1.22.0,
`--release --no-debug --production` and the Linux linker flag). Generated
workloads use `scripts/generate_kotlin_benchmark.py`; the existing
`scripts/measure_kotlin_benchmark.py` runs nine alternating pairs after warmup,
with concurrency one and a fresh measurement process for each scan. Every
scan checks exact endpoints, parameter names/locations, duplicates and errors.
The script docstring lists each generation command. No other builds or tests
run during the timed samples.

| Workload | Main CPU ms | Candidate CPU ms | CPU change | Wall change | Main peak KiB | Candidate peak KiB | RSS change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `models` | 527.966 | 505.159 | -4.32% | -6.18% | 52,440 | 58,400 | +11.37% |
| `handlers` | 536.114 | 537.576 | +0.27% | -0.49% | 47,324 | 53,756 | +13.59% |
| `locals` | 579.344 | 576.818 | -0.44% | +0.04% | 47,336 | 53,444 | +12.90% |
| `resources` | 364.044 | 367.597 | +0.98% | +0.20% | 41,620 | 47,896 | +15.08% |
| `http4k-models` | 315.964 | 315.167 | -0.25% | -1.07% | 34,720 | 38,348 | +10.45% |
| `http4k-handlers` | 332.119 | 333.668 | +0.47% | +0.31% | 36,708 | 40,460 | +10.22% |
| `spring-annotated` | 430.346 | 447.991 | +4.10% | +3.86% | 43,716 | 49,568 | +13.39% |
| `spring-paths` | 382.385 | 395.174 | +3.34% | +3.81% | 47,036 | 52,840 | +12.34% |

All endpoint and parameter checks pass. The model-heavy Ktor workload uses
4.32% less CPU and 6.18% less wall time. Other CPU changes range from -0.44%
to +4.10%; the two Spring workloads regress by about 3–4%. Peak RSS is higher
in every release workload, by about 3.5–6.3 MiB (10–15%). The measured
allocation savings apply to the isolated parser/index workloads; whole-CLI
memory reduction is not demonstrated. These regressions remain documented
limitations of this change.

Reproduce after generating the projects listed in the measurement script:

```sh
python3 scripts/measure_kotlin_benchmark.py BASELINE CANDIDATE --pairs 9 \
  --scenarios models handlers locals resources http4k-models http4k-handlers \
  spring-annotated spring-paths --output tmp/kotlin-cli-performance.json
```

## Compact CLI observations

An exploratory comparison used the same repository-supported compact compiler
and flags on both revisions (Crystal 1.22.0, LLVM 19, no debug symbols). The
existing `scripts/measure_kotlin_benchmark.py` ran nine alternating pairs after
warmup over eight generated projects. It rejected scan errors, duplicate routes,
and endpoint or parameter differences. All scans produced the expected results.

| Workload | CPU change | Wall change | Main peak KiB | Candidate peak KiB | RSS change |
| --- | ---: | ---: | ---: | ---: | ---: |
| `models` | -3.33% | -1.02% | 72,132 | 87,420 | +21.19% |
| `handlers` | +9.55% | +8.79% | 69,056 | 82,436 | +19.38% |
| `locals` | +1.06% | +3.29% | 68,812 | 85,932 | +24.88% |
| `resources` | -2.46% | +0.78% | 62,192 | 77,188 | +24.11% |
| `http4k-models` | +3.15% | +3.19% | 49,964 | 61,672 | +23.43% |
| `http4k-handlers` | -5.63% | -5.51% | 52,564 | 64,984 | +23.63% |
| `spring-annotated` | +4.29% | +4.88% | 65,560 | 76,776 | +17.11% |
| `spring-paths` | +0.61% | +0.55% | 69,404 | 83,340 | +20.08% |

These development builds show higher peak RSS across the CLI workloads,
and mixed timing changes. `/proc/PID/smaps_rollup` samples of the model
workload attribute the increase mainly to executable file-backed pages:
about 36 MiB of anonymous memory in both builds, versus about 33 MiB and
47 MiB of file-backed resident pages. This is not evidence of lower total
CLI memory. The release parser allocation reductions above measure a
different quantity and do not establish a CLI peak-RSS reduction.

## Complete Kotlin/JVM fixture corpus

The fresh staged runner exports 94 Kotlin/JVM fixture cases, including 92
exhaustive route cases and both handwritten and YAML expectations. Both final
release CLIs scan the same manifest with zero scan errors. The existing 89 fixtures retain
their observations; differences come from four new regression fixtures. The
new Micronaut fixture is an unchanged control.

| Metric | Main | Candidate |
| --- | ---: | ---: |
| Matched expected routes | 508 | 516 |
| Route FP (exhaustive cases) | 5 | 0 |
| Route FN | 8 | 0 |
| Parameter FP on matched routes | 0 | 0 |
| Parameter FN on matched routes | 0 | 0 |
| Scan errors | 0 | 0 |

Timing from this accuracy pass is excluded from performance claims.

## Implementation and review

- Skip comment nodes when classifying annotation arguments and evaluating
  parenthesized or concatenated values. Classify arguments without a temporary
  child array.
- Preserve CR, CRLF and LF offsets and end line comments at either line ending.
  Find and blank each line comment in one bounded scan.
- Decode Kotlin's escape set and UTF-16 surrogate pairs in one pass, preserving
  escaped backslash parity, raw strings and unmatched surrogate escapes.
- Resolve qualified constant names from identifier nodes when whitespace,
  comments or backticks change their source spelling. Keep spaces inside
  backtick names, reject call-valued owners, and preserve shadow checks.
- Recover annotated Kotlin classes split into prefix/infix expressions while
  retaining their original nodes and source locations for JVM framework routes.
- Reserve explicit import names even for missing or conflicting declarations.
  Share qualified names across named packages without leaking file-local aliases.
  Keep local constants and same-package precedence, and reject ambiguous imports.
- Resolve transitive initializers with a compact declaration context containing
  imports and referenced names. Retain no source buffers and update the existing
  lookup scopes without rebuilding namespace indexes.
- Index constant namespaces once and skip wildcard imports and navigation
  scans that cannot contribute project constants. Avoid repeated prefix and
  navigation-root allocations.

Static resolution still cannot evaluate arbitrary runtime calls, compiler-level
overloads or dynamic imports. Cross-file import scanning remains conservative
for escaped and non-ASCII declaration names. The measurements are fixture and
synthetic-workload evidence, not a population precision/recall estimate.

Validation on the final source:

- `NOIR_COMPILE_SLOTS=3 NOIR_SPEC_JOBS=1 just build-compact` and
  `NOIR_COMPILE_SLOTS=3 NOIR_SPEC_JOBS=1 just test-compact`: 64,585 examples,
  zero failures/errors/pending (runner 48,286; components 2,600; core 13,699).
- `just check`: formatting and Ameba pass with no issues.
- All 89 isolated source comparisons and all five exact fixture comparisons
  pass on the candidate. The complete 94-case Kotlin/JVM corpus has no new
  route or parameter differences.
- Final release CLI smoke scan: 136 Crystal fixture endpoints, zero errors.
- `git diff --check` passes.

The initial monolithic spec compiler stopped progressing in GC allocation
and occupied about 11 GiB. After explicit user approval it was terminated;
the repository's supported compact build and complete staged suite then
finished successfully. No examples were omitted.

The final code review checked import precedence, unknown/conflicting owners,
escaped binding shadows, literal escape parity, original AST offsets,
transitive declaration scope, repeated finalization and bounded cyclic
expansion. Two review findings (initializer scope and quoted owner shadows)
were fixed and covered by rounds 85–102 before the final suite. No unresolved
correctness findings remain.


## Crystal 1.21 CI follow-up

The shared 1.21 spec build stopped producing phase progress after semantic
analysis on two GitHub runners. The first run was cancelled with explicit
user approval and retried. Recent main builds completed the same compile in
about five minutes. A local full-binary attempt with incremental codegen
reached native emission but was killed by the 16 GiB memory limit.

The 1.21 CI leg now uses the repository's existing `test-low-memory` driver:
three complementary binaries from the same complete suite inventory, with
serial build/test scheduling and a fresh CLI binary. The 1.22 leg retains
shared-binary default/random ordering checks. Grouped binaries retain the
dynamic-symbol guard, and only the shared binary is cached as `noir_spec`.
The workflow is part of the existing linked-binary cache fingerprint.

Workflow YAML and shell syntax checks pass, as do all 28 existing cache-key,
suite-scheduling and partition tests. A local Crystal 1.21 grouped run against
the earlier PR merge tree passed 65,318 examples (CLI 108; runner 51,058;
core 14,152), with zero failures/errors/pending. The PR's CI records the final
execution results after rebasing onto current main and retaining its compiler
memory profile. No analyzer code or test expectations changed in this follow-up.
