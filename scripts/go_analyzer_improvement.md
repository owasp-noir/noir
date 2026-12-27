# Go analyzer improvement record

The branch started from main `b2455969bbd52ed26faa7473c685966790aabf50` and incorporated main `12bb87c08c4c4fea3b85c024c5c7bcb42fbc4540` before final validation. The Go parser baseline is unchanged between those main revisions.

The 32 rounds below review distinct request-reading behaviors and verify each regression independently. Shared parser changes address related behaviors. Preserved main fails 28 of these 32 cases; the updated implementation passes all 32.

| Round | Behavior reviewed and verified | Baseline | Updated |
|---|---|---|---|
| 1 | ignores request examples inside strings | Fail | Pass |
| 2 | does not truncate dynamic key expressions to literal prefixes | Fail | Pass |
| 3 | decodes escaped request keys as Go string bytes and code points | Fail | Pass |
| 4 | drops carriage returns from raw string keys | Fail | Pass |
| 5 | rejects headers on unrelated nested fields | Fail | Pass |
| 6 | rejects cookies on unrelated receivers | Fail | Pass |
| 7 | rejects form readers on unrelated receivers | Fail | Pass |
| 8 | ignores form map writes while keeping their read operands | Fail | Pass |
| 9 | reads directly indexed query values | Fail | Pass |
| 10 | reads raw query alias keys and ignores alias writes | Fail | Pass |
| 11 | reads parsed form membership tests | Fail | Pass |
| 12 | resolves local string constants | Fail | Pass |
| 13 | resolves local string variables at each call | Fail | Pass |
| 14 | does not rewrite constant names inside unrelated string literals | Pass | Pass |
| 15 | resolves concatenated literal and constant keys | Fail | Pass |
| 16 | does not attribute reads in an uncalled closure | Fail | Pass |
| 17 | keeps immediately invoked closure reads | Pass | Pass |
| 18 | prunes parenthesized method conditions | Fail | Pass |
| 19 | prunes reversed method comparisons | Fail | Pass |
| 20 | prunes negated method conditions | Fail | Pass |
| 21 | prunes impossible conjunctions while retaining unknown alternatives | Fail | Pass |
| 22 | stops after both branches return | Fail | Pass |
| 23 | selects the matching method switch case | Fail | Pass |
| 24 | recognizes every grouped request parameter | Fail | Pass |
| 25 | recognizes imported net/http aliases | Fail | Pass |
| 26 | tracks aliases of the incoming request | Fail | Pass |
| 27 | does not retain query provenance after reassignment | Fail | Pass |
| 28 | reads raw and concatenated package constants | Fail | Pass |
| 29 | expands fixed string arrays with raw literal keys | Fail | Pass |
| 30 | recognizes whitespace in query alias selectors | Pass | Pass |
| 31 | keeps query and header reads in nested arguments | Pass | Pass |
| 32 | does not treat an unbound helper default as a key | Fail | Pass |

The expanded accuracy corpus has 74 examples: preserved main fails 58, while the updated implementation passes all 74. The final focused suite contains 93 passing examples, including additional handler, closure, callback and allocation-growth coverage. These controlled regressions do not estimate overall real-world precision or recall.

## Implementation and review

- Read exact Go AST accessors and complete string expressions, preserving typed request provenance, lexical scopes, aliases and call-time closure captures.
- Keep unknown method/path branches conservative and exclude definite unreachable reads, map writes, quoted examples and unrelated receivers.
- Preserve selected Gin/Echo/Fiber handler fragments, returned HTTP handlers and callbacks invoked by immediately applied wrappers. Distinguish closure visits across separate helper parses.
- Reuse active file trees, index immutable bindings and local handlers, deduplicate with sets, and avoid helper-name regex work on unrelated calls. A 100/800-handler allocation-growth test guards repeated prefix scans.
- Remove HTTP/Chi line attribution that reintroduced parameters excluded by the shared parser.

## Final validation

- Focused Go regression suite: 93 examples, zero failures.
- Complete compact suite: 57411 examples; 57409 passed, with 2 local timing-limit failures and zero errors or pending examples (`NOIR_SPEC_JOBS=1 just test-compact`).
- Components rerun without compilers: 1,753 examples, zero failures, errors or pending examples; the C# timing guard passed. The remaining local Effect timing guard is recorded above.
- Actual CLI comparisons: 121 Go YAML fixtures, with tester options and multiple base paths applied; declared endpoints and their complete parameter sets match.
- Crystal fixture CLI smoke scan and `just check` pass. Existing functional expectations and timing thresholds remain unchanged; the lazy-body unit expectation now includes a valid tab-separated Go declaration.
- Local timing limits: unchanged C# DTO scaling and Effect chain extraction tests exceeded their budgets. Effect also exceeded its budget in the earlier standard-compiler binary. Neither implementation nor threshold was changed. The base main CI passed both Crystal 1.21.0 and 1.22.0: [base CI run](https://github.com/owasp-noir/noir/actions/runs/52101182164). Final PR CI must pass before merge.
- Author code review covers provenance, lexical shadows, return/callback entry points, cache boundaries and repeated-walk cost. This is not independent reviewer approval.

## Request inference microbenchmarks

Both binaries use Crystal 1.22.0 with `--release --no-debug`. Each process discards one warmup and reports the median of five samples. The table reports the median across three paired process runs with alternating order and no compiler or spec process running. Every emitted parameter is validated outside the timed region.

The input size is 1,000 generated statements. Nested and unique modes contain two request accessors per statement; query alias mode contains one. Noise contains 1,000 unrelated statements and one header read. Timing includes body parsing and inference; package indexing is outside it. Allocations are Crystal GC bytes, not peak RSS. These results do not estimate whole-project scan speed.

| Input | Main ms | Updated ms | Speedup | Main GC bytes | Updated GC bytes | Allocation reduction |
|---|---:|---:|---:|---:|---:|---:|
| nested | 207.102 | 150.764 | 1.37x | 10,307,504 | 7,494,576 | 27.3% |
| unique | 195.016 | 124.867 | 1.56x | 11,324,240 | 8,854,640 | 21.8% |
| query_alias | 219.276 | 39.762 | 5.51x | 3,275,632 | 3,246,176 | 0.9% |
| noise | 77.878 | 70.106 | 1.11x | 2,847,680 | 2,735,664 | 3.9% |

To run the updated benchmark on Linux:

```sh
scripts/compile_gate.sh crystal build scripts/go_request_benchmark.cr \
  --release --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/go_request_benchmark
./bin/go_request_benchmark 1000
```

## JSON binding follow-up

This pass starts at main `196c961367806bdc32628bf05362b9cf83836d45`. The [field selection spec](../spec/unit_test/miniparsers/go_json_fields_spec.cr) contains 44 independently checked cases and eight schema checks. Each field selection round compares the ordered output of the same example in separate baseline and updated processes. Shared fixes address related rounds.

Go 1.24.4 provided the reference. Each declaration set was compiled separately. We marshaled an initialized input to check key order, allocating the embedded pointer in round 31. We then used `json.Decoder.DisallowUnknownFields` with one key at a time and a null value to check that Go accepts expected keys and rejects extra keys.

The baseline failed 38 of 44 field selection rounds. There were 31 extra keys and 24 missed keys, counting set differences per case. Some failures concerned order or duplicates only. The updated analyzer passed all 44 and all eight schema checks. These targeted cases do not measure overall precision or recall.

| Round | Field selection behavior | Main | Updated |
|---|---|---|---|
| 1 | uses the first occurrence of a tag | Fail | Pass |
| 2 | stops at a malformed key | Fail | Pass |
| 3 | reads adjacent key pairs | Fail | Pass |
| 4 | ignores a tag after a tab separator | Pass | Pass |
| 5 | unquotes interpreted struct tags | Fail | Pass |
| 6 | decodes a hex escape | Fail | Pass |
| 7 | decodes an octal escape | Fail | Pass |
| 8 | decodes a Unicode escape | Fail | Pass |
| 9 | decodes a multibyte sequence | Fail | Pass |
| 10 | splits options after decoding | Fail | Pass |
| 11 | treats a dash with options as a literal key | Fail | Pass |
| 12 | omits an escaped dash | Fail | Pass |
| 13 | rejects a quoted name | Fail | Pass |
| 14 | rejects a backslash in the wire name | Fail | Pass |
| 15 | rejects an invalid escape | Fail | Pass |
| 16 | rejects a control character | Fail | Pass |
| 17 | rejects an unsupported symbol | Fail | Pass |
| 18 | keeps punctuation and spaces | Pass | Pass |
| 19 | preserves a space key | Fail | Pass |
| 20 | drops two equally tagged siblings | Fail | Pass |
| 21 | drops a grouped tag collision | Fail | Pass |
| 22 | excludes ambiguous promoted fields | Fail | Pass |
| 23 | keeps the shallower field in position | Fail | Pass |
| 24 | prefers a named tag at equal depth | Fail | Pass |
| 25 | does not count options as a named tag | Fail | Pass |
| 26 | does not revive a deeper candidate after a tie | Fail | Pass |
| 27 | tracks repeated promotion along both arms of a diamond | Fail | Pass |
| 28 | promotes anonymous fields with invalid names | Fail | Pass |
| 29 | retains a named private embedded struct | Fail | Pass |
| 30 | stops promotion through a self pointer | Fail | Pass |
| 31 | stops mutual embedding | Fail | Pass |
| 32 | keeps case distinct | Pass | Pass |
| 33 | follows an alias to a struct pointer | Fail | Pass |
| 34 | follows a parenthesized type | Fail | Pass |
| 35 | accepts a Unicode type name | Fail | Pass |
| 36 | excludes private tagged fields | Pass | Pass |
| 37 | distinguishes decimal digits from superscripts | Fail | Pass |
| 38 | rejects an out of range octal byte | Fail | Pass |
| 39 | rejects an escaped surrogate | Fail | Pass |
| 40 | ignores escaped quotes in an earlier key | Pass | Pass |
| 41 | keeps an ignored first duplicate | Fail | Pass |
| 42 | ignores an invalid tag after a valid one | Pass | Pass |
| 43 | considers a named tag after an untagged tie | Fail | Pass |
| 44 | keeps nested promotion under a repeated parent | Fail | Pass |

### Binding cost

[The benchmark](go_binding_benchmark.cr) binds 500 destinations with 32 tagged string fields each. Each timed sample creates a fresh index, including lazy Go parsing and schema generation. Validation checks every key, location and schema after the timer stops. The shared case reuses one type, the distinct case declares 500 types, and the embedded case promotes fields through two levels.

Both binaries use Crystal 1.22.0 on Linux with `--release --no-debug`. Each process discards one warmup and takes the median of five samples. The table uses the median of three paired runs with alternating order. These timings cover binding only. Crystal GC allocation totals measure allocation volume and do not establish peak memory usage.

| Input | Main ms | Updated ms | Speedup | Main GC bytes | Updated GC bytes | Allocation reduction |
|---|---:|---:|---:|---:|---:|---:|
| shared | 95.749 | 36.003 | 2.66x | 25,089,792 | 10,614,528 | 57.7% |
| distinct | 353.344 | 259.430 | 1.36x | 34,985,664 | 19,344,288 | 44.7% |
| embedded | 85.525 | 33.521 | 2.55x | 28,050,192 | 10,722,336 | 61.8% |

Run the same benchmark source against each revision from the repository root.

```sh
scripts/compile_gate.sh crystal build scripts/go_binding_benchmark.cr \
  --release --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/go_binding_benchmark
./bin/go_binding_benchmark 500
```

### Review and validation

- The author review covered duplicate tags, selection before schema expansion, recursive pointers, promoted fields reached along multiple paths, and independent handling of JSON and form inputs. The field walker bounds the active embedding path at 32. Custom JSON unmarshaling methods and application-specific validation remain outside these checks.
- The CLI matched the endpoint counts and parameter sets in all 122 Go YAML testers. The new HTTP fixture also compiled with Go 1.24.4. The Crystal fixture smoke scan and `just check` passed.
- The local compact suite passed 58,053 of 58,054 examples. The unchanged TypeScript Effect timing test took 4.54 seconds against a three-second limit. Isolated runs took 4.87 seconds with the earlier local suite binary and 3.75 seconds with the updated one. The route count was correct. No timing thresholds were changed.
