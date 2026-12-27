# TypeScript contract follow-up

The starting point was `196c96136` on main. The branch fast-forwarded to
`a3a92fd92` before the final build. Neither intervening change touched
the TypeScript benchmark or its parser dependencies.

## Accuracy rounds

Each row has a dedicated example in
[`ts_contract_composition_spec.cr`](../spec/unit_test/miniparser/ts_contract_composition_spec.cr).
The isolated replay ran each filter separately and required exactly one
example. To repeat a round, run the built suite with `-e` and the text in
the second column.

The first 19 rounds reproduce the review of #4730. On main, the first 17
failed and the two controls passed. After scope and constant resolution,
10 still failed. Router composition and property handling cleared those
10. The next ten rounds probed boundary cases. Round 22 caught an extra
standalone procedure and led to tracking overridden references. Rounds
30–31 cover the subsequent cycle guard and Effect changes.

| Round | Example | Main | Scope and aliases | Router changes | Extended tests | Final |
| ---: | --- | --- | --- | --- | --- | --- |
| 1 | composes inner and outer ts-rest prefixes through a contract spread | fail | fail | pass | pass | pass |
| 2 | preserves the outer prefix for a spread contract without its own prefix | fail | fail | pass | pass | pass |
| 3 | mounts a spread oRPC router under its parent | fail | fail | pass | pass | pass |
| 4 | reads inline router calls in spreads | fail | fail | pass | pass | pass |
| 5 | consumes a spread object holding a ts-rest contract | fail | fail | pass | pass | pass |
| 6 | consumes a spread object holding an oRPC procedure | fail | fail | pass | pass | pass |
| 7 | discards a spread body when the route supplies its own | fail | fail | pass | pass | pass |
| 8 | resolves a constant true pick value | fail | pass | pass | pass | pass |
| 9 | resolves shorthand pick keys | fail | pass | pass | pass | pass |
| 10 | resolves a constant true omit value | fail | pass | pass | pass | pass |
| 11 | rejects named Hapi configurations with method syntax | fail | fail | pass | pass | pass |
| 12 | replaces the whole body schema on an inherited route | fail | fail | pass | pass | pass |
| 13 | keeps only the winning route for a duplicate key | fail | fail | pass | pass | pass |
| 14 | resolves named router options | fail | pass | pass | pass | pass |
| 15 | does not read a global schema through a parameter | fail | pass | pass | pass | pass |
| 16 | does not read a global route through a parameter | fail | pass | pass | pass | pass |
| 17 | reads union variants from a named tuple | fail | pass | pass | pass | pass |
| 18 | keeps an explicit method after a spread | pass | pass | pass | pass | pass |
| 19 | retains the prefix on a spread shorthand procedure | pass | pass | pass | pass | pass |
| 20 | keeps the winning mount when two spread routers declare the same key | — | — | — | pass | pass |
| 21 | allows separate mounts of the same aliased oRPC router | — | — | — | pass | pass |
| 22 | does not resurrect a replaced oRPC procedure as a standalone route | — | — | — | fail | pass |
| 23 | keeps dynamic keys distinct from router spreads | — | — | — | pass | pass |
| 24 | resolves chained options and false masks without leaking earlier selections | — | — | — | pass | pass |
| 25 | reads named discriminated union tuples | — | — | — | pass | pass |
| 26 | rejects computed Hapi methods in spread configs but keeps unrelated methods | — | — | — | pass | pass |
| 27 | isolates disjoint and nested shadows including cached schema hits | — | — | — | pass | pass |
| 28 | stops cycles in spread aliases and preserves direct entries | — | — | — | pass | pass |
| 29 | keeps Effect template lookup allocations bounded on a deep chain | — | — | — | pass | pass |
| 30 | cuts recursive named router arguments without dropping their siblings | — | — | — | — | pass |
| 31 | preserves Effect method lines, prefixes, named groups and payload chains | — | — | — | — | pass |

A dash means the example had not yet been added. These deliberately
selected examples measure specific behaviors, not project-wide recall.

## Code review

- Scope lookup used to call `ts_node_parent` once per ancestor. Each call
  starts at the root of the tree. The new lazy index walks named nodes
  with an explicit stack. Right-to-left traversal yields descending byte
  offsets. Nested ranges hidden by the same outer binding are redundant.
  Lookup checks visibility before using cached schema fields.
- A router spread carries its mount alongside each value. Last-write
  precedence applies to the pair, so replacing a key replaces its prefix
  too. Reading route properties before expanding schemas keeps obsolete
  body fields out of the result.
- A named object can refer back to itself through a router argument.
  A per-parse set guards active objects. Removing entries on return lets
  distinct mounts reuse the same declaration. Router depth is capped at
  128 with at most 10,000 router visits per file. Alias and spread depth
  remain bounded at 16.
- Effect handles a plain endpoint inside `.add` directly. Named groups,
  tagged templates and endpoints with payloads still use the general
  chain reader. The new deep-chain test limits managed allocations and
  checks both ends of the route list.
- Constant evaluation stays within one file. Unknown dynamic expressions
  and mutations at runtime are outside this analysis.

## Integration checks

| Round | Check | Result |
| ---: | --- | --- |
| 32 | Focused TypeScript parser suite | 88 passed |
| 33 | Review inputs with framework imports in separate CLI projects | All 19 matched |
| 34 | ts-rest, oRPC and tsoa CLI fixtures | 12 endpoints and 19 parameters matched |
| 35 | Generated router combinations in 128 files | 752 endpoints and 1,104 parameters matched |
| 36 | Crystal smoke scan and scope control | 136 and zero endpoints respectively |
| 37 | Staged suite | 44,553 runner, 2,125 component and 11,394 core examples passed |
| 38 | Formatting and lint | No failures |

The additional generated CLI check used a fixed random seed (4730),
four successive router spreads per file and independent last-write
expectations for up to six keys. Each framework used 64 files, divided
evenly across TS, TSX, MTS and CTS. These local generated inputs are
supplementary to the committed fixtures.

## Round 39 · Release benchmark

The same harness ran against main and the final parser with Crystal
1.22.0 and LLVM 22 on Linux x86-64. Eleven pairs of fresh processes ran
in alternating order after the builds and suite ended. Each process
measured five iterations per workload. The table reports medians of
those process medians. Both revisions check counts. The new template
workloads also check every method and path outside the timed section.

| Scenario | Size | Main ms | Updated ms | Faster pairs | Main GC bytes | Updated GC bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Shared schema | 400 | 34.08505 | 27.12253 | 8/11 | 5,971,024 | 5,920,912 |
| Inline schemas | 400 | 572.50838 | 589.10431 | 5/11 | 13,640,608 | 13,483,584 |
| No decorators | 400 | 0.00255 | 0.00288 | 5/11 | 0 | 0 |
| Decorated methods | 400 | 15.24887 | 15.38998 | 5/11 | 585,888 | 585,584 |
| Effect literals | 60,000 | 1803.83473 | 1920.99712 | 6/11 | 69,660,240 | 55,258,976 |
| Effect templates | 50 | 14.87481 | 1.30537 | 11/11 | 174,112 | 84,400 |
| Effect templates | 100 | 90.75891 | 2.97127 | 11/11 | 512,848 | 171,024 |
| Effect templates | 200 | 649.28909 | 9.92876 | 11/11 | 1,663,168 | 332,672 |

The literal chain ran faster in six pairs, but its time median across
processes increased by 6.5%. Its managed allocations fell by 20.7%.
The inline schema median rose by 2.9%. Neither workload showed a
consistent timing improvement. All template sizes improved in every
pair. At 200 endpoints the median fell by 98.5% and managed allocations
fell by 80.0%.

Reported GC bytes measure cumulative managed allocations during the
sample. They exclude native Tree-sitter allocations. Median process
peak RSS across the complete workload was 155,036 KiB on
main and 154,708 KiB on the updated parser. Timing varies
with machine load. These workloads do not estimate total project scan
time or memory use.

For each revision, use the same copy of the updated harness. The third
argument selects the largest template chain. The other two template
sizes are one quarter and one half of that value.

```sh
scripts/compile_gate.sh crystal build scripts/benchmark_typescript.cr \
  --release --no-debug --link-flags=-Wl,--no-export-dynamic \
  -o bin/typescript_benchmark
./bin/typescript_benchmark 400 5 200
```
