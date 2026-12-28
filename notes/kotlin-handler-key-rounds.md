# Ktor and http4k request input accuracy

Each numbered round runs one example from [the handler key spec](../spec/unit_test/miniparser/kotlin_handler_keys_spec.cr) independently against both builds. A failure on the baseline reproduces a bug. A pass on both builds is a control. The tables follow the spec in source order.

## Ktor handler keys

| Round | Example | `2a29c6266` | Candidate |
| ---: | --- | --- | --- |
| 1 | Reads an indexed query by immutable local | Fail | Pass |
| 2 | Follows a typed header alias | Fail | Pass |
| 3 | Uses a file constant in a form read | Fail | Pass |
| 4 | Reads a qualified project constant as a cookie key | Fail | Pass |
| 5 | Resolves a template containing a file constant | Fail | Pass |
| 6 | Joins a local expression with a qualified template | Fail | Pass |
| 7 | Resolves the named cookie key after an encoding argument | Fail | Pass |
| 8 | Rejects unresolved template fragments but follows nested requests | Pass | Pass |
| 9 | Requires bare constants to be in scope | Pass | Pass |
| 10 | Honors local objects that mask constant owners | Pass | Pass |
| 11 | Reads the previous binding in a shadowing initializer | Fail | Pass |
| 12 | Isolates loop bindings from the enclosing constant | Fail | Pass |
| 13 | Does not fold mutable keys | Pass | Pass |
| 14 | Isolates a local function parameter called call | Fail | Pass |
| 15 | Isolates a local function parameter hiding a header collection | Fail | Pass |
| 16 | Drops destructured aliases only after their initializer | Fail | Pass |
| 17 | Does not read a never invoked lambda | Fail | Pass |
| 18 | Removes body evidence from a dead lambda | Fail | Pass |
| 19 | Keeps a called lambda with a captured key | Fail | Pass |
| 20 | Checks query key presence with contains | Fail | Pass |
| 21 | Checks membership in request headers | Fail | Pass |
| 22 | Checks negative form membership by alias | Fail | Pass |
| 23 | Does not capture unrelated membership tests | Pass | Pass |
| 24 | Does not bind unrelated with methods | Fail | Pass |
| 25 | Reads a file constant in a method selector handler | Fail | Pass |

## http4k handler keys

| Round | Example | `2a29c6266` | Candidate |
| ---: | --- | --- | --- |
| 26 | Resolves a local query key | Fail | Pass |
| 27 | Resolves an aliased header expression | Fail | Pass |
| 28 | Uses a file constant in a repeated query read | Fail | Pass |
| 29 | Reads a qualified project constant in a form | Fail | Pass |
| 30 | Resolves a local template in a cookie | Fail | Pass |
| 31 | Resolves an argument label separately from the key | Fail | Pass |
| 32 | Does not read a setter key but follows its value | Fail | Pass |
| 33 | Rejects incomplete additions | Pass | Pass |
| 34 | Does not import a global bare name as a request key | Pass | Pass |
| 35 | Masks a file constant inside lambda parameters | Fail | Pass |
| 36 | Restores immutable values after conditionals | Fail | Pass |
| 37 | Isolates a helper parameter from its captured request | Fail | Pass |
| 38 | Hides a request behind a destructured local | Fail | Pass |
| 39 | Ignores writes and reads in an unused lambda | Fail | Pass |
| 40 | Keeps a passed lambda's inputs | Pass | Pass |
| 41 | Reads an implicit with receiver | Fail | Pass |
| 42 | Reads an explicit this in run | Fail | Pass |
| 43 | Keeps the outer request in nested receiver scopes | Fail | Pass |
| 44 | Does not bind unrelated with methods to requests | Pass | Pass |
| 45 | Resolves a file key inside a referenced handler | Fail | Pass |

## Local request boundaries

| Round | Example | `2a29c6266` | Candidate |
| ---: | --- | --- | --- |
| 46 | Keeps a Ktor call forwarded under the same name | Pass | Pass |
| 47 | Tracks a Ktor collection passed to a helper | Fail | Pass |
| 48 | Does not infer a Ktor input from the type of an unrelated argument | Fail | Pass |
| 49 | Keeps an http4k request passed to a same-named parameter | Pass | Pass |
| 50 | Tracks an http4k request passed by alias to a local function | Fail | Pass |
| 51 | Does not assume that a parameter of type Request is an input | Fail | Pass |
| 52 | Does not give an object literal the enclosing http4k receiver | Fail | Pass |
| 53 | Does not give an object literal the enclosing Ktor receiver | Fail | Pass |
| 54 | Does not infer Spring header names in http4k | Pass | Pass |
| 55 | Does not infer Spring header names in Ktor | Pass | Pass |

## Repeated and wrapped local calls

| Round | Example | `2a29c6266` | Candidate |
| ---: | --- | --- | --- |
| 56 | Retains the second Ktor invocation when the first uses an unrelated object | Pass | Pass |
| 57 | Does not stop at the first unrelated http4k argument | Pass | Pass |
| 58 | Passes a request through an initializer call | Fail | Pass |
| 59 | Recognizes a direct Ktor helper call consumed by another call | Fail | Pass |
| 60 | Rejects a forwarded name from a different lambda's scope | Pass | Pass |
| 61 | Rejects a rewritten collection before its local helper call | Pass | Pass |

## What the rounds measure

Run the same spec against each revision. Select one example at a time
using `--location FILE:LINE` and verify that exactly one example ran.
Of 61 rounds, 44 failed on the baseline and 17 were passing controls.
Several examples exercise the same code, so these counts do not measure
independent defects.

## CLI accuracy

Export `bin/noir_spec --dry-run` with `NOIR_ANALYZER_BENCHMARK_MANIFEST`
set to a fresh JSONL file. Keep fixture paths under `fixtures/kotlin/`.
Use the same manifest for both executables with
`scripts/analyzer_benchmark.py --binary BASE --candidate NEW --manifest FILE --runs 1`.
The benchmark scores extra routes on exhaustive fixtures and compares
parameter names and locations on matched routes.

| Fixture | Matched routes | Extra inputs before → after | Missing inputs before → after |
| --- | ---: | ---: | ---: |
| 79 existing Kotlin fixtures | 455 | 0 → 0 | 0 → 0 |
| `http4k_handler_keys` | 2 | 0 → 0 | 4 → 0 |
| `http4k_local_arguments` | 2 | 2 → 0 | 1 → 0 |
| `http4k_receiver_keys` | 2 | 0 → 0 | 3 → 0 |
| `ktor_handler_keys` | 2 | 0 → 0 | 5 → 0 |
| `ktor_key_presence` | 2 | 0 → 0 | 4 → 0 |
| `ktor_local_arguments` | 2 | 2 → 0 | 2 → 0 |
| **Total** | **467** | **4 → 0** | **19 → 0** |

Both builds missed zero routes and reported no scan errors. Neither
returned extra routes on the 83 exhaustive fixtures. The six new projects
account for all input improvements. These measurements cover the fixture
expectations only.

## Boundaries

The extractors require complete keys. They do not fold mutable locals
or infer an unqualified key from another file. They retain referenced
lambdas conservatively. A local function can inherit a request through
a single argument in the same statement list. The analysis uses the
first recognized request source, skips transfers across intervening
assignments or nested scopes, and bounds the statement check at 256
siblings. It cannot resolve arbitrary helper return values or overloads.

## Performance measurements

Both CLIs use Crystal 1.22.0 on Linux with `just build` and
`--no-debug --single-module`. Generate the handlers, locals, http4k-handlers
and spring-servlet projects as described in `scripts/measure_kotlin_benchmark.py`.
Run those scenarios with `--pairs 15` and one GC marker on one CPU. Both
executables are warmed up, execution order alternates and each iteration
checks the expected routes and input locations.

An initial implementation increased median paired wall time by 4.0% on
Ktor handlers and 6.8% on Ktor local functions. The final implementation
scans declarations and initializers together and skips repeated walks of
known request aliases. The ratios below compare each final sample with its
baseline pair. Parentheses show 95% percentile intervals from 10,000
bootstrap resamples of the 15 paired ratios.

### Isolated extraction

Use `scripts/benchmark_kotlin.cr` built with `--release --no-debug` and the
Linux linker flag from the justfile. Run with argument `1500`, one CPU,
`GC_MARKERS=1`, `GC_INITIAL_HEAP_SIZE=256M` and `GC_FREE_SPACE_DIVISOR=1`.
Use the same pairing as the CLI comparison. All three checksums matched.

| Workload | CPU ratio | Median allocated bytes before → after | Change |
| --- | --- | ---: | ---: |
| Ktor handlers | 0.982 (0.915–1.050) | 5,494,784 → 4,274,768 | −22.2% |
| Ktor scope functions | 0.988 (0.740–1.062) | 358,960 → 267,296 | −25.5% |
| http4k handlers | 1.001 (0.954–1.173) | 4,755,344 → 3,198,624 | −32.7% |

The allocation totals cover the extractor workloads. CLI peak RSS also
includes the rest of the process, so the two measurements can move in
different directions.

### CLI scans

| Project | Wall time | CPU time | Peak RSS |
| --- | --- | --- | --- |
| Ktor handlers | 0.993 (0.918–1.088) | 0.992 (0.938–1.029) | 1.063 (1.061–1.072) |
| Ktor local functions | 0.985 (0.965–1.068) | 0.985 (0.934–1.070) | 1.058 (1.051–1.064) |
| http4k handlers | 1.003 (0.945–1.058) | 0.988 (0.942–1.096) | 1.050 (1.049–1.054) |
| Spring servlet | 0.966 (0.874–1.017) | 0.967 (0.939–1.012) | 1.068 (1.058–1.075) |

All timing intervals include parity. The paired median peak RSS increased
by 5.0–6.8%. Across runs the baseline median RSS varied by several MiB, so
we repeated the same 15-pair measurement on fresh byte-identical copies
of both binaries.

| Repeat on copies | Wall time | CPU time | Peak RSS |
| --- | --- | --- | --- |
| Ktor handlers | 0.961 (0.927–1.003) | 0.960 (0.928–1.025) | 1.025 (1.012–1.027) |
| Ktor local functions | 0.959 (0.927–1.055) | 0.964 (0.948–1.007) | 1.018 (1.014–1.021) |
| http4k handlers | 1.015 (0.936–1.047) | 1.009 (0.927–1.053) | 1.012 (1.004–1.023) |
| Spring servlet | 0.972 (0.926–1.022) | 0.971 (0.927–1.022) | 1.004 (0.993–1.018) |

The repeat also showed higher median peak RSS, by 0.4–2.5%. The size of
that increase varied between runs. These results support lower extractor
allocations but do not establish a CLI speedup or lower process memory use.
