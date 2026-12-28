# Kotlin Spring request input checks

The baseline is `b50d2f83c`. The cases in
`spec/unit_test/miniparser/kotlin_spring_inputs_spec.cr` exercise the same
public extractor calls on both revisions. Each row records a change or an
independent regression check. The functional tests also run project detection,
method lookup, route expansion and output normalization.

## Handler parameter declarations

| Round | Behavior | Expected result |
| --- | --- | --- |
| 1 | Explicitly named request map | Bind the outer name once |
| 2 | Mutable and multi-value request maps | Report the keys read from both |
| 3 | Unused aggregate parameter | Omit the local map's name |
| 4 | DTO bound with RequestPart | Use the multipart name |
| 5 | List of multipart files | Preserve query binding on the next argument |
| 6 | Implicit array and servlet Part | Both use form fields |
| 7 | Spring value injection | Skip configuration and keep validated input |
| 8 | Qualified Pageable | Prefix page, size and sort |
| 9 | Standalone Sort | Emit only the sort key with its qualifier |
| 10 | Concatenated annotation name and constant default | Keep the complete name and resolved default |
| 11 | Dynamic or empty annotation name | Fall back to the Kotlin argument |
| 12 | Backtick identifiers | Omit the source delimiters |
| 13 | Mutable JSON map | Do not infer a key from the body variable |

## Servlet and map access

| Round | Behavior | Expected result |
| --- | --- | --- |
| 14 | Comments, raw examples and string interpolation | Only the executed expression contributes a key |
| 15 | Receiver precedence | Exclude a similarly named nested property |
| 16 | Nullable receivers and commented arguments | Keep repeated values and headers |
| 17 | Numeric and date accessors | Report header names |
| 18 | Selected servlet part | Report its form name |
| 19 | Parameter map getter and property | Keep POST form locations through aliases |
| 20 | NativeWebRequest and WebRequest | Recognize both sources |
| 21 | Nested lambda parameter | Ignore a shadow and preserve a captured alias |
| 22 | Mutable alias | Stop tracking after replacement |
| 23 | Loop owner | Restore the original receiver after the loop |
| 24 | Map writes | Keep the right-hand read alone |
| 25 | Partial keys | Accept a complete concatenation and reject dynamic fragments |
| 26 | Qualified, file and HTTP constants | Resolve the three wire names |
| 27 | Local functions | Follow a referenced declaration and ignore an unused one |
| 28 | Nested defaults and duplicates | Keep the same key in two different locations |

## Functional handlers

| Round | Behavior | Expected result |
| --- | --- | --- |
| 29 | Request after another argument with a default | Find the declared ServerRequest |
| 30 | queryParams and cookies | Distinguish query and cookie access |
| 31 | Functional MVC | Follow param and params |
| 32 | Header aliases | Follow firstHeader and asHttpHeaders |
| 33 | Example code and dynamic keys | Emit no inputs |
| 34 | Nullable request alias | Expand the correct request DTO |
| 35 | Class tokens and reactive bodies | Resolve the payload type |
| 36 | A different receiver and a shadowed argument | Ignore unrelated body calls |
| 37 | Scope functions | Keep aliases and outer captures |
| 38 | GET handler | Suppress inferred body fields |

## Review and integration

| Round | Behavior | Expected result |
| --- | --- | --- |
| 39 | Header map with a name | Still read individual headers |
| 40 | Wrong accessor arity | Ignore invalid overloads |
| 41 | Nested unresolved key | Visit key and default expressions |
| 42 | Exception variable | Restrict its shadow to the catch block |
| 43 | Bare name in another file | Do not use a project-wide constant for an unqualified request key |
| 44 | Local value in a concatenation | Mask the file constant |
| 45 | Lambda parameter with a constant's name | Restore the constant on exit |
| 46 | Formal argument with a constant's name | Keep the declared query input and skip a dynamic header |
| 47 | Secondary receiver in a nested scope | Keep the outer header map available on exit |
| 48 | Multi-path and multi-verb mappings | Reuse extracted inputs and retain first-verb constraints on all four routes |
| 49 | Next method in the same controller | Do not inherit the previous method's parameters |

## Reproducing the checks

Run the new unit spec on the baseline and candidate using the same test file.
With the suite compiled, run `bin/noir_spec -e "Kotlin Spring"` or filter by
the spec's location. The new file has 47 examples. The baseline failed 41.
The secondary receiver check also caught an intermediate shallow-copy bug
that removed a header binding outside its lambda.

Export the suite to a fresh path with
`NOIR_ANALYZER_BENCHMARK_MANIFEST=cases.jsonl bin/noir_spec --dry-run`
and keep the lines whose fixture starts with `fixtures/kotlin/`. Pass that
manifest to `scripts/analyzer_benchmark.py` with both binaries and `--runs 1`
for accuracy. Count parameters by name and location on matched routes.
Only exhaustive fixtures can contribute route false positives.

Use the three Spring generation commands in `scripts/measure_kotlin_benchmark.py`.
The annotated and servlet cases have 1,000 handlers each. The paths case
expands 250 methods to 2,000 routes. Every invocation must return one page
query and one X-Org header per endpoint. Both CLIs use Linux, Crystal 1.22,
`just build` with `--no-debug --single-module`, concurrency one, one GC marker
and the same logical CPU. After warming each binary, run 15 pairs with
alternating order. Measure peak RSS for each scan in a fresh worker.

For the isolated test, copy `scripts/benchmark_kotlin_spring.cr` to the
baseline and build both drivers with `--release --no-debug` and the Linux
link flags from the justfile. Run each binary with argument `100` for 100
passes over 100 methods per workload. Use the same CPU and run order,
`GC_MARKERS=1`, `GC_INITIAL_HEAP_SIZE=256M` and `GC_FREE_SPACE_DIVISOR=1`.
Each row emits the workload, process CPU milliseconds, bytes allocated
according to the Crystal GC and parameter count. The counter excludes
native allocations such as compiled regular expressions. The counter and
the peak RSS of a complete scan measure different costs.

## Results on this Linux host

Across 68 Kotlin fixtures the two builds matched the same 432 routes. Neither
missed an expected route or added a route in the 66 exhaustive cases.
Parameter false positives fell from 9 to 0 and misses from 13 to 0. All 22
differences came from the new functional, binding and map fixtures. These
counts describe the tested corpus. They cannot establish a project-wide
error rate on unseen applications.

The following ratios are medians of the 15 candidate/baseline pairs.
Parentheses give the 95% percentile interval from resampling pairs 10,000
times with replacement. A ratio below 1 indicates lower cost.

| CLI workload | Wall time | Process CPU | Peak RSS |
| --- | --- | --- | --- |
| Annotated | 0.898 (0.870–0.944) | 0.902 (0.857–0.940) | 0.987 (0.983–0.989) |
| Servlet | 0.818 (0.787–0.923) | 0.833 (0.811–0.909) | 0.916 (0.915–0.921) |
| Multiple paths | 0.952 (0.877–0.965) | 0.945 (0.893–0.971) | 0.989 (0.982–0.996) |

| Isolated extractor | Inputs per run | CPU ratio | Median allocated bytes before → after |
| --- | ---: | --- | ---: |
| Annotated | 30,000 | 0.519 (0.418–0.542) | 46,408,016 → 8,483,664 |
| Servlet | 20,000 | 1.147 (1.066–1.326) | 18,442,192 → 12,807,536 |
| Maps | 20,000 | 0.781 (0.755–0.814) | 37,293,344 → 16,801,296 |
| Functional | 20,000 | 0.565 (0.529–0.666) | 12,828,739 → 13,443,472 |

The repeated two-read servlet case used 14.7% more CPU. The old code
can reuse a compiled regular expression on 99 passes over each name.
The CLI workload visits each of 1,000 distinct receivers once. The new
handler-local walk removes three receiver-keyed regex caches. Functional
extraction allocated 4.8% more managed bytes while using less CPU. The
generated CLI workloads cover annotated controllers and servlet requests.
They do not measure end-to-end WebFlux memory use.

The walk follows lexical scopes and direct aliases. Computed keys, arbitrary
helper returns, runtime type resolution and branch-sensitive alias merging
remain outside this model.
