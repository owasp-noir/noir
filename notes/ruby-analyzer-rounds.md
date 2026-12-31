# Ruby control flow and input analysis

Baseline: `c0932b9b6e3e55d3e08ece9abee50c5b56829230` from current remote `main` at branch creation.
Branch: `improve/ruby-analyzer-80-rounds`.

## Round accounting

A round investigates one distinct behavior with a named regression and an
explicit expected input set. Related rounds share implementation commits
and compiler invocations. There are 105 numbered rounds below, followed by
40 additional review regressions and resource measurements.

The identical 105 examples ran against the baseline in a separate checkout:
79 failed and 26 passed (the first 80: 60 failures; the next 20: 16 failures;
the final five: three failures).
All 105 pass on the branch. The 26 passing controls
check conservative inference, shadowing, arity, input provenance and output
deduplication. Baseline classifications: 51 FN, 25 FP, 3 with both, and
26 passing controls. FP means an extra field or field type; FN means a missing
field or field type. This selected corpus does not estimate project-wide
precision or recall. Numbered baseline cases use the existing
`RubyRequestExtractor.extract_rack(source)` API and compare sorted input
names/types with the explicit expectations in the specs. Supplemental tests
for new helper/body-context options are excluded from the baseline comparison.
No application code or interpolation is executed.

| Round | Behavior | Baseline | Branch |
| --- | --- | --- | --- |
| 1 | Skips a false if arm | FP | Pass |
| 2 | Skips a true unless arm | FP | Pass |
| 3 | Preserves an alias across a false modifier | FN | Pass |
| 4 | Commits an unconditional unless modifier | FN | Pass |
| 5 | Reads only the selected ternary arm | FP | Pass |
| 6 | Selects a statically true elsif | FP | Pass |
| 7 | Recognizes a nil local condition | FP | Pass |
| 8 | Treats zero as truthy | FP | Pass |
| 9 | Treats an empty string as truthy | FP | Pass |
| 10 | Treats an empty array as truthy | FP | Pass |
| 11 | Treats an empty hash as truthy | FP | Pass |
| 12 | Negates a proven request collection | FP | Pass |
| 13 | Recognizes keyword negation | FP | Pass |
| 14 | Unwraps a parenthesized condition | FP | Pass |
| 15 | Keeps assignments from an evaluated condition | FP | Pass |
| 16 | Commits the sole reachable alias | FN | Pass |
| 17 | Keeps unknown branches conservative | Pass | Pass |
| 18 | Selects nested known conditions independently | FP + FN | Pass |
| 19 | Keeps parsed JSON truth uncertain | Pass | Pass |
| 20 | Evaluates interpolation before choosing an arm | FP | Pass |
| 21 | Skips a while false body | FP | Pass |
| 22 | Skips an until true body | FP | Pass |
| 23 | Skips a false while modifier | FP | Pass |
| 24 | Skips a true until modifier | FP | Pass |
| 25 | Preserves aliases when a loop cannot start | FN | Pass |
| 26 | Commits effects of a while condition | FP + FN | Pass |
| 27 | Commits effects of an until condition | FP + FN | Pass |
| 28 | Invalidates an alias changed by an unknown loop condition | Pass | Pass |
| 29 | Evaluates a for collection before optional iterations | FN | Pass |
| 30 | Keeps for targets out of request bindings | Pass | Pass |
| 31 | Executes a begin while body before its false condition | FN | Pass |
| 32 | Executes a begin until body before its true condition | FN | Pass |
| 33 | Aliases the true ternary value | FN | Pass |
| 34 | Aliases the false ternary value | FN | Pass |
| 35 | Joins equal ternary collection values | FN | Pass |
| 36 | Rejects differing ternary collection values | Pass | Pass |
| 37 | Aliases a truthy disjunction left value | FN | Pass |
| 38 | Aliases a falsey disjunction right value | FN | Pass |
| 39 | Aliases a truthy conjunction right value | FN | Pass |
| 40 | Keeps a false conjunction from becoming a collection | Pass | Pass |
| 41 | Returns the last parenthesized expression | FN | Pass |
| 42 | Returns the value of a begin expression | FN | Pass |
| 43 | Joins equal if expression values | FN | Pass |
| 44 | Returns the selected unless expression value | FN | Pass |
| 45 | Copies a Hash converted with to_h | FN | Pass |
| 46 | Copies a Hash converted with to_hash | FN | Pass |
| 47 | Follows a duplicated collection | FN | Pass |
| 48 | Follows a cloned collection | FN | Pass |
| 49 | Follows a frozen collection | FN | Pass |
| 50 | Follows an identity wrapper | FN | Pass |
| 51 | Follows a compacted Hash | FN | Pass |
| 52 | Preserves request descendants through a copy | FN | Pass |
| 53 | Rejects a to_h block that replaces keys | Pass | Pass |
| 54 | Rejects invalid arguments to a wrapper | Pass | Pass |
| 55 | Rejects copies of unrelated values | Pass | Pass |
| 56 | Preserves custom collection types through conversion | FN | Pass |
| 57 | Parses a body read with gets | FN | Pass |
| 58 | Parses a body read with readline | FN | Pass |
| 59 | Parses a body read with readpartial | FN | Pass |
| 60 | Parses a body read with read_nonblock | FN | Pass |
| 61 | Parses a body read with sysread | FN | Pass |
| 62 | Parses a String body converted with to_str | FN | Pass |
| 63 | Preserves parsed body provenance through freeze | FN | Pass |
| 64 | Rejects a nonrequest stream | Pass | Pass |
| 65 | Rejects integer body readers | Pass | Pass |
| 66 | Rejects conversion of raw bytes to a Hash | Pass | Pass |
| 67 | Keeps bounded body reads | Pass | Pass |
| 68 | Rejects a body string conversion with arguments | Pass | Pass |
| 69 | Rejects an invalid index arity | FP | Pass |
| 70 | Rejects an invalid membership arity | FP | Pass |
| 71 | Rejects an invalid fetch arity | FP | Pass |
| 72 | Rejects an empty dig | Pass | Pass |
| 73 | Keeps known plural keys beside a dynamic splat | Pass | Pass |
| 74 | Reads a Hash association by key | FN | Pass |
| 75 | Reads and consumes a deleted request key | FN | Pass |
| 76 | Reads every extracted Hash key | FN | Pass |
| 77 | Deduplicates repeated index reads | Pass | Pass |
| 78 | Deduplicates repeated accessor reads | Pass | Pass |
| 79 | Keeps equal names from different input types | Pass | Pass |
| 80 | Keeps defaults as independent request reads | Pass | Pass |
| 81 | Reads a statically splatted index | FN | Pass |
| 82 | Reads a splatted fetch key | FN | Pass |
| 83 | Keeps a fetch default out of the key set | FN | Pass |
| 84 | Reads only the top-level splatted dig key | FN | Pass |
| 85 | Reads all splatted values_at keys | FN | Pass |
| 86 | Reads all splatted fetch_values keys | FN | Pass |
| 87 | Reads all splatted slice keys | FN | Pass |
| 88 | Reads all splatted extracted keys | FN | Pass |
| 89 | Reads a splatted membership key | FN | Pass |
| 90 | Reads a splatted association key | FN | Pass |
| 91 | Reads a splatted consumed key | FN | Pass |
| 92 | Unwraps a parenthesized literal array | FN | Pass |
| 93 | Expands nested splats and deduplicates their keys | FN | Pass |
| 94 | Preserves a fixed key beside an empty splat | Pass | Pass |
| 95 | Rejects an empty splatted fetch | Pass | Pass |
| 96 | Rejects multiple splatted index arguments | Pass | Pass |
| 97 | Rejects excessive fetch arguments hidden in a splat | FP | Pass |
| 98 | Rejects excessive predicate arguments hidden in a splat | FP | Pass |
| 99 | Keeps an unknown leading splat position uncertain | Pass | Pass |
| 100 | Bounds large expansions and keeps analyzing later statements | FN | Pass |
| 101 | Declares a modifier assignment before its if condition | Pass | Pass |
| 102 | Declares a modifier assignment before its unless condition | Pass | Pass |
| 103 | Declares a modifier assignment before its while condition | FP | Pass |
| 104 | Declares a modifier assignment before its until condition | FP | Pass |
| 105 | Keeps an initialized helper local through a modifier declaration | FN | Pass |

The examples live in
[`ruby_input_control_flow_spec.cr`](../spec/unit_test/miniparser/ruby_input_control_flow_spec.cr),
[`ruby_input_loop_values_spec.cr`](../spec/unit_test/miniparser/ruby_input_loop_values_spec.cr)
[`ruby_input_wrappers_spec.cr`](../spec/unit_test/miniparser/ruby_input_wrappers_spec.cr)
[`ruby_input_splat_spec.cr`](../spec/unit_test/miniparser/ruby_input_splat_spec.cr),
and [`ruby_input_modifier_spec.cr`](../spec/unit_test/miniparser/ruby_input_modifier_spec.cr).

## Additional review

Review also checks lexical declarations in skipped branches, patterns and
rescue clauses; conditions reassigned by their selected arm; return values
captured before subsequent writes; truthy joins of different request hashes;
unknown JSON truth; indexed for targets; comments in argument lists; and
preservation of index-before-accessor ordering after online deduplication.
Direct modifier assignments declare new helper-named locals before their
guards; initialized locals retain their existing values. Parenthesized
leading assignments are handled without moving preceding expressions.
Stream descriptions and unsupported stream string coercions do not inherit
body provenance; conversions of completed String reads still do.
Grape and Hanami explicitly identify helper methods, while custom request
variables retain their local bindings. Helper options participate in cache
identity; a regression alternates identical source between the two contexts.

Four functional fixtures cover seven routes through Sinatra, Roda, WEBrick
and Grape, asserting exactly 20 input fields. Sinatra and Roda also exercise
literal splats, nested expansion and invalid expanded arity. The WEBrick fixture also checks the query fallback when a body is
absent. JSON values and nullable raw reads retain unknown truth; Rack streams
and completed String reads stay truthy, including empty strings. A separate
cache-context check switches one source between nullable bodies and streams.

The shared Ruby input parser owns these behaviors. Framework adapters retain
their existing file access and mapping responsibilities. Native nodes remain
inside the parse block. The new per-extraction return records contain only
node identity numbers, truth values and owned bindings, confined to the
visitor instance. Unknown paths are joined conservatively. Hash wrappers with
arguments or transforming blocks do not inherit collection provenance. Literal
array splats expand only static array syntax and parentheses, preserve unknown
positions, and stop at 256 keys or 1,024 expansion steps (with the shared
Tree-sitter recursion limit). No Ruby expressions are evaluated. Plural
accessors may emit the bounded prefix; truncated singular accessors are
rejected because their arity cannot be validated.

## Resource measurement

Build `scripts/ruby_flow_benchmark.cr` unchanged on both revisions:

```sh
scripts/compile_gate.sh crystal build scripts/ruby_flow_benchmark.cr --release --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/ruby-flow-bench
GC_MARKERS=2 NOIR_RUBY_BENCH_HANDLERS=64 NOIR_RUBY_BENCH_TRIALS=5 taskset -c 0 bin/ruby-flow-bench
```

The benchmark validates complete input names and types after every timed
batch, and checks source-index counts. Cold clears result caches; warm
primes the extractor before timing. Eligible results reuse the cache.
Cache lookup precedes candidate filtering, including for empty results.
Rack contexts reuse a precomputed options hash; handler shadows retain
separate cache identities. Each returned array is independently owned. GC bytes measure allocations, not retained heap or RSS.
Timing assertions are deliberately absent from regression specs.

Final comparisons use Crystal 1.22.0 on one Linux host with a four-CPU quota
and a 16 GiB memory limit. Four fresh process pairs alternate baseline/branch
and branch/baseline. Each process measures 64 handlers and five trials; the
reported values are medians of the four process medians. Measurements run
without concurrent compilation or tests. Both binaries are pinned to CPU 0
(an allowed CPU on this host), retaining two GC markers. This reduces CPU
migration effects but does not eliminate shared-host or GC variance.
Cold clears extraction-result
caches, while grammar/type-name caches and OS caches may remain warm.
Native peak RSS is sampled from `/proc` for each benchmark process across
all workloads; it is not a CLI scan measurement.

Intermediate experiments exposed indexing and warm-cache tradeoffs. The
index collector retains native type lookup; shared input-provenance helpers
reuse cached type names to avoid repeated allocations. Candidate filtering
runs only after a cache miss. Reusable Rack context hashes reduce repeated
options work without scanning source text on cache hits. Review checks cover
each input root, result ownership, unrelated substrings, and handler shadows.

## Validation

- Numbered corpus: baseline 79 failures / 26 passing controls; branch 105 passes.
- Added unit examples: 145 (105 numbered + 40 supplemental review checks).
- Final Ruby/Roda parser selection (`aa9fae4e7`): 411 examples, zero failures/errors.
- Full local suite: `NOIR_SPEC_JOBS=1 just test-compact` at `dd1d620cb`, before
  the final stream-description, performance, and modifier follow-ups: 48,295 runner + 2,570 component +
  13,774 core examples = 64,639, zero failures/errors/pending.
- The final follow-ups were checked by the 411-example parser selection,
  full lint, and a fresh compact CLI build.
- Fresh CLI at `aa9fae4e7`: four Ruby fixtures match exactly seven routes and
  20 fields; Crystal smoke returns 136 endpoints as valid JSON, with no stderr.
- Final `just check`: zero issues. `git diff --check`
  is clean.

The local host uses the repository's documented compact compiler and suite
partitions. The PR's standard CI checks the final merge tree with current main.

## Measured results

Compared code: `c0932b9b6` → `292765800`. Times are milliseconds;
negative time deltas are faster. Allocation deltas refer to GC bytes.
The final modifier-guard correctness follow-up is not included in this
measurement revision; modifier declarations are absent from these workloads.

| Workload | Cache | Baseline ms | Branch ms | Time Δ | Baseline GC bytes | Branch GC bytes | Allocation Δ |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| mixed | cold | 3.570 | 3.808 | +6.7% | 232,256 | 208,232 | -10.3% |
| mixed | warm | 0.012 | 0.009 | -26.9% | 6,176 | 6,240 | +1.0% |
| branches | cold | 185.580 | 187.751 | +1.2% | 4,643,272 | 1,957,752 | -57.8% |
| branches | warm | 0.091 | 0.089 | -2.1% | 6,280 | 6,976 | +11.1% |
| wide | cold | 442.641 | 552.907 | +24.9% | 2,167,360 | 2,172,376 | +0.2% |
| wide | warm | 0.254 | 0.231 | -9.0% | 6,528 | 5,744 | -12.0% |
| duplicates | cold | 769.622 | 775.200 | +0.7% | 21,134,656 | 8,307,728 | -60.7% |
| duplicates | warm | 0.225 | 0.221 | -1.9% | 5,824 | 6,384 | +9.6% |
| accessors | cold | 900.568 | 1050.993 | +16.7% | 20,144,832 | 10,362,360 | -48.6% |
| accessors | warm | 0.341 | 0.291 | -14.8% | 6,208 | 5,600 | -9.8% |
| no_inputs | cold | 4.654 | 3.260 | -30.0% | 13,552 | 3,936 | -71.0% |
| no_inputs | warm | 0.082 | 0.074 | -9.6% | 576 | 576 | +0.0% |
| source_index | cold | 11.172 | 8.831 | -21.0% | 711,584 | 673,344 | -5.4% |

Baseline native peak RSS: 11,804–13,780 KiB; median 12,580 KiB.
Branch native peak RSS: 10,480–10,784 KiB; median 10,728 KiB.
RSS median change: -14.7%.

This is not a uniform throughput improvement. Cold wide-local handlers and
repeated accessors were slower by 24.9% and 16.7% respectively; mixed cold
handlers were slower by 6.7%. Input-free and indexing paths improved, as did
all measured warm-cache times. Cold branch-heavy, duplicate and accessor
allocations fell substantially; a few allocation rows increased slightly.
These synthetic results do not establish whole-scan speedups or universal
memory savings. Shared-host and collector variance remain relevant even with
CPU affinity. All timed runs passed their full semantic checks.
