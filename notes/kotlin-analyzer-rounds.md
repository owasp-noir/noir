# Kotlin analyzer accuracy and performance rounds

Base: `92142b000` (`origin/main`, fetched before branching).
Branch: `fix/kotlin-analysis-accuracy-performance`.
Integration base: `052c4fe92`; rebased before the full suite.

Each round records an independently reviewed behavior or measurement. Targeted
regressions are checked against the baseline before implementation; final build,
full suite, lint and PR CI are checked before merge. Synthetic measurements are
reported separately from real fixture results; they do not establish corpus-wide
precision/recall or production speedups.

| Round | Focus | Evidence and outcome |
| --- | --- | --- |
| 01 | Latest-main baseline and repository boundaries | Clean checkout; branch created from freshly fetched `origin/main`. Read root/spec instructions; adapters continue to use engine source access. |
| 02 | Kotlin coverage baseline | Focused baseline compiled from unchanged main sources: 233 examples, 24 expected regression failures, 0 errors. The original cold full-suite artifact was rejected because test inputs changed during compilation; it was not used as validation evidence. |
| 03 | Literal-only constant validation | Complete-token validation rejects literal prefixes of dynamic initializers and method calls. Regression: `does not retain a literal prefix of a dynamic constant initializer`. |
| 04 | Kotlin raw string constants | Single-line triple-quoted constant values retain their content and raw backslashes. Regression: `reads complete single-line raw string constants`. |
| 05 | Escaped quotes in constants | Quoted values skip escaped quotes and use the AST extractor's existing escape decoder. Regression: `keeps escaped quotes inside constant values`; direct utility tests cover Unicode escapes and byte offsets. |
| 06 | Constant concatenation correctness | Constant concatenation reads complete raw/escaped tokens rather than stopping at the first quote. Normal templates, type-qualified constants and long-chain existing tests remain green. |
| 07 | Annotation call expressions | Only `arrayOf` and `kotlin.arrayOf` contribute annotation arrays. Arbitrary calls no longer leak their string arguments or method operands into mappings. Positive array and method-list tests remain green. |
| 08 | Additive expression operators | Both Spring and shared Ktor/http4k string-expression readers reject subtraction rather than concatenating operands. Ordinary parenthesized additions remain supported. |
| 09 | Annotation expression resource bounds | Recursive string-expression resolution stops at depth 64 and concatenated output at 4096 bytes. Oversized Spring values remain explicitly unresolved; deeply nested Ktor values do not invent routes. |
| 10 | STOMP qualified constant resolution | STOMP constant lookup normalizes navigation spacing/comments and retains qualifiers: `Other.PATH` cannot resolve through an unrelated bare `PATH`. Exact qualified and local lookups remain available. |
| 11 | STOMP expression validation | STOMP validates complete literal tokens before interpreting concatenation. Two literals form `/api/ws`; raw literals retain raw backslashes; arbitrary calls contribute no endpoint. |
| 12 | Conflicting wildcard imports | Bare and type-qualified wildcard candidates must agree on value; import order no longer selects a conflicting candidate. Both import orders are exercised. |
| 13 | Kotlin import precedence | Explicit imports and local declarations precede same-package names, which precede wildcard imports. Same-package qualified names now win over stars. Kotlin Java-type aliases map back to the declaring Java basename; comments cannot provide aliases. |
| 14 | Constant-index fast path | An empty project constant table skips source masking and import/name scans while preserving independent per-source hashes and local interpolation expansion. Allocation/timing measurement is recorded in round 18. |
| 15 | Ktor source gates | Ktor gates accept spaced Route/Routing receivers and qualified Resource annotations, and reject routing-name substrings. The adapter reuses the source-role mask for model indexing. Same-file and cross-file resource paths are tested. |
| 16 | Ktor request alias scopes | Request aliases are copied at Kotlin statement scope boundaries; unknown shadowing declarations clear the inner binding without changing the outer one. Forwarded aliases remain readable. Existing body/form/query tests pass. |
| 17 | Ktor parameter deduplication | Query, header, form and cookie sinks are deduplicated at all three Ktor route emission paths. The regression reads each location twice and expects one name per location. |
| 18 | Repeatable resource and speed measurements | Seven alternating runs at the same integration base: mock scan time decreased 17.4%; peak RSS median increased 1.2%. Empty-index allocated bytes decreased 98.1%, conflicting-import allocated bytes decreased 72.4%. Early conflict exits, an annotation-character prefilter and model indexing inside the mask callback address measured overhead. Full results and limits follow below. |
| 19 | Code review and integrated regressions | Self-review preserved qualified array calls with comments/spacing and qualified STOMP references with whitespace. It also found two regressions in the first implementation: initializer reads before alias shadowing, and fully qualified Java types sharing an import alias spelling. Both are fixed and covered. First full run: 12,656 unit examples passed; four functional assertions exposed those two new guard cases. Latest focused run: 237 examples passed. The expanded integration fixture has eight expected routes: baseline FP=3/FN=4, candidate FP=0/FN=0; the unrelated header is absent and the shadow-initializer header is retained. |
| 20 | Full validation and delivery gates | Ordered full suite passed: 12,656 unit + 41,667 functional examples. Randomized full suite passed: 54,323 examples (seed 52592). No failures/errors in either final run. CLI build, formatting/lint and Crystal fixture smoke passed (136 endpoints, 7 technologies, no scan errors). PR checks must pass before merge; the pull request records final CI and merge status. |

The final ordered and randomized runs initially ran concurrently. The randomized
run passed all 54,323 examples (seed 52592); the ordered functional half passed
41,667. The ordered unit half hit the existing Laravel controller-scaling timing
assertion under that load (1.733 s against a 1.265 s limit). That example passed
alone, and the normal `just test` recipe was rerun without the randomized process.
The rerun passed all 12,656 unit and 41,667 functional examples. No timing
threshold was changed.

## Fixture-corpus comparison

The exported functional manifest selects all 54 fixture records whose path
contains `kotlin`, covering five Kotlin analyzers and five JVM adapters that
accept Kotlin source. Of these, 52 fixtures specify exhaustive route counts;
the remaining two are not evidence about extra routes.

| Metric | Baseline | Candidate |
| --- | ---: | ---: |
| Expected routes matched | 400 | 404 |
| Extra routes in exhaustive fixtures | 3 | 0 |
| Missing expected routes | 4 | 0 |
| Extra parameters on shared routes | 1 | 0 |
| Missing parameters on shared routes | 0 | 0 |
| Scan errors | 0 | 0 |

Only `ktor_constant_accuracy` changes its observations; the other 53 records
are unchanged. The new fixture exercises raw/escaped and concatenated constants,
dynamic initializer rejection, qualified resources, receiver spacing, request
alias scopes/initializer order, and aliased plus fully qualified Java constants.
The eight expected routes and their parameters are asserted by the functional
tester. The corpus script's incidental timing samples were collected during
compilation and are excluded from performance claims.

This uses `scripts/analyzer_benchmark.py` with the exported manifest filtered
by fixture name, identical configuration per case, both CLI binaries, and
`--runs 1` for the accuracy pass. Dedicated performance runs below are isolated.

## Controlled measurements

Linux x86_64, four CPU quota cores, 16 GiB cgroup limit, Crystal 1.22.0 /
LLVM 22.1.3. Both CLI builds use integration base `052c4fe92`; the candidate
adds this PR. Debug CLI flags are identical. Helper binaries use `--release
--no-debug --link-flags=-Wl,--no-export-dynamic`. Seven alternating paired
runs follow one warm-up per CLI. Both scans produce the same two routes and
exactly 50 JSON body fields, with zero scan errors.

The project is generated with:

```sh
python3 scripts/generate_kotlin_benchmark.py tmp/kotlin-perf --models 4000 --fields 50
```

CLI options: `scan <project> --config-file <empty-config.yml> --concurrency 1
--no-log --no-color --no-spinner -f json`. A fresh Python worker records
`perf_counter_ns` around each subprocess and Linux child `ru_maxrss`.

| Mock project metric | Baseline median | Candidate median | Change |
| --- | ---: | ---: | ---: |
| CLI wall time | 3307.278 ms | 2731.400 ms | -17.4% |
| Peak RSS | 78,824 KiB | 79,804 KiB | +1.2% |

The peak-RSS sample ranges overlap. This establishes a speed improvement
for this synthetic model-heavy workload; it does not establish reduced
resident memory or a production-wide speedup. An earlier cross-base run
was superseded by this comparison against the same integration commit.

Pure-helper measurements use 1,000 iterations per sample:

```sh
scripts/compile_gate.sh crystal build scripts/benchmark_kotlin.cr --release --no-debug --link-flags=-Wl,--no-export-dynamic -o tmp/kotlin-helper-bench
tmp/kotlin-helper-bench 1000
```
 Allocations are deltas of `GC.stats.total_bytes`
after collection; times exclude process startup.

| Helper workload | Baseline ms | Candidate ms | Baseline allocated bytes | Candidate allocated bytes | Checksum |
| --- | ---: | ---: | ---: | ---: | --- |
| Empty project constant index | 31.544 | 0.127 | 9,999,568 | 192,512 | 0 → 0 |
| Conflicting wildcard imports | 113.901 | 34.426 | 55,003,120 | 15,205,344 | 40,000 → 0 |
| Model source roles | 1.630 | 1.759 | 302,752 | 300,208 | 2,000 → 2,000 |
| Route-marker lookalikes | 56.902 | 17.472 | 5,454,896 | 96 | 1,000 → 0 |

Conflicting imports now leave names unresolved, and marker lookalikes are
rejected as route candidates; their checksum changes are intentional.
The model-role helper alone is slightly slower, while the complete scan
reuses its model mask and performs less work. All workloads are shown.

## Scope and measurement limits

The route/parameter comparisons use static fixtures rather than a runtime server
manifest. Mock-project and pure-helper timings are separate workloads. Constant
initializers spanning several lines and literal-dollar provenance still need
richer constant metadata; arbitrary runtime string helpers cannot be evaluated.
Local request aliases are tracked through statement blocks and declarations;
mutation and implicit lambda receiver flow remain heuristic.
