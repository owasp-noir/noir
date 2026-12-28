# Kotlin functional Spring routing

The comparison starts at `cd3790d25`. The cases below correspond in order
to the examples in `spec/unit_test/miniparser/kotlin_webflux_routes_spec.cr`
and the four `spring_webflux_*` functional projects. Each row records one
behavior verified during implementation or review.

## Registration boundaries

| Round | Input | Verification |
| --- | --- | --- |
| 1 | Adjacent registrations | Keep both calls on one line |
| 2 | Wrapped argument list | Keep the verb line and the handler |
| 3 | Comments between tokens | Keep the actual path |
| 4 | Client method | Ignore an unrelated receiver |
| 5 | Assigned GET predicate | Do not register a standalone predicate |
| 6 | Outbound call in a handler | Keep the outer route alone |
| 7 | Filter callback | Ignore nested verbs |
| 8 | Raw string and live verb | Ignore the example and keep the live call |
| 9 | Local helper declaration | Omit the unregistered helper body |
| 10 | Two DSL blocks on one line | Visit both roots independently |
| 11 | Another object's router | Exclude a non-Spring receiver |
| 12 | Parenthesized lambda | Accept the explicit argument form |
| 13 | Conditional registration | Collect both branches |

## Paths and predicates

| Round | Input | Verification |
| --- | --- | --- |
| 14 | Constant concatenation | Join the entire path |
| 15 | Runtime suffix | Reject the incomplete prefix |
| 16 | Unknown interpolation | Do not invent a path variable |
| 17 | Qualified project constant | Use the full indexed path |
| 18 | File constant in a template | Substitute its value |
| 19 | Parameter masking a constant | Do not use the masked value |
| 20 | Raw Kotlin literal | Read its content |
| 21 | Parenthesized path | Unwrap before resolving |
| 22 | Two nested blocks on one line | Join both prefixes |
| 23 | Sibling nests | Restore the outer prefix |
| 24 | Unresolved nest | Suppress its descendants, retain the next sibling |
| 25 | Multiline conjunction | Combine an accept predicate and a path |
| 26 | Alternative paths | Avoid choosing one arbitrarily |
| 27 | Pathless verb in a nest | Use the parent path |
| 28 | Path predicate on a verb | Extract the path operand |

## Handler identity and calls

| Round | Input | Verification |
| --- | --- | --- |
| 29 | Same receiver name in two functions | Use each function's type |
| 30 | Qualified type after an annotation | Use the simple handler class |
| 31 | Parameter hiding a constructor field | Prefer the parameter |
| 32 | Commented argument list | Keep the live receiver type |
| 33 | Unqualified callable | Preserve the reference |
| 34 | Wrapped reference | Associate it with the correct verb |
| 35 | Inline handler and reference on one line | Avoid borrowing the sibling's handler |
| 36 | Multiline call | Record the callee's own source line |
| 37 | Call-like text in a log message | Keep the logger alone |

## Inline inputs and review

| Round | Input | Verification |
| --- | --- | --- |
| 38 | Implicit request | Extract a query key from it |
| 39 | Named request | Follow a header alias |
| 40 | Same-line lambdas | Isolate query and cookie locations |
| 41 | Nested implicit receiver | Restore the outer binding |
| 42 | Explicit argument | Ignore an unrelated implicit receiver |
| 43 | Body on GET and POST | Expand the DTO only on POST |
| 44 | Qualified and file-local keys | Report the resolved names |
| 45 | Korean path and query key | Recover the handler by byte offset |
| 46 | Fully qualified DSL | Accept the Spring package |
| 47 | Explicit this | Recognize the current router |
| 48 | Named pattern after handler | Read the correct path |
| 49 | Predicate and handler references | Select the handler |
| 50 | Predicate followed by trailing lambda | Keep the lambda as the handler |
| 51 | Local receiver alias | Restrict its type to the nest |
| 52 | Dotted conjunction | Join the path and accept predicate |
| 53 | RouterFunctions builder | Preserve the mounted lambda span |
| 54 | Local value masking a file constant | Suppress the dynamic template |
| 55 | Enum and ordinary properties | Keep enum entries and the method call |
| 56 | Comment inside navigation | Reconstruct the qualified callee |
| 57 | spring_webflux_scope | Bind the two receivers to distinct request keys |
| 58 | spring_webflux_inline | Extract four inputs including the JSON field |
| 59 | spring_webflux_paths | Find all mounted routes without predicate-only endpoints |
| 60 | spring_webflux_methods | Share a handler across verbs without losing the POST body |
| 61 | spring_webflux_imports | Resolve a multiline reference in another file without callee enrichment |

## Validation method

The focused suite includes 447 existing examples and 56 new ones. Of the
47 new cases using only pre-existing APIs, 38 fail on the baseline. Eight
inline-input checks and one span check use new APIs. They run on the
candidate. Five projects exercise the CLI, including a handler whose
declaration is in a different file.

Export the full suite with `NOIR_ANALYZER_BENCHMARK_MANIFEST` pointing to
a new JSONL file and `bin/noir_spec --dry-run`. Keep the lines with a
fixture starting with `fixtures/kotlin/`. Run `scripts/analyzer_benchmark.py`
with that manifest, both binaries and `--runs 1`. The benchmark scores
extra routes only for exhaustive fixtures and compares parameter names
and locations on matched routes.

Use the Spring generation commands in `scripts/measure_kotlin_benchmark.py`
for annotated, reference and inline scenarios. Each has 1,000 routes.
The annotated case expects a query and a header per route. The functional
projects exercise discovery with no request keys. Every scan verifies the
complete set of endpoints and inputs. Both binaries were built on Linux
with Crystal 1.22 and `just build` using `--no-debug --single-module`.

For an isolated comparison, use the same `scripts/benchmark_kotlin_spring.cr`
on both revisions, built with `--release --no-debug` and the justfile's
Linux linker flag. Run with argument `100`, one GC marker, a 256 MiB
initial GC heap and `GC_FREE_SPACE_DIVISOR=1`. The route cases reuse a
pre-parsed tree and collect inline callees by default. They check verb,
path and handler or callee before timing 100 passes over 100 routes.
Crystal GC allocation counts exclude native allocations.

Pin both binaries to the same logical CPU. Use a single CLI worker and
one GC marker. Warm each executable, alternate order over 15 pairs, and
take the median of candidate/baseline ratios. Parentheses show the 95%
percentile interval from 10,000 bootstrap resamples of those pairs.

## Results before integrating subsequent main changes

For 73 Kotlin fixtures, matched routes increased from 439 to 443.
Extra routes fell from 3 to 0 on the 71 exhaustive cases, and missed
routes fell from 4 to 0. On matched routes, extra inputs fell from 1 to 0
and misses from 6 to 0. These are fixture counts. The improvements come
from the new cases, and no errors were observed in the older fixtures.

| CLI project | Wall time ratio | CPU ratio | Peak RSS ratio |
| --- | --- | --- | --- |
| Annotated | 0.924 (0.854–0.960) | 0.912 (0.857–0.945) | 1.001 (0.998–1.005) |
| Reference | 0.866 (0.844–0.938) | 0.853 (0.829–0.917) | 1.031 (1.024–1.038) |
| Inline | 0.769 (0.691–0.798) | 0.773 (0.702–0.782) | 1.025 (1.016–1.034) |

| Isolated route extractor | CPU ratio | Median allocated bytes before → after |
| --- | --- | ---: |
| Annotated | 0.447 (0.409–0.484) | 27,173,024 → 18,944,464 |
| Reference | 0.817 (0.801–0.846) | 12,604,480 → 9,560,048 |
| Inline | 1.133 (1.044–1.192) | 14,541,072 → 11,390,944 |

The inline extractor includes callee discovery and used 13.3% more CPU.
The CLI skips that work unless requested. All three CLI cases were faster.
The two functional projects used about 1.2–1.4 MiB more peak RSS despite
lower allocation totals in the isolated extractor. The annotated project's
peak RSS interval includes no change. These results are specific to the
generated workloads and build settings on this Linux host.

The DSL walk follows recognized registrations, direct aliases and known
prefixes. Arbitrary helper returns, dynamically computed paths and ambiguous
alternative predicates remain unresolved. The measurements do not cover
all possible application shapes.
