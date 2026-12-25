# Kotlin resource and request resolution

The comparison starts at main `a657b46eb`. Both CLIs scan the same fixtures.
Each round pairs an investigation with a regression case or measurement.

## Review rounds

| Round | Check | Outcome |
| --- | --- | --- |
| 01 | Reproduce the initial failures on the original extractor | 20 of 22 examples failed. Two controls covered wildcard ties and supplied path tables. |
| 02 | Trace module-level Ktor resource reuse | Share the resolved table across files. Convert legacy string maps separately. |
| 03 | Check files without resource classes | Skip the import view for an empty index and keep single-file annotation discovery. |
| 04 | Inspect Kotlin alias syntax in the parse tree | Read each alias at its import, including intervening comments. Remove the additional full-source mask and alias regex. |
| 05 | Compare an explicit import with package and wildcard matches | The explicit target wins in either case. An explicit non-resource blocks a wildcard fallback. |
| 06 | Compare package-local declarations with wildcard imports | Prefer the current package. Two distinct wildcard matches stay unresolved. |
| 07 | Try duplicate and conflicting imports | Repeat imports are harmless. Two conflicting explicit targets cannot fall through to a wildcard. |
| 08 | Look up a subpackage and a nested class through a star import | Require the nested spelling. Importing a package does not promote every leaf name. |
| 09 | Try an unknown qualifier on a real short name | Keep the qualifier and omit the unresolved route. |
| 10 | Import the enclosing class of a nested resource | Resolve both the original outer name and an alias followed by the nested suffix. |
| 11 | Compose a parent through an alias, a wildcard and a nullable qualified name | Apply the same lookup rules to constructor types and inherit the parent query keys. |
| 12 | Collide an ordinary input type with an unrelated resource | Keep the field as an input. An invisible resource cannot become its parent. |
| 13 | Recheck deep lexical parents | An intermediate run lost the prefix of `Articles.Id.Edit`. Searching enclosing classes restores it. |
| 14 | Collide short aliases with a default-package declaration | Reserve real qualified keys before adding convenience aliases. |
| 15 | Compare http4k request and response reads | Bind the handler parameter. Ignore reads on response variables and unrelated objects. |
| 16 | Follow local copies, parentheses and reassignment | Bind after the initializer and clear stale aliases when the source changes. |
| 17 | Recheck nested lambda captures and destructuring | Hide shadowed names within the lambda. Restore the enclosing bindings afterward. |
| 18 | Check implicit and discarded parameters | Nested maps bind their own `it`. An explicit underscore does not create a request name. |
| 19 | Follow scope functions | Propagate the receiver through `let` and `also`. Retain the enclosing implicit request in `run`. |
| 20 | Distinguish a body property from a setter | Recognize `req.body.stream` and exclude body writes. |
| 21 | Insert comments between http4k infix operands | Skip comment nodes and avoid a temporary child array for each infix expression. |
| 22 | Resolve cross-file string references in a commented file | Preserve braced and short template references in the masked view. Exclude escaped dollars and literal suffixes. |
| 23 | Check Java constants referenced from templates | Retain the imported Java owner and ignore qualified names in surrounding literal text. |
| 24 | Run both new projects through the CLI | Check methods, paths and input locations, including the absence of extra parameters. |
| 25 | Compare the Kotlin and JVM manifest | Count only exhaustive cases when measuring extra endpoints. |
| 26 | Stress the shared resource table | Compare 800 typed routes using the same indexed models from 200 files. |
| 27 | Check ordinary handler workloads | Measure untyped Ktor and http4k separately to expose changes outside resource routing. |
| 28 | Investigate overhead in request-heavy code | Skip constant extraction when only calls have quoted arguments. Keep comments and newlines before literal initializers and preserve reference-only constant expressions. |
| 29 | Check unmounted routes | Bypass http4k mount resolution for bases without any named mounts. Keep the existing resolver for composed routers. |

## Accuracy

The final focused run passed 302 examples. Running the 27 examples from
`kotlin_scope_resolution_spec.cr` against the original source produced
22 assertion failures and one missing-key error. The default-package entry
was missing from the original resource table.

The project manifest contains 58 Kotlin/JVM cases, including 56 exhaustive
cases. The 56 pre-existing observations are identical. Only the two new
fixtures account for the following changes. Parameter counts are for matched
routes. A wrong method or path can produce both an extra and a missed route.

| Metric | Main | Candidate |
| --- | ---: | ---: |
| Matched routes | 413 | 418 |
| Extra routes | 4 | 0 |
| Missed routes | 5 | 0 |
| Extra parameters | 4 | 0 |
| Missed parameters | 0 | 0 |
| Scan errors | 0 | 0 |

The Ktor fixture recovers GET routes at `/library`, `/detail`,
`/library/books` and `/v2/health`. The http4k fixture recovers `/events`
and removes four response reads from two GET handlers.

These are targeted examples. The resolver does not implement compiler-level
type inference. Custom higher-order functions, dynamic aliases and changes
to outer variables across branches can still require manual review.

## Performance

Linux x86_64, Crystal 1.22.0, identical `just build` options. Run each CLI
once to warm up and then alternate the order for 21 pairs. Use an empty
configuration, concurrency 1, JSON, and no logs, colors or spinner. Each
fresh worker times the CLI subprocess and measures peak resident memory
with Linux `getrusage(RUSAGE_CHILDREN)`. CPU time includes user and system time. The table uses the median of each
metric. Every sample must match the expected methods, URLs and parameters
and contain no scan errors.

```sh
python3 scripts/generate_kotlin_benchmark.py tmp/resources --models 1 --resources 800
python3 scripts/generate_kotlin_benchmark.py tmp/handlers --models 1 --handlers 2000
```

Both generated workloads also have a health route and a 50-field JSON
body route. The separate http4k control uses 100 files with 20 GET handlers
each. Each handler reads the `page` query and `Authorization` header through
an explicit request parameter and returns `Response(OK)`.

| Scenario | Main wall ms | PR wall ms | Main CPU ms | PR CPU ms | Main peak KiB | PR peak KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 800 Ktor resources | 1252.820 | 538.544 | 1307.271 | 565.285 | 53,088 | 54,980 |
| 2,000 ordinary Ktor handlers | 955.975 | 921.423 | 998.476 | 952.170 | 58,948 | 61,576 |
| 2,000 http4k handlers | 750.049 | 710.175 | 779.411 | 736.578 | 55,752 | 57,976 |

The resource workload finished faster in all 21 pairs. Median wall time
fell 57.0% and CPU time fell 56.8%. The smaller handler changes (3.6% and
5.3% lower median wall time, faster in 15 and 16 pairs) are more sensitive
to run-to-run variation. An earlier 21-pair run before rounds 28 and 29
showed slower medians on both handler workloads. Peak RSS increased by
3.6% to 4.5% across the three final workloads. The measurements cover
synthetic projects on a shared Linux host.

### Resource lookup allocations

Build the same `scripts/benchmark_kotlin.cr` in both checkouts, copying
the candidate script into the baseline checkout first. Use
`scripts/compile_gate.sh crystal build scripts/benchmark_kotlin.cr --release --no-debug --link-flags=-Wl,--no-export-dynamic -o tmp/kotlin-bench`
and run `tmp/kotlin-bench 1000`. Warm up once and alternate seven pairs.

The `ktor_resources` row reuses an 800-resource index for 200 extractions
of four routes. This measurement preceded rounds 28 and 29. The typed
input contains no `val` and bypasses constant extraction in both versions.
Median elapsed time fell from 129.864 to 15.184 ms.
Median cumulative GC allocations fell from 117,025,328 to 1,440,048 bytes
(98.8% less), with checksum 10,600 in every run. This measures temporary
allocation traffic in the extractor. Peak process memory includes the
rest of the CLI and can change independently.
