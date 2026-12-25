# Kotlin analyzer follow-up

The baseline is `0bb01578f`, the first main commit after #4671. The
comparison uses the same fixtures and expectations for both binaries. Counts
below describe these static examples, not all Kotlin applications.

## Review and regression rounds

| Round | Investigation | Result |
| --- | --- | --- |
| 01 | Rebuild the current main CLI and isolate a source snapshot | Both comparison binaries use the same Crystal toolchain and build options. |
| 02 | Reproduce the initial cases against unchanged source | 13 of the first 15 tests failed. The final 23 regressions reproduced 19 failures against main. All 272 focused tests passed on the candidate. |
| 03 | Inspect http4k raw strings and quoted paths | Reuse the Kotlin literal reader instead of stopping at the first quote. |
| 04 | Test dynamic http4k initializers | Runtime calls and transformed prefixes do not provide a static path. |
| 05 | Check nested object ownership | The shared extractor restores the outer object and resolves nested constant references. The duplicate http4k cache and collector were removed. |
| 06 | Continue initializers after assignment | A literal on the next line is read after intervening comments. |
| 07 | Continue additions across lines | Read complete additions and leave the next semicolon-separated declaration intact. |
| 08 | Preserve raw multiline content | Newlines and comment-like text remain literal. Declarations inside documentation do not become constants. |
| 09 | Check continuation boundaries | Look ahead for chained transformations. Limit continued expressions to 64 following lines and 16 KiB. A later valid declaration remains visible. |
| 10 | Distinguish escaped dollars from interpolation | Carry the Kotlin literal dollar spelling through repeated expansion, including Unicode escapes. Paired backslashes still permit a real interpolation. |
| 11 | Check inline dollar expressions | Ktor, http4k and Spring render a dollar character instead of inventing a path parameter. |
| 12 | Inspect template boundaries and memory limits | A short reference ends at the closing quote. Expansion checks UTF-8 bytes before allocating the result. |
| 13 | Inspect Ktor assignment syntax | Rebind a simple local after its right-hand side. A property write does not change the local of the same name. |
| 14 | Check stale and conditional assignments | Unrelated values clear request aliases. Branch-local changes do not replace the enclosing binding. |
| 15 | Check lambda shadowing | Explicit nested lambda parameters, including destructuring, hide outer inputs inside the lambda. An explicit parameter named `call` can hide the receiver. |
| 16 | Follow request receivers | Recognize forwarded calls, requests, grouped collections and comments between members. |
| 17 | Check the key argument | Do not emit runtime templates or unrelated fallback strings as request keys. Named literal keys still work. |
| 18 | Review http4k reads and writes | Exclude setter overloads and deduplicate repeated reads of the same location. |
| 19 | Profile handler traversal | Combine body detection and type extraction. Retain inferred receive, typed receive, text and form behavior without a second tree walk. |
| 20 | Profile Kotlin source masks | Return unmodified sources when safe, copy code spans and blank comments in chunks while preserving character offsets. Test division, Unicode and an unterminated final line. |
| 21 | Compare complete scans | Exercise shared constants and request bindings in separate http4k and Ktor fixtures, then compare the Kotlin/JVM corpus. |
| 22 | Review and validate the integration | Verify focused tests, full suites, formatting, lint and CLI output. CI results are recorded on the pull request. |

## Accuracy on the fixture corpus

Export the current test manifest with `NOIR_ANALYZER_BENCHMARK_MANIFEST` and
`bin/noir_spec --dry-run`. Select records whose fixture path contains
`kotlin`, and run `scripts/analyzer_benchmark.py` with that manifest,
`--binary` and `--candidate` against the same checkout. The 56 records
cover ten analyzers. Only 54 specify exhaustive route counts. Parameter
differences are measured on routes shared with the expectations.

| Metric | Main | Candidate |
| --- | ---: | ---: |
| Expected routes matched | 407 | 411 |
| Extra routes on exhaustive cases | 2 | 0 |
| Missing routes | 4 | 0 |
| Extra parameters | 4 | 0 |
| Missing parameters | 4 | 0 |
| Scan errors | 0 | 0 |

All changes are in the two new regression fixtures. In http4k, the analyzer
drops two dynamic prefixes, recovers three paths and stops reporting a header
write on `/health`. In Ktor, it recovers a literal-dollar path and reads three
inputs through a request alias. It also keeps the form key on `/change` out
of the query string and drops two unrelated inputs. The other 54 records
are unchanged. The timings from this accuracy run are excluded below.

## Measurement method

Linux x86_64 with a four-core CPU quota, Crystal 1.22.0. For CLI measurements
use identical `just build` binaries, an empty configuration, concurrency 1,
JSON output, no logs, colors or spinner. Warm up each binary once and alternate
the order in seven pairs. Measure wall time around each subprocess and Linux
child peak RSS in a fresh worker. The helper benchmark uses release builds
and reports deltas in `GC.stats.total_bytes`. To build the baseline helper,
copy the updated benchmark script into a checkout of the baseline.

```sh
python3 scripts/generate_kotlin_benchmark.py tmp/models --models 4000 --fields 50
python3 scripts/generate_kotlin_benchmark.py tmp/handlers --models 1 --handlers 2000
scripts/compile_gate.sh crystal build scripts/benchmark_kotlin.cr --release --no-debug --link-flags=-Wl,--no-export-dynamic -o tmp/kotlin-bench
tmp/kotlin-bench 1000
tmp/kotlin-bench 5000
```

The model scan checks both routes and 50 JSON field names and types. The
handler scan also checks 2,000 item routes and all 6,000 query, header and
cookie inputs. The helper parses 20 handlers 50 times per 1,000 iterations. Synthetic
timings depend on the workload and build flags.

## Paired measurements

| CLI workload | Main median time | Candidate median time | Main peak RSS median | Candidate peak RSS median |
| --- | ---: | ---: | ---: | ---: |
| 4,000 models | 3,165.276 ms | 2,952.721 ms (−6.7%) | 80,004 KiB | 79,656 KiB (−0.4%) |
| 2,000 handlers | 1,577.546 ms | 1,360.072 ms (−13.8%) | 60,384 KiB | 60,700 KiB (+0.5%) |

The candidate was faster in five of seven pairs for each project. The timing
ranges overlapped, especially on the handler project (1,311–1,889 ms for
main and 1,103–2,408 ms for the candidate). Neither project showed a clear
reduction in peak RSS.

| Iterations | Release helper | Main ms | Candidate ms | Main allocated bytes | Candidate allocated bytes |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1,000 | empty index | 0.141 | 0.136 | 192,064 | 192,064 |
| 1,000 | conflicting imports | 43.260 | 47.960 | 15,102,144 | 15,103,792 |
| 1,000 | source roles | 1.980 | 1.540 | 297,712 | 299,184 |
| 1,000 | route marker lookalikes | 18.910 | 18.242 | 96 | 96 |
| 1,000 | model mask | 16.157 | 10.304 | 2,498,976 | 2,495,600 |
| 1,000 | ktor handlers | 118.794 | 97.772 | 26,053,696 | 10,945,760 |
| 5,000 | empty index | 2.129 | 3.602 | 957,888 | 957,952 |
| 5,000 | conflicting imports | 276.266 | 213.996 | 75,521,456 | 75,521,200 |
| 5,000 | source roles | 12.418 | 10.335 | 1,523,072 | 1,521,344 |
| 5,000 | route marker lookalikes | 118.583 | 127.113 | 576 | 624 |
| 5,000 | model mask | 85.818 | 72.527 | 12,481,504 | 12,481,552 |
| 5,000 | ktor handlers | 785.802 | 656.592 | 130,056,176 | 54,539,104 |

All checksums matched. Ktor handler allocations fell 58.0% in the first
series and 58.1% in the longer series. The 5,000-iteration series checked
whether the initial slowdown in conflicting imports persisted. Its direction
reversed. Empty-index and marker timings also changed direction, so these
measurements do not establish a consistent speed change for those helpers.

## Limits

The constant reader handles continuations after `=`, trailing `+` and open
raw literals. It does not execute Kotlin functions. Request binding follows
local syntax and explicit lambda parameters. It does not merge all possible
control-flow paths or infer every implicit receiver. The http4k overload
checks use call shape and arity, without Kotlin type information.
