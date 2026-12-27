# Ruby input flow follow-up

This follow-up to #4731 started on `a3a92fd92`. The integration base
`22022257b` also includes a JavaScript change. Both have the same Ruby input
parser. Each round below isolates a behavior or a measurement. Related
checks share a compiled test binary.

## Regression cases

The first 26 examples in `spec/unit_test/miniparser/ruby_input_flow_spec.cr`
cover the Sinatra handlers selected during review. Each checks the complete
set of field names and types. A type mismatch counts as one missing and one
extra pair. The examples deliberately concentrate on problems found during
review and cannot estimate accuracy across projects.

| Round | Change or check | Evidence |
| ---: | --- | --- |
| 1 | Reproduce the cost of repeated modifier conditions after many unrelated assignments | Plain and defaults workloads, 1,000 to 4,000 of each |
| 2 | Start a branch without copying the local table | Read-only modifier workload |
| 3 | Record each original value only once per branch | First write rollback after two reassignments |
| 4 | Restore incoming bindings before visiting a sibling | Request alias rollback and independent alternatives |
| 5 | Propagate only committed inner changes to outer logs | Equal and unequal nested paths |
| 6 | Distinguish unchanged keys from deletions when joining branches | Empty case arms and missing alternatives |
| 7 | Update dotted receiver paths as bindings change | Restored Rack environment and matching request aliases |
| 8 | Isolate block parameters and new locals | Block parameter rollback and outer aliases |
| 9 | Reuse Ruby grammar symbol names during the walk | Native name parity on valid and malformed syntax |
| 10 | Reuse known receiver names during assignment and precompute helper mappings | Wide handlers with repeated writes and aliases |
| 11 | Skip an unreachable conditional default | No unused cookie when the local holds params |
| 12 | Preserve bindings on skipped right-hand sides | Saved collection and raw body aliases |
| 13 | Follow a guaranteed logical AND assignment | Query to cookie and query to JSON transitions |
| 14 | Keep conditional writes uncertain when the left side is unknown | Unknown default and indexed default effects |
| 15 | Preserve possible reads when parsed JSON is false or null | JSON reassignment and ambiguous fallback |
| 16 | Distinguish fresh locals, literals and shadowed helpers | Initial AND, direct default and literal cases |
| 17 | Follow Ruby short-circuit operators | Symbolic and word forms with reads and writes |
| 18 | Carry nested and wrapped assignment results | Chained collection copies |
| 19 | Read fixed-length array destructuring conservatively | Array pair and unknown splat |
| 20 | Exclude captured names, retaining pinned reads | Guarded hash, array, test and rightward patterns |
| 21 | Resolve Sinatra helper calls with explicit receivers or empty parentheses | Defaults route with query, cookie and JSON fields |
| 22 | Separate Padrino helper methods from route captures | Shadowed route with explicit query and body reads |
| 23 | Keep Roda request variables distinct from helper methods | GET and cookie tuple, skipped fallback |
| 24 | Preserve WEBrick method separation and request copies | GET-only cursor after conditional assignment |
| 25 | Preserve custom collection and cache contexts | Custom variable calls, Hanami and cache isolation tests |
| 26 | Compare all 26 review handlers through the CLI | Exact route input sets |
| 27 | Measure repeated read-only branches with and without a default | Plain and defaults series below |
| 28 | Measure repeated writes with the same number of unrelated locals | Writes series below |
| 29 | Check parser and adapter compatibility | Focused specs, four framework scans and Crystal smoke scan |
| 30 | Review the integrated diff and run repository checks | Build, lint and complete test results below |

## Reproduction

Copy `scripts/ruby_branch_benchmark.cr` unchanged to the comparison checkout.
Build both binaries from their respective checkout roots.

```sh
scripts/compile_gate.sh crystal build scripts/ruby_branch_benchmark.cr \
  --release --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/bench
GC_MARKERS=2 NOIR_RUBY_BENCH_TRIALS=3 ./bin/bench
```

Each handler contains N integer assignments and N conditional statements.
Plain calls a method under a modifier condition. Defaults adds one unrelated
`||=` before the assignments. Writes uses that default and reassigns one
collection alias under each condition. Every sample clears the extraction
cache, collects garbage and checks the single expected query field.
Times and GC allocation bytes are medians of three cold runs per process,
then the median across four fresh processes per revision. The first set
ran base, branch, branch, base. The second set reversed that order. GC allocation excludes native allocations and does
not measure retained memory. The benchmark measures the input extractor
in isolation. Full scans include additional work.

## Linux release results with Crystal 1.22.0

| Workload | N | Base ms | Branch ms | Time change | Base GC bytes | Branch GC bytes | GC change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| plain | 1,000 | 71.81 | 82.73 | +15.2% | 977,992 | 64,032 | -93.45% |
| plain | 2,000 | 146.39 | 117.49 | -19.7% | 1,954,248 | 128,944 | -93.40% |
| plain | 4,000 | 343.08 | 245.30 | -28.5% | 3,908,152 | 260,336 | -93.34% |
| defaults | 1,000 | 228.44 | 61.41 | -73.1% | 29,533,304 | 122,768 | -99.58% |
| defaults | 2,000 | 1011.68 | 135.24 | -86.6% | 116,409,960 | 247,304 | -99.79% |
| defaults | 4,000 | 4514.46 | 284.69 | -93.7% | 462,203,384 | 487,624 | -99.89% |
| writes | 1,000 | 251.35 | 89.91 | -64.2% | 30,125,032 | 628,624 | -97.91% |
| writes | 2,000 | 1175.56 | 139.25 | -88.2% | 117,597,024 | 1,256,232 | -98.93% |
| writes | 4,000 | 4699.02 | 243.94 | -94.8% | 464,569,608 | 2,510,152 | -99.46% |

The 4,000-condition default case now allocates about 0.49 MB, down from
462 MB. Doubling the number of locals and conditions approximately doubles
allocations in the three measured workloads. Timing varied across runs.
The smallest plain workload slowed by 15.2% at the median. Its process
medians ranged from 61 to 114 ms on the base and 70 to 92 ms on the branch.
This sample does not establish a speedup on every path.

## Review and validation

- The CLI matched all 26 selected Sinatra handlers. Before the change, five
  matched exactly, with 21 missing and five extra field/type pairs across
  the set. All four framework fixtures matched their complete expectations
  across 14 routes. The Crystal fixture smoke scan found 136 routes.
- The focused parser run passed 162 examples. The rebuilt suite passed
  505 Ruby-filtered unit examples and 153 Ruby fixture examples.
- `just build` and `just check` passed. The latter covered 2,451 files
  including cached results.
- `NOIR_SPEC_JOBS=1 just test` ran 58,138 examples. All 44,027 functional
  examples passed. Four of 14,111 unit examples exceeded timing thresholds
  on this host. On isolated reruns the Java DTO check passed. Django
  imported lists (12.81 s vs 10 s), Effect chaining (4.15 s vs 3 s) and
  the Go Casbin tagger (5.31 s vs 5 s) remained over their limits. No
  thresholds were changed.
- Review covered nested rollback, removal of dotted paths, the difference
  between missing and deleted keys, cache context, grammar ownership and
  static helper dispatch. An indexed conditional assignment now records
  possible reads while keeping RHS writes conditional. Its regression
  test checks both the indexed key and a later alias read.
- Dynamic receivers, variable-length splats and unrelated helper bodies
  remain unresolved. A branch join retains origin only when paths agree.
  The scaling tests cover sequential conditions. A single case with many
  arms writing distinct names can still require repeated merges of earlier
  changes.
