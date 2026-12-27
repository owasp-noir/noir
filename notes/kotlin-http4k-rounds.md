# Kotlin routing and scan costs

Baseline `abd579de4`. Each round below has a distinct behavior to verify.
The focused cases live in `http4k_precision_spec.cr`, `kotlin_engine_spec.cr`
and `tree_sitter_node_predicates_spec.cr`. The functional cases also run
detection, constant indexing, mounting, parameter conversion and optimization.

## Contract registrations

| Round | Change or review | Verification |
| --- | --- | --- |
| 1 | Read assignments from the syntax tree | A line comment cannot register a helper |
| 2 | Read description assignments in the same scope | A block comment cannot add documentation |
| 3 | Ignore literal contents | A raw Kotlin example cannot register an unused helper |
| 4 | Check the assignment receiver | Other objects' routes and description paths stay private |
| 5 | Accept explicit `this` | Comments between the receiver and dot are harmless |
| 6 | Resolve the description expression | A constant plus a literal yields the full path |
| 7 | Model reassignment | Only the last straight-line description is live |
| 8 | Unwrap registration expressions | A comment and parentheses do not hide a helper |
| 9 | Expand `listOf` registrations | Both helpers are found without harvesting arbitrary arguments |
| 10 | Mount a contract directly | Both a description and a helper keep the outer prefix |
| 11 | Stop at nested callbacks | A separate lambda cannot register an outer route |
| 12 | Follow conditional bodies | Both an if block and a when branch can register helpers |
| 13 | Accept an ordinary lambda argument | `contract({ ... })` retains the description |
| 14 | Read inline `bindContract` at registration | A root contract retains the handler query |
| 15 | Require registration | A local unused contract in a router stays hidden |
| 16 | Separate registration and helper ownership | The named contract in `http4k_contracts` appears at two distinct mounts |
| 17 | Preserve the helper file | `http4k_contract_source` checks the callee name, line and Kotlin file |

## Routing expressions and handler inputs

| Round | Change or review | Verification |
| --- | --- | --- |
| 18 | Unwrap the binding and verb independently | A parenthesized Method reference still binds |
| 19 | Unwrap the mounted router | A grouped router keeps its prefix |
| 20 | Stop on unresolved inline prefixes | No fabricated root child, sibling preserved |
| 21 | Restrict bare verb pairs to routing arguments | A `mapOf` inside a filter contributes no endpoint |
| 22 | Avoid a mount from an incomplete verb binding | No mount named GET |
| 23 | Resolve imported method values in one file | A second file cannot inherit Fetch |
| 24 | Resolve aliases of the Method type | Both an alias and the full package qualify |
| 25 | Check method ownership | An unrelated enum and a commented import cannot create a route |
| 26 | Read repeated query values | `queries("tag")` adds a query parameter |
| 27 | Read cookies and retain the input location | Duplicate reads yield one cookie, including on mounted routes |
| 28 | Exclude cookie writers | Nested header access in a setter survives |
| 29 | Resolve a same-file function reference | A later declaration keeps the binding line and body callee line |
| 30 | Scan an expression body with its formal parameter | Repeated references agree and a qualified reference stays separate |
| 31 | Reject ambiguous handler bodies | Overloads and an unrelated qualified Request type contribute no inputs |
| 32 | Separate unmounted modules | A third module without a mount keeps its local URL |

## Resource use

| Round | Change or review | Verification |
| --- | --- | --- |
| 33 | Filter http4k client and model files before parsing | Both plain models and commented registrations are excluded |
| 34 | Check the filter for false negatives | Bare verb pairs, contracts and helpers without imports survive |
| 35 | Collect Java type names while streaming Kotlin input | Both Ktor and http4k resolve Java constants in mixed projects |
| 36 | Skip the Java lookup pass on Kotlin-only input | Generated projects require identical complete output |
| 37 | Share Kotlin grammar symbol names | Compare cached and native names for every node including punctuation and parser errors |
| 38 | Reuse mount traversal state | Multiple placements remain independent in the module and contract fixtures |

## Accuracy and review

The 68 Kotlin-related cases from the functional manifest include 66 with
exhaustive route counts. Compare with `scripts/analyzer_benchmark.py` on
the same inputs and both CLIs built by `just build`. Count extra routes
only for exhaustive cases and compare parameters only on matched routes.

| Observation | Baseline | Candidate |
| --- | ---: | ---: |
| Expected routes found | 451 | 461 |
| Extra routes | 6 | 0 |
| Missing routes | 10 | 0 |
| Extra inputs | 0 | 0 |
| Missing inputs | 5 | 0 |
| Scan errors | 0 | 0 |

Five cases changed. Four new projects exercise bindings, contracts, a
Java prefix with a separate Kotlin helper, and request readers. An added
third module extends the mount collision case. The other 63 observations
agree. These are regression cases, not estimates for arbitrary repositories.

A separate baseline run failed 20 of the 23 initial regression tests
that could run using the old route API (cookie assertions omitted).
The candidate passed 400 focused examples, including the cookie
assertions, parser recovery and conditional registrations. Code review
checked that function nodes stay inside their parse callback, that mount
copies preserve the helper file, and that response writes still expose
nested reads. Dynamic prefixes are deliberately left unresolved. Body
lookup for callable references is limited to one unambiguous top-level
function in the same file with a single Request parameter.

## Paired measurements

Use the same benchmark driver on both revisions with Crystal 1.22.0 on
Linux. For the extractor, build `scripts/benchmark_kotlin.cr` with
`--release --no-debug`. Run 2,500 iterations, scaled per workload by the
driver. Pin to one CPU with `GC_MARKERS=1`, `GC_INITIAL_HEAP_SIZE=256M`
and `GC_FREE_SPACE_DIVISOR=1`. Warm both binaries, then alternate order
for 15 pairs. All 12 output checksums matched across revisions.

| Workload | Baseline allocated bytes | Candidate allocated bytes | Change |
| --- | ---: | ---: | ---: |
| Ktor handlers | 22,381,648 | 12,843,008 | -42.6% |
| Empty handlers | 2,883,424 | 1,909,456 | -33.8% |
| Response handlers | 5,339,664 | 3,157,664 | -40.9% |
| Scoped handlers | 1,334,304 | 820,272 | -38.5% |
| Resource index | 9,776,272 | 7,651,744 | -21.7% |
| Resolved resources | 3,278,256 | 2,148,208 | -34.5% |
| http4k handlers | 15,951,232 | 8,861,568 | -44.4% |

The table gives median managed allocation totals. The other five cases
changed by at most 0.02%. Scoped handler CPU time had a paired median
ratio of 0.787 (95% bootstrap interval 0.728–0.919). All other extractor
CPU intervals included 1. These measurements exclude native allocations.

For end-to-end scans, use the generators listed in
`scripts/measure_kotlin_benchmark.py` and the two default `just build`
CLIs with an unmodified runtime GC. The worker checks the full route and
parameter sets for each scan and measures each child's peak RSS separately.
For each metric, divide the candidate by the baseline within each pair,
then take the median. Intervals are the 2.5th and 97.5th percentiles of
10,000 resampled medians.

| Workload, 11 alternating pairs | Routes / inputs | Wall ratio (95% interval) | CPU ratio | RSS ratio |
| --- | ---: | ---: | ---: | ---: |
| http4k models | 1 / 0 | 0.733 (0.709–0.789) | 0.724 | 0.955 |
| http4k handlers | 501 / 1,000 | 1.028 (0.978–1.129) | 1.044 | 0.996 |
| Ktor handlers | 2,002 / 6,050 | 1.023 (0.936–1.206) | 1.012 | 0.997 |
| Ktor resources | 802 / 850 | 1.151 (0.903–1.228) | 1.136 | 0.989 |

The model case exercises the file filter on 500 unregistered model
declarations importing http4k. Its peak RSS medians were 47,352 and
45,312 KiB. The other three workloads had intervals spanning 1 for all
three metrics. The wide interval and higher median on Ktor resources
prompted a second run with the CLI pinned to one CPU.

| Workload, 21 pinned pairs | Wall ratio (95% interval) | CPU ratio | RSS ratio (95% interval) |
| --- | ---: | ---: | ---: |
| Ktor resources | 0.937 (0.853–1.141) | 0.937 | 0.999 (0.995–1.001) |
| Ktor handlers | 0.917 (0.798–1.122) | 0.921 | 0.998 (0.996–0.999) |
| http4k handlers | 0.957 (0.877–1.003) | 0.924 | 0.998 (0.995–0.9998) |
| http4k models | 0.667 (0.643–0.735) | 0.687 | 0.954 (0.951–0.958) |

Only the model workload shows consistent time and RSS reductions across
both runs. The resource slowdown did not repeat under CPU affinity.
Neither run establishes the direction of the timing change for the
three route-heavy workloads.

The accuracy and performance comparisons isolate the Kotlin changes
before integrating unrelated main branch updates, including CLI startup
changes. The initial full local run passed 44,610 functional examples.
Of 14,600 unit examples, two wall time limits failed (Hono 5.24 s against
5 s and Effect 3.008 s against 3 s). Both passed together on immediate
rerun without changing any limits.
