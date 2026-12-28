# Kotlin Spring request accuracy

Each numbered round runs one example from [the request accuracy spec](../spec/unit_test/miniparser/kotlin_request_accuracy_spec.cr) independently against both builds. A failure on the baseline reproduces a bug. A pass on both builds is a control. The tables follow the spec in source order.

## Request key values

| Round | Example | `334265533` | Candidate |
| ---: | --- | --- | --- |
| 1 | Resolves an immutable key at its read | Fail | Pass |
| 2 | Follows a typed key through another local | Fail | Pass |
| 3 | Resolves a parenthesized key from a map | Fail | Pass |
| 4 | Accepts a short template referencing a file constant | Fail | Pass |
| 5 | Accepts a qualified expression in a template | Fail | Pass |
| 6 | Combines local templates with an independent suffix | Fail | Pass |
| 7 | Resolves a key on a functional cookie map | Fail | Pass |
| 8 | Rejects a partial dynamic local expression | Pass | Pass |
| 9 | Keeps the source value when an inner block shadows a local | Fail | Pass |
| 10 | Rejects the lambda argument masking a local key | Fail | Pass |
| 11 | Does not resolve a project constant through a local object | Fail | Pass |
| 12 | Does not resolve a project constant through a parameter | Fail | Pass |
| 13 | Rejects a shadowed HttpHeaders receiver | Fail | Pass |
| 14 | Does not synthesize a header from a property access | Fail | Pass |
| 15 | Resolves a fully qualified Spring header constant | Fail | Pass |
| 16 | Does not lose a nested accessor used inside a dynamic key | Pass | Pass |

## Scoped request receivers

| Round | Example | `334265533` | Candidate |
| ---: | --- | --- | --- |
| 17 | Reads unqualified servlet methods in with | Fail | Pass |
| 18 | Resolves this on a nullable run receiver | Fail | Pass |
| 19 | Keeps apply's identity and its inner reads | Fail | Pass |
| 20 | Follows an also chain | Fail | Pass |
| 21 | Follows a filtered nullable receiver | Fail | Pass |
| 22 | Does not assume let returns its receiver | Pass | Pass |
| 23 | Resolves an implicit servlet parameter map | Fail | Pass |
| 24 | Reads a nested functional header receiver | Fail | Pass |
| 25 | Uses the innermost scope and restores its parent | Fail | Pass |
| 26 | Keeps outer captures through a receiver scope | Fail | Pass |
| 27 | Recognizes a functional body read through run | Fail | Pass |
| 28 | Does not treat an unrelated member named with as a scope | Pass | Pass |
| 29 | Keeps arbitrary run blocks from supplying a request | Fail | Pass |
| 30 | Follows a map through a Kotlin fallback lambda | Fail | Pass |
| 31 | Skips a never referenced lambda value | Fail | Pass |
| 32 | Retains a locally invoked lambda value | Pass | Pass |

## Request mapping predicates

| Round | Example | `334265533` | Candidate |
| ---: | --- | --- | --- |
| 33 | Does not suppress a query predicate when a header shares the name | Fail | Pass |
| 34 | Keeps a cookie and a same-named query | Fail | Pass |
| 35 | Does not repeat an already bound header | Fail | Pass |
| 36 | Compares header names case insensitively | Fail | Pass |
| 37 | Keeps different query name case | Pass | Pass |
| 38 | Rejects interpolated fragments with an unknown value | Fail | Pass |
| 39 | Uses a complete addition for a predicate | Fail | Pass |
| 40 | Resolves constants inside a predicate value | Fail | Pass |
| 41 | Does not harvest arguments of unknown factories | Fail | Pass |
| 42 | Accepts kotlin.arrayOf and ignores comments in expressions | Fail | Pass |
| 43 | Keeps the negated identity in route conditions without sending it | Fail | Pass |
| 44 | Keeps distinct predicates on one key | Pass | Pass |
| 45 | Resolves a templated annotation name and default | Fail | Pass |

## Request input boundaries

| Round | Example | `334265533` | Candidate |
| ---: | --- | --- | --- |
| 46 | Keeps a mapping filter beside the same JSON field on POST | Fail | Pass |
| 47 | Uses the query string for filters alongside a JSON body | Fail | Pass |
| 48 | Retains ordinary POST form predicates | Pass | Pass |
| 49 | Coalesces header reads across case variants | Fail | Pass |
| 50 | Prefers the declared spelling of a repeated header | Fail | Pass |
| 51 | Preserves case-sensitive cookie reads | Pass | Pass |
| 52 | Does not infer the request behind a local parameter map | Pass | Pass |
| 53 | Ignores a locally bound function hiding an implicit request method | Pass | Pass |
| 54 | Does not bind the request to an object literal's this | Pass | Pass |
| 55 | Keeps explicit request reads in a nested object | Pass | Pass |
| 56 | Accepts a fully qualified scope function | Fail | Pass |
| 57 | Does not expand a growing expression past the size limit | Pass | Pass |

## Lambda call forms

| Round | Example | `334265533` | Candidate |
| ---: | --- | --- | --- |
| 58 | Retains outer it in the default lambda of getOrElse | Fail | Pass |
| 59 | Resolves a parenthesized run argument | Fail | Pass |
| 60 | Preserves identity for a named apply block | Fail | Pass |
| 61 | Uses the explicit parameter of a parenthesized also | Fail | Pass |
| 62 | Binds a with block inside parentheses | Fail | Pass |
| 63 | Does not bind with to another object's method | Pass | Pass |
| 64 | Handles getOrElse with two explicit arguments | Fail | Pass |
| 65 | Keeps a request key inside a non-scope argument | Pass | Pass |
| 66 | Keeps a request alias through successive scope functions | Fail | Pass |

## Reproduction

Use the same spec file for both builds. Filter by the example text with
`-e` and check that each selection runs exactly one example. The 66 rounds
include 50 baseline failures and 16 controls. They exercise overlapping
paths through the extractor, so the failure count is not a count of
independent bugs.

Export the candidate suite with `NOIR_ANALYZER_BENCHMARK_MANIFEST` set to
a fresh JSONL file and `bin/noir_spec --dry-run`. Keep fixture paths under
`fixtures/kotlin/`. Use the same manifest for both executables with
`scripts/analyzer_benchmark.py --binary BASE --candidate NEW --manifest FILE --runs 1`.
The benchmark scores extra routes only for exhaustive fixtures. It compares
input names and locations on matched routes. A wrong location therefore
counts as both an extra input and a missing input. The unit examples also
check defaults, repeated inputs and route condition identities.

## CLI accuracy

| Fixture | Matched routes | Extra inputs before → after | Missing inputs before → after |
| --- | ---: | ---: | ---: |
| 73 existing Kotlin fixtures | 443 | 0 → 0 | 0 → 0 |
| `spring_functional_scopes` | 2 | 0 → 0 | 4 → 0 |
| `spring_key_values` | 2 | 0 → 0 | 4 → 0 |
| `spring_lambda_calls` | 2 | 0 → 0 | 4 → 0 |
| `spring_request_scopes` | 2 | 1 → 0 | 6 → 0 |
| `spring_shadowed_keys` | 2 | 3 → 0 | 0 → 0 |
| `spring_wire_conditions` | 2 | 1 → 0 | 5 → 0 |
| **Total** | **455** | **5 → 0** | **23 → 0** |

Neither build missed a route or reported a scan error. Both returned zero
extra routes on the 77 exhaustive fixtures. All input improvements came
from the new examples. These counts measure the fixture expectations
only. The extractor cannot generally resolve dynamic keys, prove that a
referenced lambda runs, or disambiguate custom overloads without type
information.

## Performance checks

Both CLIs were built with Crystal 1.22.0 on Linux using `just build` with
`--no-debug --single-module`. Generate the annotated, servlet and inline
Spring projects as described in `scripts/measure_kotlin_benchmark.py`.
Use 1,000 handlers per project, pin both CLIs to one CPU, set
`GC_MARKERS=1` and run 15 pairs per project with alternating order after
warmup. Every scan checks the expected routes and inputs. The table shows
median candidate/baseline ratios and 95% percentile intervals from 10,000
bootstrap resamples of the pairs.

| Project | Wall time | CPU time | Peak RSS |
| --- | --- | --- | --- |
| Annotated | 1.056 (0.996–1.091) | 1.057 (0.993–1.072) | 1.023 (1.017–1.032) |
| Servlet | 1.014 (0.980–1.076) | 1.021 (0.979–1.067) | 1.018 (1.008–1.028) |
| Inline | 0.976 (0.923–1.019) | 0.976 (0.942–1.019) | 1.018 (1.016–1.024) |

All time intervals include parity. Paired peak RSS increased by 1.8–2.3%
on these generated workloads. The difference between the two median
peak RSS values was about 1.0–1.3 MiB per CLI process.
