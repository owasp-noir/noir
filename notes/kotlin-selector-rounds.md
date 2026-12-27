# Kotlin selector and handler scope review

Baseline: main `b2455969bbd52ed26faa7473c685966790aabf50`.
Branch: `improve/kotlin-accuracy-performance`.
Refreshed main: `6ec7c68dc` (test-compiler changes only; CLI sources match the baseline).
Final integration base: `cc63f94aa`; later main changes were integrated after the isolated measurements.

Each round below has a separate hypothesis and regression check or measurement.
The baseline and candidate use identical inputs and matching optimization/link settings.

| Round | Investigation | Validation |
| --- | --- | --- |
| 01 | Resolve current main and isolate the work branch | Remote main verified; clean branch created; baseline CLI rebuilt. |
| 02 | Reproduce selector and handler failures on unchanged main | 321 examples: 37 failures confined to the initial 43 new cases. All 278 existing examples passed. |
| 03 | Distinguish named path labels from their values | Select the expression after the label; never resolve the label as a constant. |
| 04 | Exclude unrelated named arguments from route paths | Read only the path parameter instead of searching other argument values. |
| 05 | Reject unknown static paths without borrowing a package string | Keep an unresolved remotePath unresolved even when basePackage is literal. |
| 06 | Resolve reordered static mount arguments | Honor remotePath by name in reordered static calls; ignore configuration strings. |
| 07 | Resolve constants and additions in static mount paths | Use the same complete string-expression resolver as ordinary route paths. |
| 08 | Keep unresolved resource scopes from producing partial paths | Stop unknown resource scopes and explicitly unresolved typed paths; retain handler values. |
| 09 | Cover TRACE and CONNECT selectors | Recognize both selectors and normalize an otherwise empty path to /. |
| 10 | Resolve qualified and aliased method owners | Keep qualified HttpMethod and explicit aliases; reject unrelated owners. |
| 11 | Stop unknown method selectors | Do not descend through an unknown method constraint. |
| 12 | Carry method constraints through nested paths | Carry the selected method through route prefixes to the actual handle call. |
| 13 | Attribute inputs to individual handle blocks | Scan each handle lambda independently; nested inputs stay on their own URL. |
| 14 | Check incompatible method intersections and unrestricted handlers | Reject contradictory constraints and represent an unrestricted handle as ANY. |
| 15 | Exclude deferred local functions and classes | Skip unreferenced deferred declarations, retain live anonymous object initializers, and isolate their aliases. |
| 16 | Scope loop bindings, including destructuring and iterable reads | Hide simple and destructured loop names only in the loop body; keep iterable reads. |
| 17 | Scope catch bindings in both Ktor and http4k | Hide catch parameters in their block and restore outer bindings afterward. |
| 18 | Shadow implicit it and root handler parameters | Respect implicit it shadowing and parameters on the outer route lambda. |
| 19 | Follow let and also request aliases | Pass the request collection into explicit or implicit callback parameters. |
| 20 | Check takeIf, takeUnless and discarded scope parameters | Follow predicate callbacks without inventing implicit parameters after an explicit discard. |
| 21 | Follow with receivers and preserve lexical captures | Resolve request members on a with receiver and preserve captured local names. |
| 22 | Follow run and apply receivers without leaking them | Use the receiver for run/apply; hide unrelated nested receivers without leaking state. |
| 23 | Resolve reordered request keys and qualified receive types | Select a named cookie key and keep the leaf, qualification, and generic status of receive types. |
| 24 | Remove repeated route path decoding | Decode the selected path once and pass it into route emission; named, typed, and empty-handler cases are covered. |
| 25 | Reduce handler traversal and temporary allocations | Skip empty handlers, use a value record for output sinks, compare node type bytes without allocating, and stop after single-key reads while preserving executable templates and other arguments. |
| 26 | Validate new complete CLI fixtures | Five new fixtures match all 20 routes and input locations with no scan errors; main had 8 route FP, 9 route FN, 11 parameter FP and 4 parameter FN in these cases. |
| 27 | Compare the existing Kotlin/JVM fixture corpus | Exported 64 cases from the fresh functional runner, including handwritten expectations and the Kotlin Quarkus fixture. Candidate matches all 448 expected routes, with zero route/parameter FP/FN and zero scan errors. Main matches 439 routes with 8 route FP, 9 route FN, 11 parameter FP and 4 parameter FN. |
| 28 | Measure extractor allocation traffic and end-to-end speed/RSS | Completed the 15-pair extractor and 21-pair exact-output CLI comparisons below. Ordinary/empty/response allocations fall 17/40/25%; model-workload paired wall time falls 7.2%. Other time intervals are inconclusive; peak RSS medians rise 0.2–0.9%, and negative marker inputs allocate 9.7% more. |
| 29 | Run complete tests, formatting, lint and a CLI smoke scan | Executed all 57,207 staged examples. The rebuilt runner passes 44,326 examples; all 356 focused Kotlin checks pass. Native-cache and temporary-path failures were corrected, and three timing checks pass when idle. Two absolute budgets also fail on unchanged baseline controls; profile results and the final CI merge gate are recorded below. CLI build, lint and 136-route Crystal / 6-route Actix smokes pass. |
| 30 | Review the final diff and verify regression controls | Reviewed path selection, method/guard propagation, deferred execution, lexical binding restoration, native byte bounds, and metadata copying. Corrected the four recall regressions described below; all 356 focused examples pass. |
| 31 | Carry method constraints across mounted functions and files | Graph regressions cover several mount edges, incompatible methods, specialized ANY handlers, and fixed verbs. |
| 32 | Recheck shared-method guards and route metadata | Graph regressions cover independent GET/POST guards, open-call precedence, body types, query inputs, and callees after specialization. |
| 33 | Preserve referenced local declarations without scanning literal examples | Retain called functions/classes and callable references; exclude uncalled bodies and literal mentions. Bound both the searched byte slice and identifier-hit count; conservatively retain inputs on parser recovery or budget exhaustion. |
| 34 | Validate the final source after the local-call regression review | The called-local Ktor/http4k CLI fixtures retain all inputs; the complete focused suite passes, and exact-output generated workloads include 2,000 called local functions. |
| 35 | Reuse call targets and getter arguments instead of repeating AST queries | Reuse the callee in name/receiver checks and the getter argument node in key/count checks; focused selector/scope examples pass. Final CPU/allocation comparison is recorded below. |
| 36 | Check commented call shapes and repeat controlled timing comparisons | Commented receiver, callee, named path/key and trailing-lambda examples pass; executable getter arguments remain visible. Repeated timing measurements distinguish CPU work from wall-time scheduling noise. |
| 37 | Read an optional first child through one native lookup | Native null-node semantics verified against the vendored C API; all 349 focused examples, including leaf/comment/empty-list regressions, passed. |
| 38 | Keep qualified DTOs named Parameters separate from Ktor form inputs | Main retained the JSON field while the intermediate CLI lost it. Match the complete known form type key; all 352 focused examples pass. CLI fixture confirmed the JSON field; all five new fixture cases match. |
| 39 | Separate per-case CPU time from scheduling-sensitive wall time | Completed 15 alternating pairs on one CPU using the same CPU-accounting driver and matching release flags. Every paired CPU interval includes 1, so no confirmed CPU improvement is claimed. All raw samples and checksums were retained. |
| 40 | Measure resource-index construction as well as warm route extraction | The 800-class index keeps the same checksum and reduces managed allocations by 10.1%. Its paired CPU ratio is 0.941 with a 0.764–1.091 interval, which does not establish a speed improvement. |
| 41 | Preserve legacy method values and explicit Ktor companions | Main found three aliased/companion routes that the checkpoint missed. Restore method spelling and companion owners; distinguish string paths. All 356 focused examples pass. CLI fixtures confirm legacy method spellings, companions, and the ANY string-path case. |

## Reproduction

The focused Kotlin run includes all existing Kotlin/http4k extractor examples,
the new handler/selector regressions, mounted-method graph examples, and native
node-predicate checks. It currently passes 356 examples (278 existing, 78 new).
The unchanged-main run reproduced 37 failures among the first 43 added examples.

CLI comparisons use matching `just build` binaries. Extractor comparisons use
`--release --no-debug` and the same benchmark source for both revisions.
The Linux CLI benchmark checks exact route and input-location sets before
accepting a sample; it rejects scan errors and duplicate routes or inputs.
Each sample has a fresh worker so peak RSS is independent of earlier scans.

```sh
python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-models --models 2000
python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-handlers --models 1 --handlers 2000
python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-locals --models 1 --handlers 2000 --local-functions
python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-resources --models 1 --resources 800
python3 scripts/measure_kotlin_benchmark.py BASELINE CANDIDATE --pairs 21
```

The accuracy report uses `scripts/analyzer_benchmark.py` with expectations
exported from the current functional suite, including handwritten cases.
Timing from the accuracy pass is not used for performance claims. Parameter
FP/FN counts are input-name/location differences on matched routes; missing
routes are counted separately, and route FP counts use exhaustive cases only.

## Static-analysis limits

Local declaration references are conservative: callable references, constructors,
operator/infix declarations, parse recovery, or exhausted lookup budgets retain
possible inputs. Reference searches cover at most 64 KiB of scope and 1,024 name
hits before retaining the earlier body scan. This is a syntax analysis rather
than compiler-level overload or execution-flow resolution. The bundled grammar
can also recover some parenthesized request receivers as ERROR nodes, leaving
those inputs unresolved.

## Review checks

The diff review caught and corrected four recall regressions before the final
comparison: called local declarations must retain their request inputs; indexed
handler wrappers must preserve conventional `call` callback inputs; a qualified
DTO named `Parameters` must remain a JSON body; and legacy method-value spellings
and explicit Ktor companion owners must keep their routes.
The review also checked method constraints across mount edges, authentication separation,
metadata preservation, byte offsets in Unicode/error-recovery cases, and the
actual byte range searched by the reference lookup budget.

The native type predicate compares the complete name and length, including
embedded-NUL edge cases. Comment exclusion preserves the existing suffix rule.

## Intermediate performance checkpoint

The first default-GC run kept every expected output but did not establish a
broad speed improvement: 21-pair CLI medians changed by -0.9% (models), +1.4%
(handlers), +1.0% (called locals), and -1.8% (resources). Peak RSS increased
about 4.5–5.5%. Managed extractor allocations fell about 17% for ordinary
handlers, 40% for empty handlers, 25% for response handlers, and 9% for resources.
The nine extractor timing pairs had wide dispersion, including unchanged code.
These are intermediate results, not the final performance claims.

Rounds 35–36 therefore remove repeated call-target and getter-argument queries,
add commented-call regression controls, and compare the result with both main
and this checkpoint. The controlled micro run sets the same marker count and
heap settings for every binary; the default CLI measurement remains separate.


## Extractor benchmark method

Copy the current `scripts/benchmark_kotlin.cr` into an isolated baseline checkout
before compiling it there. Build both revisions through the compile gate with
identical `--release --no-debug --threads 2` and Linux link flags:

```sh
TMPDIR="$PWD/tmp" scripts/compile_gate.sh crystal build scripts/benchmark_kotlin.cr \
  --release --no-debug --threads 2 --link-flags=-Wl,--no-export-dynamic \
  -o tmp/kotlin-extractor-bench
GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=256M GC_FREE_SPACE_DIVISOR=1 \
  taskset -c AVAILABLE_CPU tmp/kotlin-extractor-bench 5000
```

The final comparison warms both binaries, pins only the benchmark process to
one available CPU, and uses 15 alternating pairs of 5,000 driver iterations.
The driver scales the larger workloads internally. Each phase reports its own
process CPU time, wall time, managed allocation bytes, and output checksum.
The scoped-handler case returns four times the baseline checksum because the
candidate finds three inputs that main misses; that case does more analysis
and is not used as an equivalent-output speed claim. Other checksums must match.
Default-GC CLI measurements use a separate 21-pair run without these heap settings.


## Final fixture accuracy

The fresh functional runner exported 64 Kotlin/JVM cases, including the Java
Quarkus analyzer's Kotlin fixture. There are 62 exhaustive cases; the other two
cases provide no route-FP assertion. Both binaries completed every scan without
errors. Parameter differences are evaluated on matched routes, separately from
route misses.

| Metric | Main baseline | Candidate |
| --- | ---: | ---: |
| Matched expected routes | 439 | 448 |
| Route FP (exhaustive cases) | 8 | 0 |
| Route FN | 9 | 0 |
| Parameter FP | 11 | 0 |
| Parameter FN | 4 | 0 |
| Scan errors | 0 | 0 |

All differences come from the five new exhaustive regression cases; the
remaining 59 cases retain their expected routes and input locations. This is
fixture evidence, not a population-wide precision or recall estimate.


## Native build artifact verification

The first complete runner pass reported three assertions for a missing `/live`
route in the existing Rust Actix literal fixture. The unchanged baseline CLI
reproduced the same miss. A C API probe showed that the prebuilt Rust parser
object rejected the valid Unicode escape with a separator, while an object
compiled from the checked-in grammar accepted it.

All 21 native objects were rebuilt from the checked-in sources and compared
with the supplied objects. Only `grammars/rust/parser.o` differed. In particular,
the shared runtime and Kotlin parser/scanner were byte-identical. The runner
and final CLI were rebuilt with the corrected native object; no Rust source or
fixture expectations were changed. The final complete-test results below use
those rebuilt artifacts.


The first core pass also exposed four test-environment failures: compilation
used a temporary directory inside the checkout, and that setting was inherited
by tests that expect a directory outside any repository. Running with
`TMPDIR=/tmp` restored all 18 Kotlin Spring merge checks and the Git outside-
repository check without source changes. Compile temporary paths and runtime
test temporary paths are kept separate in subsequent checks.


## Final extractor CPU and allocation comparison

Both release binaries used the same driver, one CPU, 5,000 driver iterations,
and 15 alternating pairs after warming. CPU columns are separate medians; the
ratio column is the median of paired candidate/baseline CPU ratios, with a
bootstrap 95% interval. Each interval includes 1, including unchanged controls.
These timings do not establish a CPU speed improvement on this host.

| Workload | Main CPU ms | Candidate CPU ms | Paired CPU ratio (95% interval) | Managed allocation change |
| --- | ---: | ---: | --- | ---: |
| `empty_index` | 1.312 | 0.686 | 0.793 (0.365–1.484) | -0.0% |
| `conflicting_imports` | 534.622 | 513.667 | 0.985 (0.831–1.145) | -0.0% |
| `source_roles` | 26.639 | 25.580 | 0.947 (0.840–1.293) | -0.0% |
| `route_marker_lookalikes` | 296.964 | 335.603 | 1.081 (0.908–1.294) | +9.7% |
| `model_mask` | 97.022 | 102.318 | 1.033 (0.890–1.225) | +0.0% |
| `ktor_handlers` | 1140.414 | 1055.460 | 0.877 (0.804–1.180) | -16.8% |
| `ktor_empty_handlers` | 137.156 | 121.409 | 0.874 (0.637–1.189) | -39.8% |
| `ktor_response_handlers` | 241.565 | 238.532 | 0.923 (0.831–1.023) | -25.2% |
| `ktor_scoped_handlers` | 63.982 | 63.880 | 0.977 (0.772–1.211) | +37.0% |
| `ktor_resource_index` | 513.740 | 475.557 | 0.941 (0.764–1.091) | -10.1% |
| `ktor_resources` | 185.987 | 206.437 | 1.000 (0.919–1.113) | -9.1% |

All equivalent-output checksums match. The scoped-handler checksum rises from
250 to 1,000 because three previously missed inputs are found. Its +37.0%
allocation traffic therefore accompanies four times the recognized output.
The negative marker-lookalike workload has the same empty output and +9.7%
allocation traffic; this remains a tradeoff. The ordinary, empty, response,
resource-index and resource workloads reduce allocations by 9–40%. Managed
allocation totals do not measure native allocations or peak process RSS.

## Absolute timing-budget controls

With no compiler running, Fastify, Hono and Rust guard timing checks passed.
Django and Effect still exceeded their absolute limits, including after an
explicit GC configuration. Identical two-case compact builds from unchanged
`6ec7c68dc` and the candidate reproduced the limits in the baseline too:
Django failed 3/3 baseline runs and 1/3 candidate runs; Effect failed 3/3 on
both. Routes/count assertions passed. These local compact-run limits are kept
visible rather than counted as passing tests. Normal-compiler checks and final
combined-tree CI are reported separately.


## Final default-GC CLI comparison

Each workload has 21 alternating pairs after warming both matching `just build`
binaries. Every sample matches the exact expected routes and input locations,
with no duplicates or scan errors. Each scan uses one analyzer worker and a
fresh measurement process. These are default-GC CLI scans, separate from the
controlled extractor heap settings.

| Workload | Routes / inputs | Main wall ms | Candidate wall ms | Paired wall ratio (95% interval) | Main / candidate peak KiB |
| --- | ---: | ---: | ---: | --- | ---: |
| models | 2 / 50 | 3996.38 | 3520.85 | 0.928 (0.906–0.985) | 59,076 / 59,332 |
| handlers | 2002 / 6050 | 3938.71 | 3794.78 | 1.074 (0.901–1.140) | 57,856 / 58,124 |
| locals | 2002 / 6050 | 4111.75 | 3837.55 | 0.968 (0.884–1.021) | 57,940 / 58,476 |
| resources | 802 / 850 | 2227.52 | 2328.17 | 1.050 (0.927–1.170) | 50,884 / 50,980 |

Wall columns are separate medians. Paired ratios use candidate/baseline for
each matched pair; they are not the ratio of those separate medians. On this
host, the model workload has a paired median wall reduction of 7.2%, with a
0.906–0.985 interval. The other wall intervals include 1, and every CPU interval
includes 1. These results do not establish a broad scan-speed improvement.
Peak RSS medians increase by 0.2–0.9% across the workloads. Allocation traffic
fell in the extractor cases above, but peak process memory did not decrease.

| Workload | Main CPU ms | Candidate CPU ms | Paired CPU ratio (95% interval) |
| --- | ---: | ---: | --- |
| models | 3963.53 | 3533.44 | 0.936 (0.881–1.004) |
| handlers | 3942.61 | 3790.36 | 1.064 (0.901–1.141) |
| locals | 4089.22 | 3807.03 | 0.965 (0.888–1.029) |
| resources | 2195.47 | 2322.16 | 1.047 (0.941–1.167) |


## Complete-test validation and limits

The complete staged run covered 57,207 examples (44,326 runner, 1,760
components, 11,121 core). The rebuilt runner passes all 44,326 examples. All
356 focused Kotlin/http4k, method-mount and native-helper examples pass. The
four temporary-path assertions pass with `TMPDIR=/tmp`, and idle Fastify,
Hono and Rust budget checks pass. No unrelated time limit was relaxed.

Before final integration, Django's 10-second and Effect's 3-second absolute
budgets remained exceeded on this host. They also reproduce in the unchanged-baseline controls above. A
standard compiler run, including CI's `--single-module --no-debug` flags,
again passes all 356 Kotlin examples but exceeds those two limits. These are
reported as local validation limits, not successful tests. The pull request's
complete standard CI on the final combined tree is required before merging.

The final measured CLI was built successfully from the frozen Kotlin change
set against `6ec7c68dc`, with source-matching native objects. Its SHA-256 is
`7d168274518fb0f35b18bb2d426a22d4f6ffdc5cf7cda3c2e92e4d6da36a16ed`.
The baseline CLI SHA-256 is
`0c4804d173aa0a9ea31d90e2d19a896414244fe3a251585a588baaf8e30b9ea9`.
The final CLI recheck again matches all 448 expected routes across the 64
Kotlin/JVM cases. These measurements isolate the Kotlin changes before
integrating later main changes in other languages; final integration is
validated separately.


After rebasing onto `cc63f94aa`, the shared Tree-sitter conflict was resolved
by preserving main's Python/Ruby symbol caches and field-ID APIs alongside
the Kotlin predicates and descendant lookup. The integrated standard
`--single-module --no-debug` run has 359 examples: all 356 focused Kotlin
examples and both Django cases pass. Effect's existing 3-second budget
is the remaining local limit (4.97 seconds); the same workload also exceeds
that budget in unchanged-baseline controls. Final complete CI remains the
merge gate. Formatting and lint on the integrated tree pass with no issues.
