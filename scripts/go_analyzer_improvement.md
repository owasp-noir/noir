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

## Route expressions and scan cost

The benchmark compares main `d32826d93c6ec56e85d8c4dc56a3c3ee53ec16fc` with the Go changes on that revision. During review the branch was rebased onto `bce2cc8e34b81f8b72680fa48145731f33a324e5` and reused the shared grammar table helper introduced upstream. The [route expression spec](../spec/unit_test/miniparser/go_route_expressions_spec.cr) runs each of the following 54 cases in isolation against the same method and path expectations on both builds. Several cases exercise the same parser change. The baseline passed 9 of 54, with 21 extra and 38 missed method/path pairs. The update passed 54 of 54. Each set difference is counted per case, so one incorrect path may contribute to both counts. These targeted checks do not estimate precision or recall on arbitrary Go projects.

Go 1.24.4 independently evaluated the 22 positive standard library expressions in rounds 1–32. All agreed with the expected strings. Additional tests cover imports, shadowing, unresolved segments, comments, mounted apps, Chi and net/http. A [Gin fixture](../spec/functional_test/fixtures/go/gin_route_expressions/) combines package constants, aliased handlers, nested groups and parameter reads.

| Round | Behavior | Baseline extra | Baseline missed | Updated |
|---|---|---:|---:|---|
| 1 | cleans dot segments | 0 | 1 | Pass |
| 2 | keeps root when cleaning excess parents | 0 | 1 | Pass |
| 3 | joins static segments | 0 | 0 | Pass |
| 4 | requires every path segment | 0 | 0 | Pass |
| 5 | trims a prefix once | 0 | 1 | Pass |
| 6 | trims a suffix once | 0 | 1 | Pass |
| 7 | leaves a nonmatching suffix intact | 0 | 1 | Pass |
| 8 | trims whitespace around a route | 0 | 1 | Pass |
| 9 | lowercases a static segment | 0 | 1 | Pass |
| 10 | uppercases a static segment | 0 | 1 | Pass |
| 11 | joins a literal string slice | 0 | 1 | Pass |
| 12 | joins static references | 0 | 1 | Pass |
| 13 | retains empty join elements | 0 | 1 | Pass |
| 14 | rejects a dynamic join element | 0 | 0 | Pass |
| 15 | rejects indexed slice elements | 0 | 0 | Pass |
| 16 | combines strings with Sprint | 0 | 1 | Pass |
| 17 | rejects partial Sprint arguments | 0 | 0 | Pass |
| 18 | reads an indexed format | 0 | 1 | Pass |
| 19 | continues after an explicit index | 0 | 1 | Pass |
| 20 | allows reuse of indexed arguments | 0 | 1 | Pass |
| 21 | rejects an extra unindexed argument | 1 | 0 | Pass |
| 22 | rejects missing format arguments | 0 | 0 | Pass |
| 23 | rejects index zero | 0 | 0 | Pass |
| 24 | keeps escaped percent literals | 0 | 0 | Pass |
| 25 | formats a zero padded version | 1 | 1 | Pass |
| 26 | reads a hexadecimal integer | 1 | 1 | Pass |
| 27 | reads an octal integer | 1 | 1 | Pass |
| 28 | removes integer separators | 1 | 1 | Pass |
| 29 | formats hexadecimal digits | 1 | 1 | Pass |
| 30 | does not format a string as a decimal | 1 | 0 | Pass |
| 31 | does not format an integer as a string | 1 | 0 | Pass |
| 32 | bounds format padding | 1 | 0 | Pass |
| 33 | keeps a static method path | 0 | 1 | Pass |
| 34 | combines a path constant in Handle | 0 | 1 | Pass |
| 35 | reads a grouped Add path | 0 | 1 | Pass |
| 36 | expands Match on a path variable | 0 | 2 | Pass |
| 37 | reads a package path in Match | 0 | 1 | Pass |
| 38 | resolves multiple verbs on a composed path | 0 | 2 | Pass |
| 39 | rejects late path literals in Handle | 1 | 0 | Pass |
| 40 | rejects late path literals in Match | 1 | 0 | Pass |
| 41 | rejects a method registration without a handler | 1 | 0 | Pass |
| 42 | rejects a method list without a handler | 1 | 0 | Pass |
| 43 | keeps a group assigned from a chain | 1 | 1 | Pass |
| 44 | stacks a chain onto a bound group | 1 | 1 | Pass |
| 45 | keeps a middleware link in a group assignment | 1 | 1 | Pass |
| 46 | unwraps a group initializer | 1 | 1 | Pass |
| 47 | unwraps a parenthesized route receiver | 0 | 1 | Pass |
| 48 | retains a parenthesized group chain | 0 | 1 | Pass |
| 49 | keeps a comment before a group call | 0 | 0 | Pass |
| 50 | keeps a readable empty inline group | 0 | 1 | Pass |
| 51 | does not promote a middleware literal to a group prefix | 1 | 1 | Pass |
| 52 | does not use a comparison as a path | 1 | 0 | Pass |
| 53 | resolves a format inside a group | 1 | 1 | Pass |
| 54 | resolves a joined path inside a group | 1 | 1 | Pass |

### Framework examples

Only Go source and module files were retained from the following snapshots, excluding vendor directories. No example application was started. In the five directories below we checked the method and path of each explicitly registered endpoint against the source, preserving trailing slashes.

| Source | Revision | Sample | Routes |
|---|---|---|---:|
| gin-gonic/examples | `5d3f65bee2bb00548a0f9f3b06bc0384fc6d3d0a` | `group-routes` | 5 |
| go-chi/chi | `3a33ba578e0dd93444e0ff386cc26e665d92e31e` | `_examples/router-walk`, `_examples/versions` | 10 |
| labstack/echox | `dd871fab1241127d4294bc386bff598fde310fdb` | `cookbook/crud` | 5 |
| gofiber/recipes | `5ea59c270ad1448e169dbbd211d2fcdb371e54b5` | `dynamic-routing` | 6 |

Both binaries returned exactly these 26 routes. Full scans of all four snapshots (570 files, with Chi limited to `_examples`) returned the same 463 endpoints, comparing method, URL and sorted parameter names and types. The remaining endpoints were compared for stability without independent labels.

### End-to-end measurements

Linux, Crystal 1.22.0, `just build-compact` on both revisions. Copy each executable to a fresh path. Run `scan <roots...> -f json --no-log` in separate processes, with JSON written to a temporary file. Discard one warmup per executable and alternate order across five pairs. Report medians of wall time through process exit and Linux `wait4` maximum RSS. No concurrent builds ran during these measurements.

| Workload | Baseline seconds | Updated seconds | Baseline peak KiB | Updated peak KiB |
|---|---:|---:|---:|---:|
| Four example roots | 14.429 | 12.212 | 106800 | 111076 |
| Generated Gin package | 6.750 | 5.874 | 67796 | 69568 |

The generated package has one file registering 200 literal GET routes and 200 separate handler files. Each handler reads a query parameter and makes 80 unrelated context writes. Both builds returned the same 200 endpoints and parameters.

Median elapsed time fell by 15.4% and 13.0% respectively. Peak RSS **increased** by 4.0% and 2.6%. In the first trial, comparing a copied baseline with the original build output, the increases were about 12 MiB. Sampling Linux `RssFile` and `RssAnon` on the generated input showed that copying the same updated executable changed file-backed RSS by about 12 MiB with little change to anonymous RSS. The table uses copies for both executables. Wall time varied across runs on this host. These results do not establish a universal speedup or a peak memory saving.

### Parser allocations

Call `Noir::TreeSitterGoRouteExtractor.extract_routes(source)` on a single function with the indicated statements, replacing `N` by a unique index. Build the source before measuring. With Crystal 1.22.0 and `--no-debug`, collect garbage before each call and take the delta in `GC.stats.total_bytes` through the call. Discard a warmup and take the median of five calls. Both versions returned one route per registration and none for unrelated calls.

| Repeated Go statements | Count | Baseline allocated bytes | Updated allocated bytes |
|---|---:|---:|---:|
| `r.GET("/itemN", handler)` | 100 | 428400 | 247568 |
| `r.GET("/itemN", handler)` | 1000 | 3983408 | 2190112 |
| `ctx.Set("keyN", val)` | 100 | 120416 | 13248 |
| `ctx.Set("keyN", val)` | 1000 | 1171376 | 114992 |
| `gN := r.Group("/vN")` followed by `gN.GET("/items", handler)` | 100 | 781824 | 458320 |
| Same group and route | 1000 | 7345760 | 4126992 |

The parser skips passes when no corresponding binding or registration is possible, reuses grammar symbol names and reads fully resolved paths once. The allocation measurements cover the Crystal heap during parsing. Native allocations, retained memory and other scan stages can affect peak RSS independently.

## Peak memory during Go scans

Compared with main `b50d2f83c90f6088ad1ae6b46e6c779915983edc`, named handlers now keep one span per declaration. An unreferenced body still prevents inline attribution but no longer retains a list of lines. External bodies are split into lines when visited. The resolver shares the struct index's package membership and skips building a helper graph when the sources contain no binding operations. Module checks reuse the existing path boundary test.

### Reproducing the measurements

Build both executables with `just build-compact` using the same Crystal version (here 1.22.0 on Linux). Save the baseline executable before rebuilding. Use the four source trees described under [Framework examples](#framework-examples) or omit `--examples` to run just the generated inputs.

```sh
for pairs in 6 6 12
do
  python3 scripts/go_scan_memory.py bin/baseline bin/noir --pairs "$pairs" \
    --examples "$CHI_EXAMPLES" "$GIN_EXAMPLES" "$ECHOX" "$FIBER_RECIPES"
done
```

Each invocation copies both binaries, discards one warmup per build and input, then alternates the order of fresh CLI processes. The table pools the raw samples from all three invocations (24 pairs per input, 120 pairs total). Each cell gives the baseline and updated medians. Linux `wait4` reports the peak resident set. Anonymous RSS is the highest `RssAnon` observed at roughly 10 ms intervals and can miss short peaks. Wall time includes process startup and exit polling. CPU time sums user and system time and was recorded only for the final 12 pairs per input.

| Input | Endpoints | Peak RSS (KiB) | Sampled anonymous RSS (KiB) | Wall (ms) | CPU (ms) |
|---|---:|---:|---:|---:|---:|
| Four example roots | 463 | 107484 → 106464 | 52250 → 51278 | 3959.5 → 3974 | 5034.5 → 4666.5 |
| 200 sibling handler files | 200 | 69512 → 66662 | 28956 → 26544 | 1637.5 → 1519 | 1731.5 → 1647.5 |
| 8 of 160 local handlers registered | 8 | 93262 → 89958 | 52346 → 49520 | 1789 → 1686 | 1815.5 → 1878.5 |
| 32 additional packages without binding | 1 | 64704 → 64354 | 24194 → 24274 | 1291 → 1014.5 | 1371 → 1082.5 |
| 100 grouped routes | 100 | 74434 → 74194 | 32158 → 32156 | 988 → 941 | 1044 → 948.5 |

Peak RSS fell in 22 of 24 sibling pairs and all 24 local pairs, with median reductions of 4.1% and 3.5%. The other three median reductions were below 1%. The public examples took 0.4% longer overall and their wall time changed direction between batches. Local handlers used 3.5% more median CPU time in the final batch. The additional packages increased sampled anonymous RSS by 80 KiB. Small differences can vary across hosts and runs.

Every scan matched on method, URL and sorted parameter names and types. Generated inputs also matched independently constructed expectations. Agreement with the baseline on public examples measures stability only.

## Decoded JSON map keys in net/http handlers

The [50 parser cases](../spec/unit_test/miniparser/go_json_map_reads_spec.cr) compare concrete top-level JSON key sets against manually specified expectations. Run the same spec on main `3342655339a06b1169259fc7d221ffe805929c0c` and the updated parser. A false positive is an extra key in one case. A false negative is a missing key. The unresolved body marker represents unknown keys and is checked separately in the [CLI fixture](../spec/functional_test/testers/go/http_json_map_reads_spec.yml).

| Cases in spec order | Focus | Baseline cases passed | Extra keys | Missing keys | Updated cases passed |
|---|---|---:|---:|---:|---:|
| 1–7 | Parallel assignments, aliases and shadowing | 0/7 | 3 | 4 | 7/7 |
| 8–14 | Index operands, writes and nested objects | 1/7 | 0 | 6 | 7/7 |
| 15–20 | Method branches, returns and callbacks | 1/6 | 4 | 1 | 6/6 |
| 21–27 | Go literals and string bindings | 1/7 | 0 | 7 | 7/7 |
| 28–30 | Helper arguments and return values | 0/3 | 0 | 3 | 3/3 |
| 31–36 | Batch rows and unrelated data | 3/6 | 1 | 2 | 6/6 |
| 37–50 | Initializer scope, mutation and helper boundaries | 8/14 | 1 | 5 | 14/14 |

The baseline passed 14 of 50 cases, with 9 extra and 28 missing keys. The updated parser passed all 50 with no extra or missing keys. This targeted regression set does not estimate error rates on unrelated Go projects.

The map reader follows the same reachable syntax nodes as other request reads. It evaluates the right-hand side of an assignment before replacing any bindings, distinguishes an object from a batch, and resolves keys at their use site. It keeps nested fields under the root key. Dynamic names, arbitrary runtime control flow and helper results beyond the first return position remain outside this inference.

## Gin and Echo request receivers

Compared the [first 64 receiver cases](../spec/unit_test/miniparser/go_context_aliases_spec.cr) with main `2a29c626649bd14eebe4ff896c30b268cdba4c5b`. For the baseline, the test harness calls the original `GoContextReads.apply` entry point for accessors. Both revisions use `binding_params` for binders. The inputs and expected parameter sets are the same. Each extra or missing (name, type) pair counts once per case.

| Cases in spec order | Behavior | Baseline passed | Extra pairs | Missing pairs | Updated passed |
|---|---|---:|---:|---:|---:|
| 1–14 | Receiver types, imports and embedded contexts | 4/14 | 11 | 1 | 14/14 |
| 15–27 | Query, header and form aliases | 1/13 | 0 | 13 | 13/13 |
| 28–35 | Reassignment and shadowing | 0/8 | 5 | 6 | 8/8 |
| 36–48 | Key expressions and method values | 2/13 | 0 | 13 | 13/13 |
| 49–64 | Binding targets and integration guards | 4/16 | 4 | 8 | 16/16 |

The baseline passed 11 cases with 20 extra and 41 missing pairs. All 64 cases passed after the change. The cases deliberately exercise known ambiguities and cannot estimate the overall error rate on Go projects.

The adapters follow the handler's own imports, local bindings and selector chains. A stored method captures its receiver when selected. Both frameworks have CLI fixtures covering an inline handler, a named handler in a sibling file and an unrelated store with a matching method name. Signature-free snippets such as synthetic middleware reads still use the literal scanner. Runtime dispatch and arbitrary context factories can remain unresolved.

Four additional tests exercise the literal-call shortcut, including a fallback after an unrelated receiver and multiline raw strings. They are excluded from the comparison above.

### Cost of receiver checks

Run [the Linux comparison script](go_scan_memory.py) twice with `--pairs 12` and no example roots. Both builds used `just build-compact` with Crystal 1.22.0. The table pools the two runs of the final code (24 pairs per input). The generated endpoints and parameters matched in every pair.

| Generated input | Baseline wall (ms) | Updated wall (ms) | Baseline peak RSS (KiB) | Updated peak RSS (KiB) |
|---|---:|---:|---:|---:|
| 200 sibling handlers | 1206.5 | 1242 | 66196 | 68908 |
| Local handlers | 1143.5 | 1209 | 89528 | 89836 |
| Additional packages | 684 | 688.5 | 63802 | 64318 |
| Grouped routes | 708 | 627 | 73760 | 74006 |

The first implementation parsed every typed body again when no live tree was available. On sibling handlers the initial median wall time increased by 21.6% over eight pairs. Validating simple literal calls without a second parse reduced that gap to 2.9% in the final comparison. Peak RSS still rose 4.1% on this input. The other peak changes were below 1%. Wall time varied across runs. These inputs exercise unchanged outputs and do not measure the cost of every alias pattern.

## Fiber inputs and method-specific framework reads

Compare a CLI built from `1db8eff3d022094e6816efa794d105af1feef854` with the updated CLI on the same directories. Both used `just build-compact` with Crystal 1.22.0. Each row in a linked YAML tester defines one comparison. Match the method and URL first, then count extra and missing (name, type) pairs on that endpoint. A key used by two methods counts separately for each.

| Cases in tester order | Endpoints | Expected pairs | Baseline extra | Baseline missing | Updated extra | Updated missing |
|---|---:|---:|---:|---:|---:|---:|
| 1–13 [Gin](../spec/functional_test/testers/go/gin_method_inputs_spec.yml) | 13 | 18 | 13 | 0 | 0 | 0 |
| 14–26 [Echo](../spec/functional_test/testers/go/echo_method_inputs_spec.yml) | 13 | 18 | 12 | 0 | 0 | 0 |
| 27–44 [Fiber](../spec/functional_test/testers/go/fiber_request_reads_spec.yml) | 18 | 26 | 15 | 14 | 0 | 0 |
| Total | 44 | 62 | 40 | 14 | 0 | 0 |

The cases cover early returns, switches, short-circuit expressions, aliases, method overrides and conditional binding. The Fiber cases also exercise stored methods, collection reads, multiline parsers and misleading selectors in strings or on other receivers. These targeted cases cannot estimate project-wide error rates. Unknown methods and explicit overrides keep both branches possible. Dynamic keys and runtime dispatch can still be unresolved.

The 86 existing Go fixture directories importing these frameworks produced the same 629 method, path and parameter records in both scans.

### Cost on unchanged outputs

Use [the Linux comparison script](go_scan_memory.py) with eight alternating pairs and an extra Fiber input. The Fiber input registers 200 GET routes in one file with one named handler per sibling file. Each handler calls `c.Query("page")`, `c.Get("X-Trace")` and `c.Cookies("session")` and returns nil. Every pair produced identical endpoint and parameter lists.

| Input | Pairs | Baseline wall (ms) | Updated wall (ms) | Baseline peak RSS (KiB) | Updated peak RSS (KiB) |
|---|---:|---:|---:|---:|---:|
| Fiber siblings | 28 | 856 | 851.5 | 66388 | 67198 |
| Gin siblings | 8 | 1380 | 1462.5 | 69764 | 70526 |
| Gin local | 8 | 1857 | 1687 | 90912 | 90996 |
| Gin packages | 8 | 831 | 686 | 64968 | 65594 |
| Gin grouped | 8 | 776 | 809.5 | 74900 | 75208 |

The table reports medians. The first eight Fiber pairs took 689 and 796 ms. A repeat with 20 more pairs took 872.5 and 868 ms. The table pools both runs. Timing varied substantially and peak RSS rose by 1.2% on Fiber. The comparison does not establish a general speedup.

## Switch execution and keys read in loops

Build both CLIs with `just build-compact` on Crystal 1.22.0. Compare main `82a4722d7716766af49bf33b37bf4b4283a8f51a` with the Go changes on that same base. Each comparison below uses one method and URL in the linked tester. Count each extra or missing (name, type) pair once per endpoint.

| Cases in tester order | Endpoints | Expected pairs | Baseline extra | Baseline missing | Updated extra | Updated missing |
|---|---:|---:|---:|---:|---:|---:|
| 1–14 [Gin](../spec/functional_test/testers/go/gin_key_flow_spec.yml) | 14 | 19 | 13 | 6 | 0 | 0 |
| 15–26 [Echo](../spec/functional_test/testers/go/echo_key_flow_spec.yml) | 12 | 20 | 9 | 8 | 0 | 0 |
| 27–38 [Fiber](../spec/functional_test/testers/go/fiber_key_flow_spec.yml) | 12 | 21 | 9 | 8 | 0 | 0 |
| Total | 38 | 60 | 31 | 22 | 0 | 0 |

The examples cover predicate variables, switches without a tag, case evaluation order, default placement, fallthrough, conditional breaks and reads from string arrays and slices. In particular, the GET and POST routes for `/detail` guard against discarding a reachable read after a conditional break. Uncertain conditions keep possible branches open. The loop reader can resolve individual literal elements and local aliases. It does not infer arbitrary runtime lists or every combination of nested loops. These targeted examples do not estimate error rates across Go projects.

The existing 89 Gin, Echo and Fiber fixture directories retained all 673 method, URL and parameter records. The Go YAML comparison matched 943 expected endpoints across 130 testers, including the three new fixtures.

### Runtime and allocation checks

Use 100 sibling Gin handler files with GET and POST registrations per handler. Each handler switches on `c.Request.Method`, reads query `page` for GET and form `title` for POST, and reads query `fallback` in the default case. Compare the same 200 expected routes with [the Linux measurement helper](go_scan_memory.py) in alternating order after warmup.

| Scope | Pairs | Baseline median | Updated median |
|---|---:|---:|---:|
| CLI wall time | 40 | 740 ms | 773.5 ms |
| CLI peak RSS | 40 | 66396 KiB | 66934 KiB |
| Parser wall time | 12 | 707.7 ms | 502.0 ms |
| Parser allocated bytes | 12 | 41440984 | 26171208 |

The parser measurement calls `apply_context_reads` 3,000 times on one handler and both endpoints with the same resolver. Each iteration checks both names and clears both parameter lists. After ten warmups and a collection, measure elapsed time and the change in `GC.stats.total_bytes`. This counts cumulative allocations, distinct from process peak RSS.

Reusing Go node names and indexing field writes with local declarations reduced parser allocations by 37%. The CLI was faster in 19 of 40 pairs. The median paired difference was +10 ms, with the middle half spanning approximately −136 to +138 ms. Across the two sets of CLI runs the medians increased by 4.5% for wall time and 0.8% for peak RSS. The isolated improvement did not establish an end-to-end speedup.

## Multipart inputs in framework examples

Use the four revisions under [Framework examples](#framework-examples) above.
Extract `.go`, `go.mod` and `go.sum` files outside vendor directories, retaining
only `_examples` for Chi. From the Noir checkout run

```sh
python3 scripts/check_go_examples.py bin/noir \
  --gin "$ROOT/examples" --echo "$ROOT/echox" \
  --fiber "$ROOT/recipes" --chi "$ROOT/chi"
```

The script scans each application separately. The labels cover explicit
registrations and input names and types read by handlers and middleware.
An unmatched method and URL counts as a route error. Input errors are
counted only on matched routes. This sample deliberately includes upload
examples and does not estimate the error rate across all Go projects.

| Framework | Applications | Routes | Inputs | Missing before | Missing after |
|---|---:|---:|---:|---:|---:|
| Gin | 11 | 25 | 22 | 1 | 0 |
| Echo | 4 | 9 | 15 | 1 | 0 |
| Fiber | 7 | 10 | 13 | 2 | 0 |
| Chi | 3 | 11 | 10 | 0 | 0 |

Both versions matched all 55 routes and returned no extra inputs. The
four missing keys were `files` on Gin and Echo and `documents` on two Fiber
handlers. Scanning the four full roots together yielded 424 endpoints.
Only those four parameter lists changed. The other endpoints in this
combined scan were checked for stability without independent labels.

### Multipart regression rounds

Each round scanned a separate application with one POST route. The cases
use a named handler for odd rounds and an inline handler for even rounds.
Gin, Echo and Fiber read the result of `c.MultipartForm()`. Chi reads
`r.MultipartForm` on a standard HTTP request.

| Gin | Echo | Fiber | Chi | Expected behavior | Before | After |
|---:|---:|---:|---:|---|---|---|
| 1 | 9 | 17 | 25 | Read a file key | Fail | Pass |
| 2 | 10 | 18 | 26 | Read the first text value as a form input | Fail | Pass |
| 3 | 11 | 19 | 27 | Range over files and ignore file headers | Fail | Pass |
| 4 | 12 | 20 | 28 | Resolve an aliased map and local key | Fail | Pass |
| 5 | 13 | 21 | 29 | Ignore a write to the value map | Pass | Pass |
| 6 | 14 | 22 | 30 | Keep the read before a nested declaration shadows the form | Fail | Pass |
| 7 | 15 | 23 | 31 | Stop following a reassigned form | Fail | Pass |
| 8 | 16 | 24 | 32 | Skip a key supplied by the environment | Pass | Pass |

All 32 rounds matched after the change. The existing 235 Go fixture
directories retained their 1,825 method, URL and parameter records.
The YAML comparison matched 945 endpoints across 131 testers, including
the new multipart fixture.

### CLI measurements

Both executables used Linux, Crystal 1.22 and `just build-compact` on
`a9341a529`, one with this patch. On an empty scan, 84 of 110 CPU samples
included regex construction and 18 included built-in detector rule
initialization. These groups overlap. The patch defers rule patterns until
a predicate runs and skips directory probes for basename-only rule gates.

Use the 200-route Gin switch workload above and the four source roots
together. Run fresh CLI processes with `scan <roots...> -f json --no-log`
using the sampling method in [go_scan_memory.py](go_scan_memory.py).
Discard a warmup per binary per batch and alternate order within 32 pairs
per workload. The four-root run used batches of 8 and 24 pairs. No build
ran concurrently. The table shows medians.

| Workload | Wall ms before / after | CPU ms before / after | Peak RSS KiB before / after | Faster pairs |
|---|---:|---:|---:|---:|
| Gin switch | 576.5 / 502 | 594 / 510.5 | 67430 / 66568 | 26/32 |
| Four roots | 2476.5 / 2513 | 3036.5 / 3112.5 | 110294 / 109086 | 15/32 |

Median paired wall-time changes were −55 ms and +11.5 ms respectively.
The smaller scan improved. The four-root run showed no consistent speedup.

## Request keys across handlers and middleware

Baseline `d9620e278`. Run the [pinned example check](#multipart-inputs-in-framework-examples)
with the same sources. The check now includes Fiber's `sessions-sqlite3`,
`advanced-caching`, `sentry` and `websocket` examples and Chi's
`_examples/rest`. Across the 30 applications both binaries matched 82
routes. In the 89 labeled inputs, missing keys fell from nine to zero and extra keys from one to
zero. Only explicit application reads and path slots are labeled.
Configuration passed to external session stores and caching libraries is
outside the sample.

| Example | Route | Change |
|---|---|---|
| Fiber Sentry | Five GET routes | Keep X-User-ID from inline middleware |
| Fiber WebSocket | GET /ws | Read host under the /ws prefix |
| Fiber sessions | POST /api/login | Read the User-Agent header from the underlying request |
| Fiber caching | GET /api/items/:id | Keep the category query key from the group middleware |
| Fiber caching | POST /api/items/invalidate | Bind the JSON tag field after a middleware argument |
| Chi REST | GET /articles/{articleSlug:[a-z-]+} | Exclude the articleID key from a different path |

### 50 regression rounds

Each row in the linked YAML files defines a separate method and URL with
an exact set of input names and types. Rounds follow file order within
each group. The baseline matched all 50 routes and 10 complete input
sets. The updated CLI matched all 50 input sets, covering 47 inputs.

| Rounds | Focus | Extra before | Missing before | Extra after | Missing after |
|---|---|---:|---:|---:|---:|
| 1–14 [Chi](../spec/functional_test/testers/go/chi_request_keys_spec.yml) | Shared middleware, exact slot names, regex constraints, HTTP request methods | 9 | 5 | 0 | 0 |
| 15–22 [Echo](../spec/functional_test/testers/go/echo_request_keys_spec.yml) | Request aliases, cookies, keys forwarded across helpers | 0 | 6 | 0 | 0 |
| 23–42 [Fiber](../spec/functional_test/testers/go/fiber_request_keys_spec.yml) | Request headers, query and post arguments, method values, writes, response fields | 0 | 17 | 0 | 0 |
| 43–50 [Gin](../spec/functional_test/testers/go/gin_request_keys_spec.yml) | Underlying requests, repeated calls, concatenation, unknown keys | 0 | 6 | 0 | 0 |

The four full source roots produced 424 endpoints per scan. Comparing
method, URL and sorted parameter lists with multiplicity preserved
showed changes on exactly the ten routes reviewed above.

### CLI cost of request-key tracking

Linux, Crystal 1.22, `just build-compact` for both revisions. Use the
200-route Gin switch workload and the four example roots described
above. Discard one warmup per executable and alternate execution order
for each pair. No builds ran during these measurements.

| Workload | Pairs | Median wall ms before / after | Median CPU ms before / after | Median peak RSS KiB before / after | Faster pairs |
|---|---:|---:|---:|---:|---:|
| Gin switch | 32 | 424 / 402.5 | 427 / 410 | 66182 / 66830 | 19 |
| Four roots | 16 | 2096.5 / 2018.5 | 2543.5 / 2470 | 109028 / 109620 | 8 |

Median paired wall-time changes were −17 ms and −19.5 ms respectively.
The four-root workload was faster in half the pairs, so the lower
median alone does not establish a consistent speedup. Median peak RSS
rose by 648 KiB and 592 KiB respectively.

## Checking the Go measurements

The [example comparison](check_go_examples.py) keeps its original columns.
`extra_inputs` and `missing_inputs` count differences only where the
method and URL match. The two columns appended to each row,
`extra_inputs_all_routes` and `missing_inputs_all_routes`, also count
inputs on unmatched routes. For example, if an expected route with two
inputs is absent, it contributes one missing route, zero missing inputs
on matched routes and two missing inputs across all routes. The two
input counts overlap, so use one pair of columns at a time.

A route is unique within an example by method and URL. Each distinct
input name and source counts once on that route. Duplicate labels
invalidate the comparison. The [memory comparison](go_scan_memory.py)
preserves duplicate entries when checking output stability and rejects
an empty reference from the optional example roots.

Both scripts require a version 1 JSON report with an explicit empty
`errors` array. They check the fields used in the comparison, including
the `params` array on every endpoint. Older unversioned reports cannot
be used for these comparisons.

Run `python3 -m unittest scripts.tests.test_go_evaluation` on Linux for
the [offline checks](tests/test_go_evaluation.py), including the original
50 cases below. These tests use synthetic reports. They do not measure
changes in analyzer accuracy, speed or memory use.

| Cases | Checks |
|---|---|
| 1–12 | Matched routes, parameter identity and ownership |
| 13–20 | Unmatched routes and both ways of counting inputs |
| 21–29 | Invalid labels and duplicate results |
| 30–45 | Incomplete or malformed reports in both scripts |
| 46–50 | Duplicate preservation, empty reference, warmup and measured mismatches, alternating pairs and medians |

### Report integrity and sampling

Both scripts reject repeated keys within one JSON object, including
equivalent Unicode escapes. A second `errors` key could otherwise hide
a partial result. They also reject `NaN` and infinities written as
nonstandard JSON constants. Repetitions in arrays retain their previous
scoring rules.

The Linux benchmark uses `pidfd_open` when available to wake up when
the child exits. It still samples `RssAnon` about every 10 ms and reads
CPU usage and peak RSS from `wait4`. Systems without process descriptor
support fall back to the previous 10 ms polling interval. Use the same
script and environment for both builds to keep the timing comparable.

If no anonymous RSS reading is available, the sample and its build's
`sampled_anon_kib` median are both `null`. A measured zero remains zero.
Other metrics retain their own medians. Short peaks between samples can
still be missed.

In a Linux timing check against `aabaa95f7`, a small C process slept
for 0 through 49 ms, flushed a valid empty report, then recorded
`CLOCK_MONOTONIC` to a separate file just before exit. We measured
the interval from that timestamp to the parent's final monotonic clock
read before rounding. This includes the child's last write, exit and
scheduling delays. We shuffled five repetitions of each delay with
Python 3.12 and seed 12, alternating the two scripts' order by pair.

Across 250 pairs the median interval fell from 6.74 ms to 0.72 ms.
The median paired change was −5.33 ms, with a shorter interval in 234
pairs. These timings measure the benchmark's response to process exit.
No analyzer ran in the timing check.
