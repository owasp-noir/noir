# Swift analyzer verification

The work started from `main` at `b2455969b` on branch `perf/swift-analyzer-rounds`. Before final validation, it incorporated the current `main` at `12bb87c08` without Swift file conflicts.
Each numbered round records a concrete parser, analyzer or regression change and its focused validation. Later review rounds reproduce and correct additional edge cases.

## Recorded rounds

| Round | Change | Focused validation | Commit |
| --- | --- | --- | --- |
| 1 | Strict static string literals | 4 parser examples passed | `edbc7675f` |
| 2 | Standard Swift escapes | 5 parser examples passed | `5090aa113` |
| 3 | Unicode scalar escapes | 6 parser examples passed | `48eb4242f` |
| 4 | Raw string escapes | 7 parser examples passed | `0266df7b9` |
| 5 | Lazy call argument splitting | 8 parser examples passed | `7a244aaa0` |
| 6 | Lazy argument text and shared masks | 9 parser examples passed | `0cff39994` |
| 7 | Shared comment-free character buffers | 10 parser examples passed | `c12055f1c` |
| 8 | Lazy named-handler bodies | 11 parser and 70 compatibility examples passed | `9acf1eb1f` |
| 9 | Byte- and entry-bounded lexer cache | 14 parser/cache examples passed | `44c082169` |
| 10 | Extended regex masking and interpolation | 16 parser/cache/regex examples passed | `fccf555c8` |
| 11 | Typed group parameters and capture lists | 75 focused Swift examples passed | `3b641a963` |
| 12 | Exact receiver identity and optional member chains | 75 focused Swift examples passed | `6834e0818` |
| 13 | Function-scoped router parameters and typed variables | 76 focused Swift examples passed | `4ee59ac23` |
| 14 | Lexical self and bare grouped receivers | 77 focused Swift examples passed | `f3657d586` |
| 15 | Router variable and closure-parameter shadowing | 78 focused Swift examples passed | `e6383500b` |
| 16 | Structured Vapor on methods including TRACE and CONNECT | 79 focused Swift examples passed | `5d1ad6f96` |
| 17 | Vapor WebSocket upgrades as GET routes | 80 focused Swift examples passed | `18ebc5687` |
| 18 | Complete decoded Vapor path components | 81 focused Swift examples passed | `6c8a13f3b` |
| 19 | Complete Kitura raw paths and comment-free arguments | 82 focused Swift examples passed | `2fb9e2ab5` |
| 20 | Complete Hummingbird raw paths and placeholders | 83 focused Swift examples passed | `638b3d1c2` |
| 21 | Reject dynamic, partial and unknown fluent routes | 85 focused Swift examples passed | `ced994b06` |
| 22 | Exact Hummingbird HTTP method values | 86 focused Swift examples passed | `8256c658c` |
| 23 | Controller-owned self and bare handler references | 87 focused Swift examples passed | `b21ab2b41` |
| 24 | Lexical handlers, exact qualifiers and overload ambiguity | 90 focused Swift examples passed | `54967257f` |
| 25 | Signature-bound subscript fields and implicit request names | 92 focused Swift examples passed | `47184f6ea` |
| 26 | Typed query, path and header lookups across lines | 93 focused Swift examples passed | `e8d5ec0b9` |
| 27 | Exact request-body receivers and accessors | 94 focused Swift examples passed | `60116d6af` |
| 28 | Context aliases and removal of duplicate line parsers | 96 focused Swift examples passed | `9abe3af10` |
| 29 | Inline use, handler and WebSocket closure arguments | 97 focused Swift examples passed | `91608dc7d` |
| 30 | Byte- and entry-bounded structural index reuse | 99 focused Swift examples passed | `d278d54c9` |
| 31 | Review: nested request shadows and initializer lifetimes | 100 focused Swift examples passed; failing reproduction confirmed first | `8ce9362ed` |
| 32 | Review: typed and asynchronous router factory bindings | 101 focused Swift examples passed; failing reproduction confirmed first | `31d5da605` |
| 33 | Review: attributed closures, capture headers and cache bypass | 105 focused Swift examples passed; annotation failure reproduced first | `829ba2831` |
| 34 | Review: class modifiers and explicit optional parser state | 16 parser examples passed; class-scope failure reproduced first | `f421ba13f` |
| 35 | Review: known Hummingbird middleware return chains | 107 focused Swift examples passed; failing unit and CLI reproductions confirmed first | `b8afcabc2` |
| 36 | Review: unknown assigned router chain results | 108 focused Swift examples passed; failing unit and CLI reproductions confirmed first | `c0baab638` |
| 37 | Review: out-of-scope grouped routes in functional expectations | 11 CLI routes and guard assertions passed; original functional failure inspected | `eabed96e8` |

## Regression corpus

The three `*_precision` Swift fixtures contain 15 expected route/method pairs, 16 expected parameters, and decoys for unresolved paths, client receivers, unrelated scopes and unknown fluent results. Comparing the framework adapters at the base revision and the final revision produced:

| Framework | Expected routes | Extra routes before → after | Missing routes before → after | Missing parameters before → after |
| --- | ---: | ---: | ---: | ---: |
| Vapor | 7 | 8 → 0 | 3 → 0 | 5 → 0 |
| Kitura | 3 | 5 → 0 | 1 → 0 | 6 → 0 |
| Hummingbird | 5 | 5 → 0 | 1 → 0 | 5 → 0 |
| Total | 15 | 18 → 0 | 5 → 0 | 16 → 0 |

These are deliberately selected regression cases, not an estimate of precision or recall across real repositories. Missing parameter counts include parameters on missing routes. The ordinary functional runner also checks detection and exact endpoint/parameter expectations for these fixtures.

The final review also checks the existing controller and authentication cases. Hummingbird's known `add(middleware:)` result must preserve a router chain, while unknown results must invalidate inferred assigned receivers. A grouped variable local to a previous function cannot register a route in another function; the authentication fixture now asserts that route is absent and retains all valid guard checks.

## Resource bounds

The lexer cache retains at most 128 entries and 4 MiB of source input; the structural index cache retains at most 128 entries and 2 MiB of source input. These are input budgets, not heap or RSS limits: arrays, indexes and metadata add overhead. Oversized inputs bypass the corresponding cache. Both stores verify source equality and clear between scans.

Call argument text, argument splitting and named-handler bodies are materialized only when requested. Hummingbird's pre-pass and route pass reuse the same bounded structural cache. Framework adapters now supply parameter mappings to a shared request extractor.

## Measured indexing results

Both binaries used Crystal 1.22.0 with `--release --no-debug` and the same Linux link flags on this x86_64 Linux environment (4 CPU quota, 16 GiB memory limit). Five process runs per revision alternated before/after order, with seven trials per case per process: 35 samples for each row. No builds or tests ran during measurement. Source sizes and call counts matched between revisions for every case.

| Workload | Passes | Median ms before → after | GC allocated MiB before → after | Time reduction | Allocation reduction |
| --- | ---: | ---: | ---: | ---: | ---: |
| flat | 1 | 69.948 → 45.400 | 8.798 → 5.002 | 35.1% | 43.2% |
| flat | 3 | 164.343 → 45.533 | 24.233 → 5.003 | 72.3% | 79.4% |
| nested | 1 | 66.608 → 4.540 | 14.183 → 0.945 | 93.2% | 93.3% |
| nested | 3 | 183.916 → 4.079 | 33.779 → 0.947 | 97.8% | 97.2% |
| unused_handlers | 1 | 51.471 → 34.284 | 7.687 → 3.660 | 33.4% | 52.4% |
| unused_handlers | 3 | 114.984 → 29.837 | 17.596 → 3.658 | 74.1% | 79.2% |

GNU time measured median whole-process peak RSS across the five runs at 19,108 → 10,136 KiB (47.0% lower). This covers all six benchmark cases and workload setup in each process; it is not per-case RSS or whole-project Noir scan memory. Cache input budgets above are not RSS limits.

## Validation and review

- Focused Swift suite: 108 examples passed.
- Final strict CLI scans: all 15 Swift YAML fixtures matched 98 expected routes, parameters and declared callees.
- Additional CLI reproductions: three middleware routes retained while unknown assigned receivers were rejected; all 11 authentication routes and guard expectations passed.
- `just build` succeeded; `just check` passed formatting and Ameba across 2,424 files.
- The final `just test` run executed 57,361 examples: all 43,812 functional examples passed; 13,549 unit examples completed with eight timing-only failures and no errors or pending examples. Seven timing guards passed together in an isolated rerun.
- The remaining JavaScript Effect long-chain guard took 6.216 seconds against a 3-second limit in an isolated run. The pre-sync binary using the original JavaScript implementation also failed the same guard at 4.773 seconds. These Swift changes modify neither that test nor its JavaScript implementation. Full PR CI remains a merge gate; no timing thresholds were relaxed.

## Reproduction

The benchmark file is new: copy it into the base checkout's `scripts/` directory and install that checkout's pinned dependencies before building. Build `scripts/swift_source_index_benchmark.cr` with the same Crystal version and `--release --no-debug` flags on both revisions. For the base revision, add `-Dswift_index_baseline` to select its uncached index API. The flag changes only that compatibility branch; the workload and optimization flags stay the same. Run it on an idle machine. `NOIR_SWIFT_BENCH_TRIALS` defaults to 7. A three-pass case includes one cold parse and two additional consumers of the same source.

The measurements cover source indexing and one named-handler lookup/body read. The JSON output reports elapsed time and GC allocation. The external GNU time measurement above captures process peak RSS. Neither measures whole-project scan performance. Dynamic route expressions and ambiguous handler references remain conservative rather than being guessed.
