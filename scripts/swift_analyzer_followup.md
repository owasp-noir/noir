# Swift analyzer follow-up

The branch started from `60b746605` after PR #4726 and fast-forwarded to `1317c6360` before the full build. Each round addressed a separate behavior or cost. The commits group related rounds.

## Regression comparison

The three expanded precision fixtures cover 24 method and path pairs and 24 distinct fields. Compare the same fixtures in strict mode on both revisions. Count extra and missing pairs against the YAML expectations. Field comparisons include the route, field name and type, including fields on missing routes.

| Framework | Expected routes | Extra routes | Missing routes | Extra fields | Missing fields |
| --- | ---: | ---: | ---: | ---: | ---: |
| Vapor | 12 | 5 → 0 | 4 → 0 | 1 → 0 | 4 → 0 |
| Hummingbird | 7 | 1 → 0 | 1 → 0 | 1 → 0 | 3 → 0 |
| Kitura | 5 | 2 → 0 | 2 → 0 | 0 → 0 | 1 → 0 |
| Total | 24 | 8 → 0 | 7 → 0 | 2 → 0 | 8 → 0 |

These cases target known failures. They do not estimate precision or recall on arbitrary repositories. The comparison used the previous CLI with the same Swift sources as `60b746605` and the rebuilt CLI. To reproduce, use the updated fixtures in both runs and compare `noir scan spec/functional_test/fixtures/swift/<framework>_precision --strict --no-log -f json` with the corresponding YAML tester.

## Indexing measurements

Build `scripts/swift_source_index_benchmark.cr` on each revision with Crystal 1.22.0, `--release --no-debug --link-flags=-Wl,--no-export-dynamic` on Linux. Both revisions already support the shared index, so build both without the old baseline define. Alternate process order over 21 pairs. Each process runs seven trials per case. The medians below cover 147 observations per case and revision. Input sizes and call counts matched.

| Workload | Passes | Time (ms) | Time reduction | GC allocation (bytes) | Allocation reduction |
| --- | ---: | ---: | ---: | ---: | ---: |
| flat | 1 | 33.449 → 8.063 | 75.9% | 5,244,000 → 1,332,496 | 74.6% |
| flat | 3 | 30.382 → 7.083 | 76.7% | 5,246,592 → 1,334,576 | 74.6% |
| nested | 1 | 2.045 → 0.170 | 91.7% | 991,952 → 130,912 | 86.8% |
| nested | 3 | 2.136 → 0.166 | 92.2% | 992,480 → 129,328 | 87.0% |
| unused_handlers | 1 | 23.455 → 22.545 | 3.9% | 3,837,152 → 2,528,352 | 34.1% |
| unused_handlers | 3 | 20.976 → 17.185 | 18.1% | 3,835,360 → 2,527,552 | 34.1% |

The benchmark indexes generated Swift and reads one named handler. Three passes include one cold parse and two more consumers. GNU time (`-f %M`) measured the entire process including setup and all six cases. Median peak RSS was 10,344 → 10,220 KiB. An initial five-pair run before rounds 39 and 40 showed higher median RSS (10,324 → 11,536 KiB), prompting the follow-up changes and larger sample. These results cover the parser only. End-to-end scan costs depend on project size and enabled analyzers.

## Review and validation

The first 30 rounds passed 138 focused examples. Six additional cases failed during review. A nested closure inherited a group's shorthand argument, explicit self and immutable aliases lost paths, a tuple member became a router, and branch and loop variables leaked into request fields. Rounds 31–36 fixed all six. The focused suite then passed 144 examples.

The round 40 full local run covered 57,665 examples. All 43,889 functional examples passed. Five JavaScript time limits failed among 13,776 unit examples. Four passed on an isolated retry. In a side-by-side check, the unchanged Effect long-chain test took 4.33 s on the previous binary and 4.35 s on this branch against a 3 s limit. No thresholds changed.

A final CLI review found two additional false positives when dynamic Vapor path constructors were mistaken for middleware. Round 41 added both examples to the comparison above. The final build retained both valid controls and excluded both dynamic routes. All 148 focused Swift examples passed, as did all 15 strict Swift YAML scans with 107 expected routes, their parameters and declared callees. Formatting and lint passed across 2,431 files. The Crystal CLI smoke scan found 136 endpoints.

## Round log

| Round | Change |
| ---: | --- |
| 1 | Slice aligned ASCII buffers directly |
| 2 | Fast-path plain string literals |
| 3 | Read complete receivers without copying call prefixes |
| 4 | Advance Unicode match offsets in one pass |
| 5 | Match calls across comment separators |
| 6 | Bound closure header reads to local syntax |
| 7 | Mask unambiguous bare regex literals |
| 8 | Recognize regexes inside interpolated code |
| 9 | Stop bodyless signatures at declaration boundaries |
| 10 | Reuse indexed route arguments in all adapters |
| 11 | Scope router factories to their frameworks |
| 12 | Limit routes property forwarding to Vapor |
| 13 | Mask literal text in router signatures |
| 14 | Exclude metatypes and nested router types |
| 15 | Decode Vapor constant and parameter components |
| 16 | Normalize Vapor wildcard components |
| 17 | Resolve literal pathComponents expressions |
| 18 | Reject unresolved member expressions in paths |
| 19 | Parse static Vapor path arrays |
| 20 | Bind routes in Vapor Application extensions |
| 21 | Reuse masked request spans for accessor reads |
| 22 | Map standard HTTP header constants |
| 23 | Extract required Vapor path parameters |
| 24 | Capture required Hummingbird query fields |
| 25 | Support multi-value Kitura queries |
| 26 | Recognize repeated Hummingbird query fields |
| 27 | Preserve Hummingbird middleware builders |
| 28 | Resolve explicit self against its owning type |
| 29 | Isolate implicit self in nested types |
| 30 | Skip discarded router bindings |
| 31 | Isolate shorthand router names in closures |
| 32 | Follow self.routes on Vapor applications |
| 33 | Resolve immutable router aliases in source order |
| 34 | Bind only top-level router parameters |
| 35 | Confine optional request shadows to their branches |
| 36 | Isolate loop variables in request handlers |
| 37 | Defer owner lookups and scan typed bindings once |
| 38 | Cover route resolution across all three adapters |
| 39 | Index only call ends followed by members |
| 40 | Size aligned strings from their source buffers |
| 41 | Reject dynamic path components in middleware groups |
