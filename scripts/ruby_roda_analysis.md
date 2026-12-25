# Roda route and input analysis

Baseline `a657b46eb`. Each row covers a focused review of a different behavior.
The checks share the examples in `spec/unit_test/miniparser/roda_matchers_spec.cr`
and the `ruby/roda_matchers` functional fixture.

| Round | Behavior checked | Result |
| --- | --- | --- |
| 1 | Nested arrays of string alternatives | Expand branch and leaf choices in source order. |
| 2 | Word arrays | Keep literal words and skip unknown interpolated words. |
| 3 | Array before a class matcher | The matched string consumes a yielded argument. |
| 4 | Optional choice before a class matcher | Each path has its own capture position. |
| 5 | Two independent optional segments | Include both intermediate paths. |
| 6 | Unconditional true in an array | Ignore later unreachable choices. |
| 7 | False and nil | Neither a branch nor a leaf can match. |
| 8 | Empty array | No route, with sibling handling preserved. |
| 9 | Duplicate strings | Keep the first occurrence in declaration order. |
| 10 | Unknown dynamic matchers | Preserve known choices and avoid inventing a bare prefix. |
| 11 | Quoted symbols | Decode the capture name. |
| 12 | Ignored typed yields | Keep the segment with a positional fallback name. |
| 13 | String interpolation | Reuse AST spans so escaped markers stay literal. |
| 14 | Explicit Roda receiver | Recognize qualified route blocks. |
| 15 | Parameterless route | Use the request helper. |
| 16 | Blockless verb calls | Exclude them from registrations. |
| 17 | Ordinary blocks | Stop following a locally rebound request. |
| 18 | Matcher blocks | Stop treating a capture as the outer request. |
| 19 | Nested classes and methods | Do not inherit a routing context from another declaration. |
| 20 | Unrelated route receivers | Reject a client route block. |
| 21 | Terminal is matcher | A nested handler cannot consume another segment. |
| 22 | Nested method lists | Intersect static constraints and restore siblings. |
| 23 | Direct method constraints | Exclude inconsistent verbs and roots. |
| 24 | Additional all_verbs handlers | Recognize TRACE, LINK and UNLINK. |
| 25 | Mixed dynamic method lists | Avoid narrowing on incomplete evidence. |
| 26 | Empty method list | Exclude every verb. |
| 27 | Repeated choices | Apply the variant limit to distinct states. |
| 28 | Large products | Bound each expansion to 256 states and keep processing later handlers. |
| 29 | Rack GET and POST | Map query and form keys only for the bound receiver. |
| 30 | Rack env | Normalize HTTP headers while excluding metadata. |
| 31 | Parsed request body | Trace JSON and form aliases back to the request. |
| 32 | Identical handler text | Include outer shadowing in the request cache key. |
| 33 | Rebound handler argument | Exclude both collection and body reads on a local capture. |
| 34 | Request named params | Distinguish the request from the params hash. |
| 35 | Request helper shadowing | Retain reads through the independent route receiver. |

## Accuracy checks

The first 25 route cases failed 23 times on the original extractor. Three
more cases cover empty and dynamic method constraints and repeated choices.
Seven examples exercise handler inputs. All 35 pass alongside the existing
parser examples.

A separate local dispatch check used Ruby 3.3.8, Roda 3.91.0 and Rack 3.1.20.
Rack mock requests checked status and body before comparing each HTTP method
and concrete path with the CLI templates. A placeholder matched one nonempty
segment. The previous CLI had the same Ruby analyzer as the baseline.

| Request group | Cases | Prior misses | Prior extra matches | Branch mismatches |
| --- | ---: | ---: | ---: | ---: |
| Users or groups, numeric ID and details | 2 | 2 | 0 | 0 |
| Method-constrained save, optional draft and rejected GETs | 4 | 0 | 1 | 0 |
| Optional v1 before a string capture | 2 | 0 | 0 | 0 |
| Terminal is with POST and rejected child path | 2 | 0 | 1 | 0 |
| TRACE, LINK and UNLINK | 3 | 3 | 0 | 0 |
| Independent optional a and b | 4 | 2 | 0 | 0 |
| Two branches with show and view | 4 | 3 | 0 | 0 |
| Implicit request helper | 1 | 1 | 0 | 0 |

These 19 successful and three rejected requests target known edge cases.
They do not estimate error rates in unrelated applications.

## Measurement

Copy `scripts/ruby_roda_benchmark.cr` to the same path on the baseline and
build each revision with Crystal 1.22.0 on Linux.

```sh
scripts/compile_gate.sh crystal build scripts/ruby_roda_benchmark.cr --release --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/roda-bench
./bin/roda-bench
```

The benchmark checks the method, path, path parameters, source line and
request name of 4,000 routes in 100 files on every pass. Each fresh process
takes the median of seven passes. The table uses the median of four processes
per revision with alternating execution order. Cold includes building the
Ruby index. Warm reuses the index but still extracts every route.

| Metric | Baseline | Branch | Decrease |
| --- | ---: | ---: | ---: |
| Cold time (ms) | 134.311 | 102.766 | 23.5% |
| Warm time (ms) | 10.856 | 2.950 | 72.8% |
| Cold GC allocation (bytes) | 31,362,776 | 18,986,784 | 39.5% |
| Warm GC allocation (bytes) | 13,235,144 | 2,822,320 | 78.7% |
| Process peak RSS (KiB) | 40,904 | 31,148 | 23.9% |

Peak RSS comes from Linux child resource usage, measured separately for each
fresh process. The timings cover synthetic route extraction. They exclude
request field extraction, file discovery and report generation.

The 256-state bound can omit later combinations in very large routing trees.
Unknown matcher expressions and arbitrary regexes remain unresolved. Method
constraints and path templates approximate dispatch. Positional names for
ignored yields are synthetic. The analyzer does not run application code.
