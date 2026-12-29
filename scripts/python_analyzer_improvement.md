# Python analyzer improvement rounds

Base: `b2455969bbd52ed26faa7473c685966790aabf50`, fetched from `origin/main`
before creating `improve/python-analyzer-30-rounds`.

Each round below covers a separate behavior, resource change or validation
step. Related rounds share focused test runs. All discovery remains static;
fixture Python code is never executed to infer endpoints.

| Round | Change or investigation | Evidence |
| --- | --- | --- |
| 1 | Establish latest-main ancestry and preserve original parser modules and release benchmark binaries. | Original request/index specs: 69 examples, no failures. New initial regressions: 25 examples, 25 failures on the base. |
| 2 | Omit request reads and getters from inactive branches. | Inactive query and header regression. |
| 3 | Do not introduce mapping aliases from inactive assignments. | Read following an `if False` assignment stays unresolved. |
| 4 | Let a definite `if True` assignment replace an earlier mapping. | Cleared mapping does not produce a query field. |
| 5 | Evaluate literal `not` conditions with a bounded recursion depth. | True/false negation regression; unknown conditions remain unknown. |
| 6 | Skip unreachable short-circuit operands. | `False and`, `True or`, and a reachable positive control. |
| 7 | Apply definitely executed short-circuit assignments. | `True and (values := {})` kills the earlier alias. |
| 8 | Retain both possible mapping types from an unknown conditional expression. | Query/header alternatives are both reported for the same key. |
| 9 | Normalize the selected value of a constant conditional expression. | A query alternative is followed and a local dictionary stays local. |
| 10 | Exclude reads in inactive conditional-expression arms. | Constant conditional returns only the reachable key. |
| 11 | Invalidate aliases after augmented rebinding. | An augmented mapping variable no longer produces stale fields. |
| 12 | Invalidate aliases overwritten by imports. | An imported local object does not inherit request provenance. |
| 13 | Invalidate deleted aliases while retaining reads used to compute delete operands. | Nested query read retained; later alias read excluded. |
| 14 | Bind function names after evaluating defaults. | Default expression reads the old mapping; subsequent uses see the function. |
| 15 | Invalidate aliases overwritten by classes. | Class declaration does not retain a mapping binding. |
| 16 | Treat future function-local writes as local throughout that function. | Early local read does not borrow a module mapping. |
| 17 | Let nested request parameters shadow an enclosing request. | Outer handler field retained, nested local field excluded. |
| 18 | Skip class namespaces when inheriting method bindings. | Unqualified method read uses the module mapping, not a class attribute. |
| 19 | Give lambdas their own lexical scopes and parameters. | Shadowed and free-variable cases; same-line lambdas have distinct IDs. |
| 20 | Evaluate lambda defaults in the enclosing scope. | Default read retained, local parameter read excluded. |
| 21 | Hide loop targets inside their bodies and merge the zero-iteration alternative afterward. | Loop-body local read excluded, outer mapping retained. |
| 22 | Invalidate context-manager targets after reading their input expressions. | Manager input retained; bound local read excluded. |
| 23 | Hide exception targets inside handlers. | Try-body mapping read retained; exception-object read excluded. |
| 24 | Invalidate every nested destructuring target. | Nested tuple does not leave a stale mapping alias. |
| 25 | Isolate comprehension targets and evaluate the first iterable outside that scope. | List, dictionary and generator regressions; outer mapping preserved. |
| 26 | Restrict forwarded helper extraction to its selected function. | An uncalled nested getter does not introduce a header. |
| 27 | Index binding candidates by lexical scope and name, retaining offsets rather than large record copies. Store duplicate sites separately from the common single-site case. | Small and indexed lookup paths produce identical branch, shadowing and rebinding results. |
| 28 | Compare branch arms without allocating branch-path arrays per candidate; avoid splitting bare import names. | Binding lookup benchmark and branch-resolution controls. |
| 29 | Model `import package.module` as a root binding and preserve explicit aliases. | Both qualified and aliased imports resolve to the same target. |
| 30 | Check language-scope boundary controls. | Global/nonlocal declarations, comprehension iterables, lambda request parameters, nested loops, write targets, inactive body helpers, forwarded comprehensions and zero-iteration `for ... else`. |
| 31 | Preserve implicit request bindings when a loop may execute zero times. | Review regression first failed, then passed after resolving the saved binding at entry. |
| 32 | Hide conditional context-manager targets inside the body and merge the skipped alternative afterward. | Review regression checks manager evaluation, local binding and the subsequent read. |
| 33 | Ignore unreachable returns when identifying unique factory return calls. | Both bare and valued inactive returns preserve the reachable factory. |
| 34 | Avoid eager auxiliary scope tables and intermediate single-name arrays; pre-size per-scope symbol tables. Keep the cached-state path small and mark exceptional child traversal while recording nodes. | Release allocation comparison; small handlers retain the linear path. |
| 35 | Preserve comprehension walrus bindings in their containing function while evaluating their RHS in the comprehension. | Positive escaping-alias regression and a negative shadowed-RHS control. |
| 36 | Keep positional-rest and keyword-rest parameters distinct from framework request parameters. | Both rest-parameter forms hide the request object. |
| 37 | Verify behavior through actual framework detection and endpoint/parameter extraction. Adapt aiohttp graph lookup to expression scopes and their shadowing parameters. | New five-endpoint Flask fixture, graph scope controls and the complete Python functional corpus. |
| 38 | Compare release performance and allocation counts against the original source. | Same benchmark sources, flags, inputs and semantic counters; alternating processes. |
| 39 | Check project-wide compatibility. | Complete build, test suite, formatting/lint and CLI smoke scan. |
| 40 | Review the final consumers of callable scope metadata. | Reproduce missing AppBuilder fields in module/imported/self helper calls made inside comprehensions. |
| 41 | Follow AppBuilder helpers in the enclosing callable while respecting comprehension targets that hide the parser or `self`. | Two additional exposed endpoints and inherited-view controls cover positive forwarding and local shadowing. |
| 42 | Repeat final integration checks, self-review and publication checks. | Full build, suite, lint, strict CLI scans and PR CI gate the merge. |

The final focused parser/graph group passes 121 examples, including 52 new
regression/control examples and 69 existing examples. Replaying the same 52 new
examples against the original modules produces 41 failures and 11 passing
controls. The original 25 failing cases all pass.
This demonstrates specific FP/FN corrections; it is not a measured global
false-positive or false-negative rate.

## Representation and limits

Source records own their text. No native AST node escapes its parse callback.
Lambda and comprehension scope IDs are negative and separate from named
handler rows. Per-extraction request states and branch snapshots are local;
the shared index retains only source-derived lookup tables. Lazy symbol and
local-name table publication uses the existing cache mutex. The source-index
cache retains its existing 4,096-entry cap and scan-reset hook.

Binding lookup keeps the linear path below 32 source bindings. Larger modules
build lazily allocated per-scope name tables. Single sites contain small
kind/index offsets; only repeated names need a separate site list. This adds retained lookup state
only to indexes that need it; it is not a bound on source-file size. The
analysis remains conservative for unknown control flow and does not execute
helpers or attempt full Python interpretation.

## Release measurements

Crystal 1.22.0 / LLVM 22.1.3, Linux x86-64. Both revisions use `--release
--no-debug --link-flags=-Wl,--no-export-dynamic`, built through
`scripts/compile_gate.sh`. The original benchmark binaries were built before
the parser changes. `benchmark_python_bindings.cr` is identical in both builds.
The request workload uses the existing `benchmark_python_request_fields.cr`.

Four pairs of fresh processes alternate baseline/branch order, with seven
samples per process and no concurrent builds or tests. Each table entry is the
median of the four process medians. Binding resolution includes the first
lazy-table construction. Field extraction measures both cold and pre-indexed
source caches; request states are always fresh. Every sample checks its semantic
counter: 2,000 or 4,000 resolved bindings and 3,000 request fields.

| Workload | Base ms | Branch ms | Base GC bytes | Branch GC bytes | Base peak KiB | Branch peak KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 2,000 bindings | 52.270 | 0.892 | 802,032 | 725,672 | 13,844 | 13,978 |
| 4,000 bindings | 269.608 | 2.350 | 1,568,320 | 1,412,592 | 25,456 | 25,436 |
| 1,000 field handlers, cold | 85.462 | 81.276 | 8,464,544 | 8,512,440 | 15,068 | 15,242 |
| 1,000 field handlers, pre-indexed | 1.959 | 1.776 | 750,592 | 751,960 | 15,068 | 15,242 |

Binding lookup time falls 98.3% at 2,000 bindings and 99.1% at 4,000, with
9.5-9.9% fewer GC-allocated bytes. Request-field timings are close and vary
between runs. The added scope metadata increases cold field-workload
allocations by 0.6%; pre-indexed allocations increase by 0.2%. Peak process RSS
is approximately unchanged. Allocation reduction is not an equivalent retained
memory reduction, and these workloads do not measure whole-project scan speed.

To reproduce, put the unchanged benchmark script at the same relative path in
both checkouts, compile with the flags above, then alternate:

```sh
tmp/python-bindings 2000 7
tmp/python-bindings 4000 7
tmp/python-fields 1000 7
```

## Final validation

All final checks use the completed implementation, including AppBuilder
comprehension forwarding and its shadowing controls.

- `just build`: passes with the repository's Linux link flags.
- Focused parser/graph specs: 121 examples, no failures or errors.
- Original-source replay of the same 52 new examples: 41 failures, 11 controls
  pass. All three original parser modules were compared byte-for-byte with
  the fetched base commit.
- Python functional count checks: 484 examples, no failures or errors.
- Complete `just test`: 13,434 unit examples and 43,706 functional examples;
  57,140 total, no failures, errors or pending examples. Execution uses
  `NOIR_SPEC_JOBS=1` and a temporary directory outside the repository under
  `/workspace/scratch`, preserving Git/project-root boundary assumptions.
- `just check`: formatting passes and Ameba reports no files with issues.
- Strict CLI scans match all 60 aiohttp sub-app routes, all five new Flask
  parameter sets, and AppBuilder module/imported/self helper fields and their
  shadowing controls. No analyzer coverage errors are reported.
- The prescribed Crystal-fixture CLI smoke scan passes in strict mode:
  136 endpoints, no analyzer errors.
- Final self-review checks event evaluation order, lexical shadowing,
  source-derived cache ownership, small/indexed lookup equivalence and scope
  metadata consumers. No unresolved findings remain in the reviewed change.

The complete suite was repeated after the final AppBuilder compatibility fix.
PR checks are verified against the published head before merging.

## Follow-up on request paths and Starlette

Rounds 43–82 start from `0a7e0cdda1bfcd79680501530a9677bc4a0cfba3`
on `origin/main` after the first series was merged. They use the shared
Python source index and request extractor. The new examples in
`python_request_paths_spec.cr` use exact ordered field lists. The framework
fixtures check endpoint and parameter sets. Related changes share test runs.

| Round | Change or investigation | Check |
| --- | --- | --- |
| 43 | Replay the initial branch, exit and key regressions before editing the parser. | 21 failures in 27 new examples. |
| 44 | Isolate the first arm from the unmatched path. | A new alias in the first arm stays local to it. |
| 45 | Distinguish writes guaranteed inside an arm from uncertain route bindings. | Replacing a query map with headers yields one header. |
| 46 | Remove obsolete aliases after exhaustive replacement. | Both branches overwrite the same variable with local data. |
| 47 | Union the final values of live arms. | Intermediate mappings and an overwritten cookie binding disappear. |
| 48 | Recover an implicit reader when a branch can be skipped. | The reader is hidden in the branch and live afterward. |
| 49 | Isolate nested decisions. | An inner query replacement cannot affect its outer sibling. |
| 50 | Evaluate elif guards on the unmatched path. | The guard reads a query key and the join retains header and cookie types. |
| 51 | Respect a constant-true elif. | No spurious fallthrough or inactive else. |
| 52 | Preserve an unmatched path without an else. | An earlier query binding can survive two skipped replacements. |
| 53 | Apply imports within their arm. | Imported objects have no inherited query fields. |
| 54 | Apply declarations within their arm. | A class hides an alias only where defined. |
| 55 | Invalidate unpacked assignment targets within their arm. | A tuple write hides the alias until the join. |
| 56 | Check zero-iteration and short-circuit alternatives inside an arm. | Both controls keep the skipped write possible. |
| 57 | Stop reading after a direct return. | Return operands remain visible. |
| 58 | Stop reading after a raise. | Constructor inputs survive, later getters disappear. |
| 59 | Recognize bare break and continue. | Both end the loop body without ending the enclosing block. |
| 60 | Keep finally traversal independent of a returning try block. | Return and cleanup reads survive. |
| 61 | Evaluate while guards and exclude a definitely skipped body. | Literal, negated and unknown guards plus loop else. |
| 62 | Resolve membership through a zero-argument keys view. | Direct and negated membership on copied mappings. |
| 63 | Check non-key views. | Values, items and argument-taking calls produce no fields. |
| 64 | Inspect top-level subscript separators. | Tuple keys and trailing commas cannot create string fields. |
| 65 | Retain nested reads inside composite keys. | A header read survives while the outer tuple is excluded. |
| 66 | Check multiline keys with comments. | A comma in a comment has no effect. |
| 67 | Replay Starlette and FastMCP handlers with the original CLI. | Incorrect earlier and later JSON fields, missing aliases and inactive reads. |
| 68 | Share ordered request extraction across the two adapters. | Starlette ordered payload and FastMCP webhook fixtures. |
| 69 | Track custom request names and their aliases. | Query list, cookie and header reads on the same endpoint. |
| 70 | Restrict Starlette to the handler argument and self.request. | A foreign receiver and a rebound argument stay local. |
| 71 | Retain opt-in body markers alongside named fields. | Inline awaited JSON and form reads, including form options. |
| 72 | Track a form context manager's direct target. | An async upload retains its file field. |
| 73 | Drop returning and raising alternatives from joins. | Early returns and a raising else cannot taint a later query. |
| 74 | Propagate complete branch exits through enclosing blocks. | An exhaustive exit chain suppresses dead reads, an inner function does not. |
| 75 | Carry guard assignments into the remaining path. | An elif named expression reaches its own body and its else. |
| 76 | Accumulate completed arms into one result per chain. | A 500-elif case preserves the field types and order. |
| 77 | Avoid the scope hash on single-scope extractions. | Nested scopes and forwarded helpers retain isolated bindings. |
| 78 | Reuse call data for invoked attributes and size argument arrays from syntax. | Wrapped literals, comments and keyword arguments. |
| 79 | Reuse the configured receiver, splitting on the last ASCII separator by byte offset. | Unicode identifiers, qualified accessors and prefix controls. |
| 80 | Handle a standalone handler body as a block. | A field after the return disappears even without a def wrapper. |
| 81 | Review the distinction between guarded declarations and guarded bodies. | A conditionally declared factory keeps a certain local assignment and unique return, while its registration remains conditional. |
| 82 | Compare release builds and validate the integrated change. | Baseline replay, strict CLI comparisons, full tests and lint. |

The branch stack is per extraction. Each unknown guard snapshots the current
scope. Completed alternatives are combined as the chain advances, so a wide
elif chain does not retain a snapshot per sibling. This still costs work
proportional to the live scope per split. Loop iteration counts, exceptions
and dynamically computed keys remain conservative. The regression counts
measure these specific examples, without estimating a project-wide error rate.

### Follow-up measurements

The unchanged `scripts/benchmark_python_request_fields.cr` ran with 1,000
handlers and seven samples per process. Both binaries used Crystal 1.22.0,
`--release --no-debug --link-flags=-Wl,--no-export-dynamic` and the compile
gate. Eight pairs of fresh processes alternated order on the same Linux CPU
(`taskset -c 2`) without concurrent builds or tests. Every sample produced
3,000 fields. Values are medians of per-process medians.

| Request workload | Base ms | Branch ms | Base GC bytes | Branch GC bytes |
| --- | ---: | ---: | ---: | ---: |
| Cold | 75.562 | 75.739 | 8,512,456 | 7,472,440 |
| Pre-indexed | 1.715 | 1.547 | 751,808 | 416,032 |

Pre-indexed extraction took 9.8% less time. Cold time varied between runs
and was roughly flat (+0.2%). GC allocation fell 12.2% cold and 44.7%
pre-indexed. Median process peak RSS across both phases was 15,332 KiB
on the base and 15,386 KiB on the branch. These are isolated request
workloads, so overall scan speed and retained memory may differ.

### Follow-up checks

The 43 new parser examples gave 27 failures and 16 passes when replayed
against byte-identical copies of the two original parser modules. All 43
pass with the new code. The focused run including existing request,
binding and aiohttp graph checks passes 154 examples.

- The final `just build` and `just check` pass. Python fixture count checks
  pass 486 examples. The complete serial `just test` passes 13,477 unit and
  43,740 functional examples (57,217 total, zero pending). On an earlier
  run the C dispatcher timing ratio exceeded its threshold. It passed three
  isolated runs and the full rerun with the same binary and threshold.
- Strict CLI output matches 24 endpoints across Starlette request flow,
  Starlette multivalue, FastMCP and Flask request flow, including exact
  field names and types. The Crystal fixture smoke scan reports 136 endpoints.
- A separate generated Starlette scan covers all 125 combinations of three
  arms (if, elif, else) with five choices per arm (query, header, cookie,
  empty map, early return). It matches the expected field sets inside the
  arms and after the join for all 125 endpoints.

## Mapping expressions and read-only guards

Rounds 83–122 use `a05a899b7259bce93477b439c423198c5e89c524`,
the tip of `origin/main` when this series started. Related cases share
focused runs in `python_mapping_expressions_spec.cr`. Replaying its 49
examples against the original source index and request extractor produced
34 failures and 15 passing controls. All 49 now pass.

| Round | Change or investigation | Evidence |
| --- | --- | --- |
| 83 | Establish the expression baseline. | The first 24 of 30 cases fail on the original parser. |
| 84 | Follow a conditional expression directly under a subscript. | Both query and header fields survive. |
| 85 | Resolve inline choices against aliases at the read site. | A get call sees both mappings. |
| 86 | Follow nested ternaries in assignments. | A third cookie mapping is retained. |
| 87 | Resolve both operands of an unknown or expression. | Direct fallback lookup returns two field types. |
| 88 | Preserve a request mapping after a local fallback. | An unknown default cannot hide the query alternative. |
| 89 | Follow chained fallbacks. | Three possible sources preserve source order. |
| 90 | Handle an and expression under an empty fallback. | A guarded query read is retained. |
| 91 | Select the right operand of a true and expression. | The query key survives. |
| 92 | Select the fallback after None. | The header key survives. |
| 93 | Exclude unreachable qualified mappings. | `True or ...` and `False and ...` both exclude ghost fields. |
| 94 | Check qualified receiver boundaries. | Comparisons and negation ending in a request attribute cannot supply a mapping. |
| 95 | Apply alternatives to membership. | Both direct membership and a negated keys view retain the possible types. |
| 96 | Follow copies of alternative mappings. | Both types survive a shallow copy. |
| 97 | Follow conversions with keyword options. | A to_dict call with flat disabled preserves both mappings. |
| 98 | Separate a mapping from the result of its getter. | Only the outer key survives. |
| 99 | Distinguish a request alias from its copy. | A fallback request is live, a copied request is not promoted. |
| 100 | Follow awaited body factories in a conditional. | A decoder option does not hide the JSON type. |
| 101 | Deduplicate repeated sources. | Repeated query alternatives yield one field. |
| 102 | Preserve aliases at assignment time. | Later reassignment cannot rewrite a previous fallback. |
| 103 | Filter constant inner alternatives. | A dead cookie branch is excluded. |
| 104 | Retain a read in the condition itself. | Both the mode cookie and query key are present. |
| 105 | Check false positives from text and unrelated factories. | String examples and wrapper results remain local. |
| 106 | Separate expression sites on the same line. | No options leak to another read or alias. |
| 107 | Evaluate empty and nonempty literal containers. | Empty containers with `and` and a nonempty one with `or` skip the right operand. |
| 108 | Keep unpack-only container truth unknown. | Dictionary and iterable splats preserve possible fallbacks. |
| 109 | Evaluate decimal integer and constant string truth. | Zero, one, empty, escaped and adjacent text cases. |
| 110 | Leave formatted string truth unresolved. | An interpolated string can still reach its fallback. |
| 111 | Check repeated extraction on the same cached input. | Changing the attribute table changes the output independently. |
| 112 | Check copy and conversion chains. | An unexpected copy argument blocks propagation. |
| 113 | Resolve helper inputs within the supplied bindings. | Forwarded and direct mappings coexist. |
| 114 | Remove redundant branch events for read-only decisions. | Nested guards keep reads in order without a split event. |
| 115 | Check surrounding writes and invalidations. | Outer assignment, deletion, named expression and declaration controls. |
| 116 | Reuse grammar symbol names during Python indexing. | Lookup agrees with the ordinary API on valid and recovered syntax. |
| 117 | Resolve frequent field IDs once from the active grammar. | Field lookup agrees for both present and missing fields. |
| 118 | Skip plain string contents and simple attribute leaves. | Existing interpolated string and nested receiver checks stay green. |
| 119 | Compare the two grammar APIs across all Python fixtures. | 1,017 files, 100,449 named nodes and 904,041 field comparisons, no discrepancies. |
| 120 | Exercise actual Flask endpoint extraction. | Four additional routes cover fallback, inline, conversion and dead fields. |
| 121 | Measure the original short handlers and a new guard-heavy workload. | Release comparison below. |
| 122 | Review compatibility and integration. | Parser replay, strict CLI, build, tests, formatting and lint. |

The source index stores alternatives only for affected reads and assignments.
It never caches native tree nodes. Expression descent is bounded at 32 levels.
Unknown conditions can contribute several field types. Qualified implicit
receivers use dotted names. Computed receivers and dynamic keys can remain
unresolved. Overall FP/FN rates remain unmeasured.

### Release comparison for rounds 83–122

Use the same scripts on both revisions with the Crystal 1.22.0 release flags
above. The guard workload creates one handler with 500 aliases followed by
500 read-only conditions. A split previously copied all 500 bindings for each
guard. The new index omits those snapshots while retaining the reads.

```sh
scripts/compile_gate.sh crystal build scripts/benchmark_python_request_fields.cr --release --no-debug --link-flags=-Wl,--no-export-dynamic -o tmp/fields
scripts/compile_gate.sh crystal build scripts/benchmark_python_guards.cr --release --no-debug --link-flags=-Wl,--no-export-dynamic -o tmp/guards
taskset -c 2 tmp/fields 1000 7
taskset -c 2 tmp/guards 500 7
```

Eight pairs of fresh processes alternated order on one core without concurrent
builds or tests. Results are medians of process medians. Every sample returned
3,000 fields for the short handlers or 500 fields for the guard workload.

| Workload | Base ms | Branch ms | Base GC bytes | Branch GC bytes |
| --- | ---: | ---: | ---: | ---: |
| Short handlers, cold | 65.387 | 58.803 | 7,472,384 | 6,064,640 |
| Short handlers, pre-indexed | 1.345 | 0.920 | 415,776 | 415,792 |
| Read-only guards, cold | 34.822 | 11.598 | 8,721,040 | 1,119,920 |
| Read-only guards, pre-indexed | 22.359 | 0.104 | 7,330,896 | 114,400 |

Cold time fell 10.1% on short handlers and 66.7% on read-only guards.
Cold GC allocations fell 18.8% and 87.2% respectively. Median process peak
RSS was similar (15,454 vs 15,490 KiB on short handlers and 11,520 KiB on
both guard runs). Pre-indexed short-handler allocations were effectively flat.
The guard workload isolates one scaling problem. Files with writes still
require branch state, and these timings do not describe a whole project scan.

### Integration checks for rounds 83–122

- The focused run passed 205 examples, including 49 expression and guard
  cases and two grammar lookup checks. The original parser replay excludes
  the two checks that require the new grammar API.
- Strict CLI comparisons matched 29 endpoints across four fixtures,
  125 generated Starlette cases and 350 generated Flask method/route pairs.
  The Flask comparison covers five mapping sources, seven expression forms
  and both GET and POST. The converted form field appears only on POST,
  following the engine's method filter. The Crystal smoke scan found 136 endpoints.
- `just build`, `just check`, 486 Python fixture count checks and the complete
  serial `just test` passed. The full run had 13,625 unit and 43,811 functional
  examples, with no failures, errors or pending examples.

## Request keys, dictionary copies and single writes

Rounds 123–172 start from `1317c6360`. The initial 50 examples in
`python_key_flow_spec.cr` produced 29 failures and 21 passes on that revision.
The first six failed both in isolation and in the Flask CLI fixture. Five
routes lacked inputs and the sixth reported a server-assigned value.

| Round | Check | Expected behavior |
| --- | --- | --- |
| 123 | Reproduce the local getter case. | A variable bound to "limit" gives one query key. |
| 124 | Replay dict construction. | The page key survives conversion. |
| 125 | Replay dictionary unpacking. | The page key survives a splat. |
| 126 | Replay parallel assignment. | The two fields retain different origins. |
| 127 | Replay a loop with an early return. | Both sort and limit are possible. |
| 128 | Replay a fixed write to a copy. | The server key disappears. |
| 129 | Separate named keys from the public literal read list. | Other adapters cannot mistake variable names for inputs. |
| 130 | Check aliases and later rebinding. | A saved alias retains the old key. |
| 131 | Resolve keyword calls. | The getter accepts key by name. |
| 132 | Exercise negated membership on a keys view. | The header key is retained. |
| 133 | Decode adjacent string literals. | One complete header name is emitted. |
| 134 | Reject unknown names. | Getter, membership and subscript reads stay empty. |
| 135 | Replace and delete a key. | Neither path reuses a stale literal. |
| 136 | Distinguish text from mapping provenance. | A string spelling request.args cannot act as a mapping. |
| 137 | Join assignments across branches. | Both live key alternatives survive. |
| 138 | Drop assignments from a returning arm. | Only the reachable key survives. |
| 139 | Check lexical shadowing. | A nested parameter hides the outer key. |
| 140 | Exercise unsupported key expressions. | Bytes, interpolation and tuple indices stay unresolved. |
| 141 | Combine variable keys and mapping alternatives. | Both query and header carry the same key. |
| 142 | Read an inline constructor. | A header survives dict conversion. |
| 143 | Shadow dict with a variable and a parameter. | Neither call inherits built-in behavior. |
| 144 | Test non-source arguments. | Keyword values and extra positional arguments give no fields. |
| 145 | Copy a getter result. | Only the parent key is visible. |
| 146 | Apply keyword overrides. | A fixed key disappears and a sibling remains. |
| 147 | Use a keyword splat. | Its mapping is a source. |
| 148 | Store a mapping in a plain pair. | It cannot supply outer keys. |
| 149 | Merge two splats. | Both request types survive. |
| 150 | Check literal pair order. | A later pair hides a key and a later splat can restore it. |
| 151 | Read a dictionary display inline. | No intermediate variable is required. |
| 152 | Swap two mappings. | Both RHS values are resolved before either binding changes. |
| 153 | Vary target and source delimiters. | Parenthesized targets accept a list source. |
| 154 | Unpack a mapping and a string together. | The mapping accepts the corresponding key. |
| 155 | Check mismatched and starred assignments. | No positional source is guessed. |
| 156 | Iterate a list containing duplicates. | Each distinct key is reported once. |
| 157 | Reuse an outer loop variable. | The nonempty iterable hides its old value. |
| 158 | Check unknown iterables and tuple targets. | Neither synthesizes string keys. |
| 159 | Bound loop expansion. | A 65-item iterable is left unresolved as a whole. |
| 160 | Compare the copy with its origin and siblings. | A fixed key affects only its copy. |
| 161 | Evaluate a write RHS before excluding the key. | An earlier input read is retained. |
| 162 | Compare conditional and exhaustive replacement. | Only replacement on every live arm hides a key. |
| 163 | Write through an alias. | All direct aliases observe the write. |
| 164 | Copy an existing copy. | The second copy has independent identity. |
| 165 | Rebind a copy or write an unknown key. | Neither suppresses a later valid field. |
| 166 | Apply the same rule to to_dict. | Converted mappings respect key writes. |
| 167 | Reuse Python grammar symbols for literal decoding. | Ordinary, prefixed and concatenated keys remain distinct. |
| 168 | Save one binding in a simple guard. | The arm sees the new type and the join sees both. |
| 169 | Check else, exit and nested branches. | Complex control flow retains the general snapshot path. |
| 170 | Compare exact endpoint fields. | Flask fixtures and generated Flask and Starlette handlers. |
| 171 | Measure release builds. | Compare cold and pre-indexed time, GC bytes and process peak RSS. |
| 172 | Review the changes and run the integration suite. | Check build, tests, lint and CLI smoke results. |

The key analysis handles local strings and literal loops of up to 64 items.
It does not evaluate runtime expressions. Parallel binding requires fixed,
flat patterns. Tracking of overrides covers literal subscript writes on named
copies and explicit keys in constructors. Calls to arbitrary mutating helpers,
correlated branch conditions and the precise last iteration can remain
unresolved. The regression counts describe selected cases, not overall rates.

### Release comparison for rounds 123–172

Build both revisions using this revision's benchmark scripts, Crystal 1.22.0
and the flags below. Each of eight pairs alternated the order of the two
binaries on one CPU. The table gives medians across the eight process medians
of seven samples. Every sample returned 3,000 fields for the short handlers
or 500 fields for the guard workloads. Cold samples include parsing.

```sh
scripts/compile_gate.sh crystal build scripts/benchmark_python_request_fields.cr --release --no-debug --link-flags=-Wl,--no-export-dynamic -o tmp/fields
scripts/compile_gate.sh crystal build scripts/benchmark_python_guards.cr --release --no-debug --link-flags=-Wl,--no-export-dynamic -o tmp/guards
taskset -c 2 tmp/fields 1000 7
taskset -c 2 tmp/guards 500 7
taskset -c 2 tmp/guards 500 7 write
```

| Workload | Base ms | Branch ms | Base GC bytes | Branch GC bytes |
| --- | ---: | ---: | ---: | ---: |
| Short handlers, cold | 63.107 | 59.818 | 6,064,464 | 5,760,360 |
| Short handlers, pre-indexed | 1.146 | 1.106 | 415,592 | 417,504 |
| Read-only guards, cold | 12.007 | 11.762 | 1,117,424 | 1,060,800 |
| Read-only guards, pre-indexed | 0.107 | 0.112 | 114,432 | 113,496 |
| Single-write guards, cold | 39.083 | 16.104 | 8,576,656 | 1,303,680 |
| Single-write guards, pre-indexed | 25.478 | 0.183 | 7,330,808 | 113,568 |

The write workload rebinds one local in each of 500 branches with 500
aliases in scope. Avoiding a whole-scope snapshot cut cold time by 58.8%
and GC allocation by 84.8%. Short handlers took 5.2% less cold time and
allocated 5.0% fewer bytes. Their pre-indexed allocations rose 0.46%.
Pre-indexed read-only guards took about 5 microseconds more. Small timing
differences varied between runs.

Median process peak RSS (Linux wait4) rose from 15,308 to 15,690 KiB for
short handlers and stayed at 11,520 KiB for both guard workloads. Median
process CPU time (user plus system across both modes and setup) changed
from 0.977 to 0.929 s, 0.179 to 0.176 s and 0.612 to 0.264 s respectively.
These isolated results do not measure whole-project performance.

### CLI validation for rounds 123–172

The strict CLI matched all 16 Flask fixture endpoints. Generated POST
handlers used each ordered pair from four Flask or three Starlette mapping
sources with ten read, write, unpacking and branch patterns per pair. All
160 Flask and 90 Starlette routes matched their expected field names and
types. A separate comparison of 512 Flask routes (four sources or local
values in three positions and eight branch shapes) found no change to
existing literal reads. Both Crystal smoke scans returned 136 endpoints.

The final run passed all 57 new unit examples, 486 Python fixture count
checks and the full serial suite (13,794 unit and 43,882 functional examples,
zero failures, errors or pending examples). Build, formatting and lint passed.

## Flask helper inputs and dictionary mutations

Rounds 173–222 use `be8950a73` as the baseline. Run both executables from
the same checkout with the same fixtures. The scorer needs Python 3 and
PyYAML. It prints per-fixture differences and separate micro-averages for
existing examples and the new Flask regression cases.

```sh
python3 scripts/evaluate_python_inputs.py /path/to/baseline/noir
python3 scripts/evaluate_python_inputs.py bin/noir
python3 -m unittest scripts.tests.test_evaluate_python_inputs
```

Route identity uses the fixture, method and URL. Field identity also
includes the name and type. A wrong type costs one false positive and one
false negative. Each identity counts once. Only YAML fixtures with an
explicit parameter list on every endpoint and a matching declared endpoint
count qualify. An omitted list has unknown expectations. An empty list
explicitly expects no fields. The scanner runs in strict mode with each
fixture's base paths. The scorer counts missing routes even when no fields
are expected, and rejects scan errors.

| Round | Investigation | Check |
| --- | --- | --- |
| 173 | Inventory explicit Python labels. | Separate fully specified examples from partial expectations. |
| 174 | Define route identity. | Keep different verbs on the same path distinct. |
| 175 | Define field identity. | Separate input types and deduplicate repeated reads. |
| 176 | Compare omitted and empty parameter lists. | Only explicit empty lists count as negatives. |
| 177 | Check score arithmetic. | Test precision, recall, F1 and empty denominators. |
| 178 | Check the multi-service Masonite case. | Pass each service base separately to preserve controller resolution. |
| 179 | Replay existing labels. | Establish the 38-fixture control group. |
| 180 | Create helper and mutation examples. | Freeze the expected inputs of 35 Flask routes. |
| 181 | Reproduce misses on the baseline. | 21 absent fields. |
| 182 | Reproduce extra fields on the baseline. | Nine unexpected fields. |
| 183 | Pass a query mapping positionally. | The search term is visible. |
| 184 | Pass a form mapping by keyword. | The POST field retains form provenance. |
| 185 | Pass an alias. | The original query source survives. |
| 186 | Call a helper twice with different mappings. | Both header and query reads survive. |
| 187 | Reorder keyword arguments. | Bind names independently of argument position. |
| 188 | Pass a local key. | Resolve its value at the call site. |
| 189 | Pass a JSON factory result. | Decoder options preserve the body mapping. |
| 190 | Trace a wrapper into another file. | Keep both bindings through two calls. |
| 191 | Follow a directly imported function. | The session cookie is visible. |
| 192 | Resolve an imported constant alias. | Report the declared header name. |
| 193 | Resolve an in-module constant. | The query field uses the constant value. |
| 194 | Pass an imported key and mapping. | The callee gets the caller's constant. |
| 195 | Shadow a constant locally. | A parameter or local hides the outer value. |
| 196 | Check unknown values, splats and replaced arguments. | No synthetic input names. |
| 197 | Pass a request object or ordinary parameter. | Explicit aliases work and unknown arguments hide the proxy. |
| 198 | Exclude inactive calls. | False guards and calls after a return contribute no fields. |
| 199 | Check local callables. | Shadowed helpers and uncalled nested functions do not leak calls. |
| 200 | Compare a direct call and calls with overwritten copies. | A copied field can be excluded independently. |
| 201 | Compare rebinding before and after a call. | Only the binding at invocation matters. |
| 202 | Pass alternative mappings. | Keep both possible input types. |
| 203 | Apply dict updates from literals and keywords. | Explicit replacements hide their keys after argument reads. |
| 204 | Update a dict alias and a MultiDict copy. | Distinguish replacement from append behavior. |
| 205 | Merge conditional changes. | A live unmatched arm can preserve an input. |
| 206 | Delete and clear fields. | Sibling keys and the original mapping remain independent. |
| 207 | Repopulate a cleared dict. | New mappings can supply input fields again. |
| 208 | Combine a mapping and keywords in update. | Explicit overrides take precedence. |
| 209 | Scope helper bodies by method. | Cache each verb separately. |
| 210 | Exercise repeated keys and empty mappings. | Keep distinct invocations without inventing sources. |
| 211 | Bound simple guard snapshots. | Save up to 16 assignment targets in a straight-line arm. |
| 212 | Reuse a group buffer. | Save all old values before writing any target. |
| 213 | Reassign the same target in an arm. | The temporary value never escapes. |
| 214 | Check nested control flow and mutations. | Retain the general branch algorithm. |
| 215 | Materialize optional index tables on demand. | Empty handler indexes avoid unused containers. |
| 216 | Review factory signature lookup. | Read decorators through the lazy accessor. |
| 217 | Check Python wrapper unwrapping. | Use cached grammar symbols on ordinary leaves. |
| 218 | Compare release extraction workloads. | Verify output counts on every sample. |
| 219 | Compare whole CLI scans. | Verify the full route and parameter sets. |
| 220 | Score both binaries against frozen labels. | Report the control and regression groups separately. |
| 221 | Review call scopes, aliases and branch joins. | Exercise direct and nested control cases. |
| 222 | Run integration checks. | Build, format, lint, test and smoke scan. |

The helper analysis follows up to two direct named calls from Flask handlers.
Arbitrary dynamic dispatch, argument expansion and side effects flowing back
from helpers are outside this model. Dictionary changes are tracked on named
copies. Unknown update arguments and conditional execution can leave
alternatives unresolved. The labeled cases are regression checks and do not
estimate accuracy on unseen applications.

### Results for rounds 173–222

| Field set | Revision | TP | FP | FN | Precision | Recall | F1 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Existing, 148 routes | Base and branch | 231 | 0 | 0 | 100% | 100% | 100% |
| New Flask, 35 routes | Base | 7 | 9 | 21 | 43.75% | 25.00% | 31.82% |
| New Flask, 35 routes | Branch | 28 | 0 | 0 | 100% | 100% | 100% |

Both revisions matched all 183 method and URL pairs. The first implementation
missed one JSON field passed through a configured get_json call. The final
run uses the same factory normalization for forwarded arguments and JSON
helper calls. A separate generated Flask scan matched all 150 POST handlers
(five ordered mapping sources per argument and six patterns, including
reordered keywords, two calls, alias replacement and a local override).

### Performance for rounds 173–222

Use the same Crystal 1.22.0 release build commands and scripts on both
revisions as in the previous comparison. Add `taskset -c 2 tmp/guards 500 pair`
for two writes per branch. Eight process pairs alternated order on one CPU.
Each process reported seven samples per mode. The table uses medians of
process medians. Each sample checked 3,000 fields for short handlers or 500
for guards. Cold samples include parsing.

| Workload | Base ms | Branch ms | Base GC bytes | Branch GC bytes |
| --- | ---: | ---: | ---: | ---: |
| Short handlers, cold | 57.468 | 57.182 | 5,760,336 | 5,392,072 |
| Short handlers, pre-indexed | 1.094 | 0.919 | 417,776 | 414,800 |
| Read-only guards, cold | 11.491 | 11.075 | 1,060,824 | 1,013,040 |
| Read-only guards, pre-indexed | 0.109 | 0.110 | 112,584 | 114,888 |
| Single-write guards, cold | 13.520 | 14.165 | 1,303,680 | 1,240,048 |
| Single-write guards, pre-indexed | 0.156 | 0.149 | 113,536 | 113,984 |
| Two-write guards, cold | 40.046 | 17.391 | 9,098,224 | 1,791,240 |
| Two-write guards, pre-indexed | 23.714 | 0.220 | 7,330,152 | 115,432 |

Two-write guards used 56.6% less cold time and allocated 80.3% fewer
bytes. Single-write cold time increased by 4.8%. Small differences varied
across runs. Median process peak RSS dropped from 15,566 to 12,758 KiB
for short handlers and stayed at 11,520 KiB for all three guard runs.

For a separate end-to-end test, build each CLI with `just build`. Generate
one app.py with the following Python snippet and run each binary with
`taskset -c 2 bin/noir scan <directory> --strict --no-log -f json`. Use a
fresh process and redirect output to a file. Check every GET path and
both input names and types after each scan.

```python
from pathlib import Path

source = "from flask import Flask, request\napp = Flask(__name__)\n"
for i in range(1000):
    source += f"""
@app.get("/items/{i}")
def items_{i}():
    params = request.args
    return params.get("page"), request.headers.get("X-Trace")
"""
Path("app.py").write_text(source)
```

Across eight alternating pairs, median wall time fell from 906.86 to
857.93 ms and process CPU time from 886.88 to 855.77 ms. Peak process RSS
rose from 74,952 to 77,498 KiB (+3.4%). Linux wait4 supplied CPU and peak
RSS. GC allocation measures cumulative managed bytes, while RSS includes
the entire process. The CLI workload is synthetic and uses a development
build. Its timings are separate from the release microbenchmarks.

The final run passed 284 focused parser examples, 488 Python fixture checks
and three scorer tests. The full serial suite passed 14,126 unit and 44,136
functional examples with no failures, errors or pending cases. This included
the Django and FastAPI runtime route comparisons. The existing runner excluded
one unresolved FastAPI registration. Build, format, lint and the 136-endpoint
Crystal smoke scan passed.

## Flask handler reuse and FastAPI method dependencies

Rounds 223–272 compare development builds from `1e1a1aa1d` and this branch.
Each round checks one behavior or measurement. The previous 35 helper
routes join the controls. Use this revision's scorer and labels with both
binaries. The two new fixtures form the challenge group.

| Round | Check | Expected behavior |
| --- | --- | --- |
| 223 | Compare source-only and mixed scans. | Keep OpenAPI files outside the scanned tree. |
| 224 | Compare public paths. | Match six catch-all paths after normalizing wildcard notation. |
| 225 | Inventory the FastAPI contract. | Count operation parameters by method, path, name and location. |
| 226 | Read the Flask test application's URL map. | Exclude extension routes and implicit methods. |
| 227 | Review explicit query reads in five handlers. | Record 21 positive examples across verbs. |
| 228 | Reproduce the new fixture errors. | Check two extra fields and 17 missing fields. |
| 229 | Pass an items view directly to dict. | The positional iterable supplies the keys. |
| 230 | Add spaces and parentheses. | Preserve the header source. |
| 231 | Alias an items view twice. | Retain the original query source. |
| 232 | Test membership in a view. | Pairs do not act as a key mapping. |
| 233 | Expand pairs with two stars. | Ignore invalid keyword expansion. |
| 234 | Place pairs in a keyword value. | The value supplies no top-level keys. |
| 235 | Pass a values projection. | Values carry no key provenance. |
| 236 | Project a nested value. | Count only the outer getter. |
| 237 | Try an unknown constructor. | A name ending in Dict is insufficient. |
| 238 | Rebind the iterable. | Stop using its previous source. |
| 239 | Override a key before creating a view. | Preserve the exclusion. |
| 240 | Override a key after creating a view. | Track the write until materialization. |
| 241 | Clear the original mapping. | An outstanding view observes the clear. |
| 242 | Clear after materialization. | A copied mapping keeps its keys. |
| 243 | Mix keyword overrides and pairs. | Only the untouched fields remain. |
| 244 | Resolve an imported dict subclass alias. | Follow the project declaration. |
| 245 | Resolve a local subclass. | Preserve the header type. |
| 246 | Wrap a cookie mapping directly. | Preserve the cookie type. |
| 247 | Override initialization. | Decline to assume inherited construction. |
| 248 | Override allocation. | Decline to infer a plain copy. |
| 249 | Use an unrelated class. | Ignore the constructor argument as a field source. |
| 250 | Rebind the class locally. | The local callable shadows the imported class. |
| 251 | Import a replacement for dict. | Suppress the spurious query key. |
| 252 | Partition module events. | Keep decorator and neighboring reads out of both handlers. |
| 253 | Nest a definition. | Exclude nested scopes from top-level reuse. |
| 254 | Reuse a direct handler across verbs. | Apply form filtering separately to GET and POST. |
| 255 | Branch on the request method. | Keep guarded views on the verb-specific path. |
| 256 | Resolve a local class method. | Skip the class receiver. |
| 257 | Resolve a static method. | Keep its first argument. |
| 258 | Import a class under an alias. | Select the owner instead of a same-named module function. |
| 259 | Rename the class receiver. | Remove it by position. |
| 260 | Import two Annotated aliases. | Distinguish classes with identically named methods. |
| 261 | Resolve an async static method. | Preserve the external query alias. |
| 262 | Inspect a Security dependency. | Keep the aliased header. |
| 263 | Attach a dependency to the route decorator. | Extract the same input as a parameter dependency. |
| 264 | Call the real module function. | Keep module-qualified resolution working. |
| 265 | Nest a dependency under a class method. | Resolve the imported pagination alias. |
| 266 | Use the same dependency on two paths. | Keep path and query binding decisions separate. |
| 267 | Cross four Flask sources with sixteen patterns. | Check 256 POST routes and 308 typed fields. |
| 268 | Replay the fully labeled controls. | Check 183 routes and 259 fields. |
| 269 | Repeat both external comparisons. | Report missing and additional inputs separately. |
| 270 | Scan 1,000 handlers in one file. | Compare wall time, process CPU and peak RSS. |
| 271 | Distribute 1,000 handlers over 20 files. | Exercise file changes and cache reuse. |
| 272 | Scale one file to 3,000 handlers. | Verify output and peak memory at higher load. |

### Reference data

Scan only the Python files of each package, preserving directories under
separate roots. Use `noir scan ROOT --strict --no-log -f json`. Keep the
reference files outside both roots. No server or HTTP requests are needed.

* Apache Airflow Core 3.0.6 supplies 156 Python files under
  `airflow/api_fastapi/`. Compare the `python_fastapi` results under
  `/api/v2/` with the wheel's `core_api/openapi/v2-rest-api-generated.yaml`.
  Replace `{*` with `{` in the reported templates. Compare the path, query,
  header and cookie entries in each operation's parameters. The comparison
  excludes request bodies, security schemes and response schemas.
* httpbin 0.10.2 supplies six Python files under `httpbin/`. Use the rules
  in `httpbin.core.app.url_map.iter_rules()` with Flask 2.2.5, Werkzeug 2.3.8
  and flasgger 0.9.7.1. Omit static and flasgger endpoints, HEAD and OPTIONS.
  Compare only `python_flask` routes. Separately check literal query reads
  after mapping conversion in the redirect, drip, bytes, streamed bytes and
  range handlers. Two keys apply to six redirect verbs. The other four
  handlers read four, one, two and two keys respectively. These selected
  positives measure recall on one pattern. They cannot establish precision
  or recall for the entire application.

| Sample | Reference fields | Base TP / FP / FN | Branch TP / FP / FN |
| --- | ---: | ---: | ---: |
| Fully labeled controls | 259 | 259 / 0 / 0 | 259 / 0 / 0 |
| Flask views | 12 | 4 / 1 / 8 | 12 / 0 / 0 |
| FastAPI method dependencies | 12 | 3 / 1 / 9 | 12 / 0 / 0 |
| Flask combinations | 308 | 212 / 0 / 96 | 308 / 0 / 0 |
| Airflow public parameters | 335 | 168 / 0 / 167 | 220 / 0 / 115 |

Both builds matched all 99 public Airflow operations, 81 Flask rules
and 209 fully labeled fixture routes. Airflow parameter recall rose from
50.15% to 65.67%. The remaining 115 include 17 sort parameters from a
method returning a closure and date ranges whose aliases are formatted
inside dependency factories. The class resolver covers directly declared
class and static methods. It does not evaluate arbitrary factories.
The httpbin positive sample improved from 0/21 to 21/21. All previously
reported Flask fields in that application were retained.

The new fixture labels were checked against FastAPI 0.115.12's generated
OpenAPI (nine operations, twelve parameters). All seventeen Flask fixture
handlers also ran in Flask request contexts with sample input. The separate
combination test generated a POST handler per ordered pair of args, headers,
cookies and form with sixteen patterns. These covered direct reads,
reassignment, ternaries, branches, copy and write, variable keys, comments,
verb guards, helpers, native and subclass conversion, custom initialization,
overrides, two conversions, rebinding and mixed reads.

### CLI time and memory

Build both binaries with `just build` and run on an otherwise idle machine.

```sh
taskset -c 2 python3 scripts/benchmark_python_cli.py /path/to/base bin/noir
taskset -c 2 python3 scripts/benchmark_python_cli.py /path/to/base bin/noir --files 20
taskset -c 2 python3 scripts/benchmark_python_cli.py /path/to/base bin/noir --routes 3000
```

Each row uses medians from eight alternating process pairs on one CPU.
Linux wait4 provides CPU time and peak process RSS. Wall time includes
startup and JSON output. Validation runs after timing. For the two
external projects the same procedure checked each revision's route and
field sets against its own initial source-only scan.

| Workload | Base wall ms | Branch wall ms | Base CPU ms | Branch CPU ms | Base KiB | Branch KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1,000 routes in one file | 1177.64 | 1111.19 | 1139.16 | 1077.76 | 76112 | 75506 |
| 1,000 routes in 20 files | 1211.79 | 1073.26 | 1166.39 | 1050.80 | 64782 | 64800 |
| 3,000 routes in one file | 2459.59 | 2146.78 | 2390.50 | 2104.37 | 136552 | 130502 |
| httpbin | 835.57 | 808.58 | 807.67 | 789.53 | 54964 | 56238 |
| Airflow API | 2221.21 | 2303.44 | 2173.41 | 2239.86 | 68088 | 68964 |

On the largest generated file wall time fell 12.7% and peak RSS fell
4.4%. Peak RSS was nearly unchanged over twenty files. On httpbin wall
time fell 3.2% and peak RSS rose 2.3%. On Airflow wall time rose 3.7%
and peak RSS rose 1.3%. The two application scans also emit additional
fields. Small timing differences depend on host load. The results do
not establish general memory savings for real applications.

### Validation

Build, format, lint, three scorer tests, 301 focused parser examples,
492 Python fixture checks and the 136-endpoint Crystal smoke scan passed.
The first serial suite exceeded the unrelated TypeScript Effect chain
test's three-second limit by 41 ms. It passed two of three standalone
retries. The full serial rerun passed 14,256 unit and 44,336 functional
examples with no failures, errors or pending examples. The limit and
test code were unchanged.

## FastAPI dependency factories

Rounds 273–322 compare development builds from `330722eb9` and this
branch. A round is one separately checked behavior or measurement. The
two fixtures added in rounds 223–272 now count toward the controls.

| Round | Check | Expected behavior |
| --- | --- | --- |
| 273 | Repeat the Airflow source-only scan. | Reproduce 115 missing operation parameters. |
| 274 | Generate the new fixture's OpenAPI in FastAPI 0.115.12. | Freeze 18 operations and 26 fields. |
| 275 | Score the unmodified binary. | Reproduce a spurious JSON body and 25 missing fields. |
| 276 | Pass a positional string. | Bind the declared query alias. |
| 277 | Supply a keyword. | Match the formal name. |
| 278 | Omit a defaulted argument. | Distinguish omission from an unknown expression. |
| 279 | Pass a caller constant. | Read the binding at the call site. |
| 280 | Reuse the factory. | Keep the two invocations independent. |
| 281 | Declare a fixed cookie alias. | Preserve it regardless of the factory argument. |
| 282 | Interpolate prefix and suffix strings. | Recover both range bounds. |
| 283 | Add an f-string conversion. | Skip unsupported formatting. |
| 284 | Read a dynamic attribute. | Avoid guessing the runtime name. |
| 285 | Mix unknown and known fields. | Keep independent inputs and suppress the internal placeholder. |
| 286 | Reassign the argument. | Capture the value at the inner definition. |
| 287 | Capture an earlier local marker. | Later changes to its argument have no effect. |
| 288 | Vary a default across branches. | Keep the common location and name. |
| 289 | Vary the alias across branches. | Decline to pick an arm. |
| 290 | Vary the input location. | Decline to combine different locations. |
| 291 | Define a decoy function. | Use only the returned callable. |
| 292 | Replace the function before returning. | Suppress the previous signature. |
| 293 | Return different callables. | Reject ambiguous control flow. |
| 294 | Call the inner function. | Distinguish a returned value from a callable. |
| 295 | Unpack unknown arguments. | Avoid guessing positional bindings. |
| 296 | Nest a call in another argument. | Match only the dependency expression itself. |
| 297 | Use Security with a named dependency. | Resolve the correct module and callable. |
| 298 | Call a method on a constructed object. | Separate constructor and method arguments. |
| 299 | Use a local factory. | Recover its query name. |
| 300 | Rename an imported factory. | Find its original declaration. |
| 301 | Qualify a factory by module. | Follow the explicit import. |
| 302 | Name both dependency and factory arguments. | Keep the inner argument binding. |
| 303 | Use a defaulted factory parameter. | Emit the default query name. |
| 304 | Supply a module literal. | Keep the caller's value across files. |
| 305 | Use two dependencies on one route. | Keep both query names. |
| 306 | Use a range dependency. | Emit two names from one bound argument. |
| 307 | Import multiline Annotated aliases. | Resolve the defining module even after renaming. |
| 308 | Read a header via Security. | Preserve its external name and location. |
| 309 | Capture a cookie marker. | Follow its local binding. |
| 310 | Select between two defaults. | Emit one external field. |
| 311 | Instantiate a sorting helper. | Follow its bound method. |
| 312 | Attach a dependency to a route decorator. | Include fields without a handler argument. |
| 313 | Bind a path variable. | Avoid an extra query parameter. |
| 314 | Reuse the dependency without the path variable. | Restore the query parameter. |
| 315 | Return a function with its own dependency. | Include both levels within the depth limit. |
| 316 | Cross three locations, four declarations and four argument forms. | Compare 48 generated operations with FastAPI. |
| 317 | Replay the fully labeled controls. | Check 209 routes and 283 fields. |
| 318 | Check the contract scorer. | Reject mixed scans and unresolved references. |
| 319 | Compare external applications. | Measure typed fields independently from route counts. |
| 320 | Time one FastAPI router module. | Include multiline alias lookup in CLI measurements. |
| 321 | Distribute the aliases across eight router modules. | Exercise repeated module changes. |
| 322 | Rerun the Flask workload and both applications. | Compare wall time, CPU and process peak RSS. |

### Independent accuracy checks

Use `scripts/evaluate_python_inputs.py` on both binaries as above. To
repeat the contract comparison, scan the 156 Airflow Python sources
described in rounds 223–272. Supply the wheel's separate OpenAPI file.
The scorer uses inline operation and path parameters, reports unmatched
names on both sides, and rejects unresolved parameter or path references.

```sh
bin/noir scan "$SOURCE_ONLY_ROOT" --strict --no-log -f json > tmp/fastapi.json
python3 scripts/evaluate_python_inputs.py --compare tmp/fastapi.json "$OPENAPI" --prefix /api/v2/
python3 -m unittest scripts.tests.test_evaluate_python_inputs
```

| Typed fields | Reference | Base TP / extra / missing | Branch TP / extra / missing |
| --- | ---: | ---: | ---: |
| Fully labeled controls | 283 | 283 / 0 / 0 | 283 / 0 / 0 |
| New factory fixture | 26 | 1 / 1 / 25 | 26 / 0 / 0 |
| Generated factory combinations | 48 | 0 / 0 / 48 | 48 / 0 / 0 |
| Airflow Core 3.0.6 public operations | 335 | 220 / 0 / 115 | 305 / 73 / 30 |

All route sets matched. Code review found an imported static method that
shared a name with a module function. The regression checks that the class
method and static method produce a cookie and header without leaking the
unrelated function's query input. For the new fixture, compare the labels with
`app.openapi()` from the fixture's app module in FastAPI 0.115.12. The
generated combinations used Query, Header and Cookie with direct defaults,
local markers, Annotated parameters and formatted suffixes. Each was
called with a positional argument, keyword, omitted default and module
constant. The reference came from FastAPI's generated contract.

On Airflow, recall against the contract rose from 65.67% to 91.04%.
Strict contract precision fell from 100% to 80.69%. Keep the 73 unmatched
fields visible in this comparison. An independent Python AST check matched
each handler and decorator by file and line, followed the imported
dependency factory and inspected its returned function for a direct
`Request` read. These account for all 73 differences.

| Source | Read | Operations |
| --- | --- | ---: |
| `logging/decorators.py`, action_logging | content-type header | 36 |
| `logging/decorators.py`, action_logging | logical_date query | 36 |
| `core_api/security.py`, requires_access_configuration | section query | 1 |

These fields are read in source without a corresponding operation
parameter. A static read does not guarantee execution on every request.
All 30 remaining misses are aliases derived from an object's runtime
`.name`, 18 via direct calls and 12 via type aliases. Guessing from a Python
attribute could select a different name from the one mapped by an ORM. No application-specific names are
used by the analyzer. The httpbin control still matched all 81 route
identities and 21 selected positives.

### CLI benchmarks for rounds 273–322

Use the same build, CPU pinning and eight alternating pairs as in the
previous CLI comparison. The generated FastAPI projects have one app
module and the requested number of router modules. Each handler uses a
distinct multiline annotation alias. Both binaries must report the same
GET routes, query and header fields. The programmatic case registers
each handler with `add_api_route` instead of decorating the definition.

```sh
taskset -c 2 python3 scripts/benchmark_python_cli.py "$BASE" bin/noir --framework fastapi --routes 160
taskset -c 2 python3 scripts/benchmark_python_cli.py "$BASE" bin/noir --framework fastapi --routes 160 --files 8
taskset -c 2 python3 scripts/benchmark_python_cli.py "$BASE" bin/noir --framework fastapi --routes 320 --programmatic
taskset -c 2 python3 scripts/benchmark_python_cli.py "$BASE" bin/noir
```

| Workload | Base wall ms | Branch wall ms | Base CPU ms | Branch CPU ms | Base KiB | Branch KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 160 decorators, one router module | 1122.22 | 713.77 | 1092.10 | 705.98 | 51156 | 53884 |
| 160 decorators, eight router modules | 757.29 | 683.17 | 730.78 | 680.91 | 50934 | 52732 |
| 320 programmatic routes | 3884.69 | 1037.75 | 3820.53 | 1019.93 | 56088 | 56990 |
| 1,000 Flask decorators | 1009.37 | 962.01 | 974.85 | 958.75 | 72486 | 75106 |
| httpbin | 769.51 | 718.86 | 745.73 | 717.00 | 53188 | 56004 |
| Airflow API | 2569.62 | 2485.23 | 2520.68 | 2431.94 | 66548 | 69606 |

Use the indexed annotation expression to avoid repeatedly folding every
line in its module. The programmatic path also reuses source lines for
handler lookup. When callee output is off, both registration styles skip
copying the remaining lines of a file to extract the callee block. A
separate comparison with `--include callee` verified identical output
for decorated and programmatic handlers with multiline signatures.

Programmatic registration took 73.3% less wall time. The single-module
decorator case took 36.4% less, and the eight-module case took 9.8% less.
Airflow took 3.3% less wall time while emitting more fields. Process peak
RSS increased by 1.6–5.3% across all six workloads. The external scans
checked each build against its own initial output. Small differences can
vary with machine load.

In a separate diagnostic run, set `GC_PRINT_STATS=1` for four alternating
pairs and count Boehm collections and the largest reported heap size
(`Grow heap to`) for each process. The table shows medians. These runs
are excluded from the timings above. The managed heap is only part of
the process RSS.

| Workload | Base collections | Branch collections | Base heap KiB | Branch heap KiB |
| --- | ---: | ---: | ---: | ---: |
| 320 programmatic routes | 55 | 12 | 14116 | 10592 |
| 160 decorators, one router module | 16 | 10 | 7880 | 7904 |
| Airflow API | 19 | 17 | 25028 | 25028 |
| httpbin | 10 | 10 | 10540 | 10540 |

A second diagnostic sampled Linux `/proc/<pid>/status` every 4 ms for
four alternating pairs. At each process's highest sampled RSS, median
file-backed RSS rose by 1,744–3,430 KiB across these four workloads.
Median anonymous RSS fell by 1,686 KiB for programmatic registration
and rose by 774 KiB for Airflow. Sampling can miss short peaks. Use the
process high-water marks in the timing table for capacity planning.

### Local validation

The focused parser suite passed 26 examples, and the Python functional
filter passed 494 examples. The full suite passed 14,505 unit and
44,559 functional examples with no pending cases. The seven Python
scorer tests, format and lint checks, and the Crystal fixture smoke scan
(136 endpoints) also passed.

## SQLAlchemy column names in FastAPI dependencies

Rounds 323–372 compare the development build of `b50d2f83c` with the
branch. Each round checks one behavior or measurement. The controls
include the previous factory fixture and the Google Functions Framework
fixture now on main.

| Round | Check | Expected behavior |
| --- | --- | --- |
| 323 | Repeat the 156-file Airflow scan. | Reproduce 30 missing parameters. |
| 324 | Add the model sources to the baseline. | Confirm that the base still misses all 30. |
| 325 | Use an unnamed Column with a SQL type. | Take its class attribute name. |
| 326 | Give the column a positional name. | Use the physical name. |
| 327 | Set both name and key. | Use name for a .name read. |
| 328 | Use an annotated mapped_column. | Resolve its implicit name. |
| 329 | Rename the Column import. | Follow the alias. |
| 330 | Qualify the type and constructor by module. | Resolve both imports. |
| 331 | Import another library's Column. | Reject the lookalike. |
| 332 | Supply a dynamic positional name. | Leave it unresolved. |
| 333 | Supply a dynamic keyword name. | Leave it unresolved. |
| 334 | Pass a runtime expression as the first argument. | Avoid guessing whether it returns a name. |
| 335 | Unpack keyword arguments. | Allow for an unknown name override. |
| 336 | Wrap Column in a different call. | Require the exact assignment expression. |
| 337 | Rebind the model. | Ignore the old class. |
| 338 | Replace an attribute on the model. | Ignore the stale mapping. |
| 339 | Replace a column in the class body. | Use the last visible binding. |
| 340 | Declare a column conditionally. | Skip the uncertain mapping. |
| 341 | Declare a synonym. | Read the underlying column name. |
| 342 | Return a synonym via declared_attr. | Verify both ORM imports. |
| 343 | Return a synonym via a property. | Ignore the property. |
| 344 | Create a synonym cycle. | Stop after one hop. |
| 345 | Provide a module-level decoy. | Require a member of the actual class. |
| 346 | Omit the alias or pass an unknown expression. | Use the fallback only on omission. |
| 347 | Supply a nonempty alias. | Honor the explicit alias. |
| 348 | Supply an empty string. | Evaluate the factory's or expression. |
| 349 | Omit the model source. | Avoid inferring a name from the call site. |
| 350 | Reassign the column parameter. | Discard the original attribute. |
| 351 | Reassign the alias before the fallback. | Ignore the old argument. |
| 352 | Put a fake handler in a string. | Index the first real declaration. |
| 353 | Look up a method by scope and row. | Share the same declaration object. |
| 354 | Generate an ORM fixture contract. | Compare with FastAPI and SQLAlchemy at runtime. |
| 355 | Use two fields from a renamed model. | Keep the fields independent. |
| 356 | Supply a qualified model and a named argument. | Resolve each reference in the caller. |
| 357 | Import dependency annotations. | Resolve columns in the alias module. |
| 358 | Read the name in a header marker and a local variable. | Preserve the input location. |
| 359 | Use a local model in a decorator dependency. | Resolve the class at that row. |
| 360 | Import a helper that returns a SQL type. | Resolve its direct return. |
| 361 | Cross five mappings, three markers and four overrides. | Compare 60 operations with generated OpenAPI. |
| 362 | Replay fully labeled controls. | Check every route and typed field. |
| 363 | Compare both Airflow scan roots again. | Separate source coverage from analyzer changes. |
| 364 | Check the UI fields outside the public contract. | Compare them with the UI specification. |
| 365 | Check httpbin. | Preserve the route and input sets. |
| 366 | Build an index for 500 classes with eight methods each. | Check allocations and row ownership. |
| 367 | Register 320 handlers programmatically. | Check indexed handler lookup and callee output. |
| 368 | Decorate 160 routes in one module. | Measure the single-file case. |
| 369 | Distribute them across eight modules. | Measure index reuse across files. |
| 370 | Add 16 unrelated calls per handler on 640 routes. | Measure grouping cost with 10,240 extra calls. |
| 371 | Repeat the 1,000-route Flask workload. | Check shared parser effects. |
| 372 | Repeat the external CLI workloads. | Compare time, CPU, peak RSS and garbage collections. |

### Accuracy and source coverage

Use the source-only setup for rounds 273–322. For a second root copy
the same 156 files, then add these eight files from the **same** Apache
Airflow Core 3.0.6 wheel. Keep the OpenAPI files outside both scan roots.

```sh
mkdir -p "$WITH_MODELS/airflow/models"
for mod in __init__ base asset dag_version dagrun dagwarning log taskinstance
do
  cp "$WHEEL/airflow/models/$mod.py" "$WITH_MODELS/airflow/models/"
done
bin/noir scan "$WITH_MODELS" --strict --no-log -f json > tmp/models.json
python3 scripts/evaluate_python_inputs.py --compare tmp/models.json "$OPENAPI" --prefix /api/v2/
```

The original root lacks model declarations. An attribute such as
`Ticket.label` may represent a column named `title`. The analyzer
resolves the model at the caller and follows SQLAlchemy imports,
including one synonym hop. Runtime names, arbitrary wrappers, missing
declarations and uncertain assignments can still prevent resolution.
The resolver uses the existing project import graph, including package
re-exports. It does not execute Python or connect to a database.

Generate the fixture reference from its `app.openapi()` with FastAPI
0.115.12 and SQLAlchemy 2.0.41. The 12 operations include a programmatic
registration whose real handler follows a quoted function definition.
A separate test crossed five mappings (implicit, explicitly named,
annotated, keyword name and synonym), three markers (Query, Header and
Cookie) and four overrides (omitted, literal, None and empty string).
Each operation had one input according to FastAPI.

| Typed fields | Reference | Base TP / extra / missing | Branch TP / extra / missing |
| --- | ---: | ---: | ---: |
| 43 existing fixtures | 314 | 314 / 0 / 0 | 314 / 0 / 0 |
| ORM dependency fixture | 14 | 1 / 0 / 13 | 14 / 0 / 0 |
| Generated combinations | 60 | 15 / 0 / 45 | 60 / 0 / 0 |
| Airflow API only | 335 | 305 / 73 / 30 | 305 / 73 / 30 |
| Airflow API with models | 335 | 305 / 73 / 30 | 335 / 73 / 0 |

The 99 public operations matched on both revisions. With the model
sources, recall rose from 91.04% to 100% and strict precision rose from
80.69% to 82.11%. The 73 reads outside the contract were identical to
those in rounds 273–322. No previously reported fields disappeared.
Two additions outside the public prefix, `run_type` and `state` on
`GET /ui/grid/{dag_id}`, match the wheel's separate `_private_ui.yaml`.
The httpbin scan preserved all 81 route identities and 21 selected
positive inputs. These checks cover the stated source sets and parameter
locations. They do not measure whole-application accuracy.

### Resource measurements for rounds 323–372

Declarations are shared across the row, scope and declaration tables.
The programmatic handler lookup indexes the first real definition by name.
FastAPI groups only potential registrations, shares unfiltered groups
between unrestricted mounts and reads the dependency and endpoint
arguments directly from the syntax index. The expansion pass reuses
Python node type names from the grammar.

Compile the same benchmark script on each revision. Use eight alternating
pairs of fresh processes pinned to CPU 2. For the parser benchmark,
measure Crystal's `GC.stats.total_bytes` delta during index construction.
Exclude source generation and validation. This counts managed allocations
over the run. The CLI table uses peak process RSS, which also includes
file mappings and native allocations.

```sh
scripts/compile_gate.sh crystal build scripts/benchmark_python_declarations.cr \
  -o tmp/declarations --no-debug --link-flags=-Wl,--no-export-dynamic
taskset -c 2 tmp/declarations 500 8 1
taskset -c 2 python3 scripts/benchmark_python_cli.py "$BASE" bin/noir --framework fastapi --routes 640 --calls 16
```

Repeat the other CLI workloads as in rounds 273–322, adding the
164-file Airflow root. Validate each generated scan against the exact
set of GET routes and typed fields, and compare each external run with
the corresponding initial scan from that binary.

Building the 500-class, 4,000-method index took 123.98 ms on the base
and 97.66 ms on the branch (median). Managed allocations fell from
5,264,368 to 3,168,912 bytes, a 39.8% reduction.

| Workload | Base wall ms | Branch wall ms | Base CPU ms | Branch CPU ms | Base KiB | Branch KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 320 programmatic routes | 871.83 | 748.17 | 860.98 | 728.43 | 56598 | 55830 |
| 160 decorators, one module | 514.90 | 500.87 | 511.75 | 498.81 | 51256 | 51644 |
| 160 decorators, eight modules | 545.10 | 541.93 | 526.17 | 539.13 | 50118 | 50796 |
| 640 decorators, 16 extra calls each | 1757.33 | 1720.83 | 1740.42 | 1689.55 | 80422 | 79512 |
| 1,000 Flask decorators | 772.50 | 784.66 | 742.94 | 770.66 | 71926 | 72276 |
| httpbin | 556.38 | 610.58 | 554.39 | 584.33 | 55094 | 55390 |
| Airflow API | 1600.06 | 1619.12 | 1583.90 | 1585.97 | 69650 | 70156 |
| Airflow API with models | 1645.74 | 1645.98 | 1607.47 | 1629.94 | 71602 | 70992 |

Programmatic registration took 14.2% less wall time and 15.4% less CPU
time, with a 1.4% smaller RSS peak. With the model sources present,
Airflow's median wall time changed by less than 1 ms and peak RSS fell
by 610 KiB. RSS changes ranged from −1.4% to +1.4% across these tests.

For a separate diagnostic, count Boehm collections and record the
largest reported heap size with `GC_PRINT_STATS=1` over four alternating
pairs. The table shows medians. On the API-only root, the collector ran
one fewer time but grew a larger heap. A separate four-pair sample of
`/proc/<pid>/status` at 4 ms intervals showed that median anonymous RSS
at the highest sample fell by 1,560 KiB for programmatic registration
and 600 KiB for Airflow with models. The process peaks above also
include file-backed pages.

| Workload | Base collections | Branch collections | Base heap KiB | Branch heap KiB |
| --- | ---: | ---: | ---: | ---: |
| 320 programmatic routes | 13 | 12 | 10896 | 10880 |
| 160 decorators, one module | 11 | 11 | 6076 | 5992 |
| 640 decorators, 16 extra calls each | 14 | 13 | 22428 | 19964 |
| Airflow API | 19 | 18 | 18960 | 22192 |
| Airflow API with models | 19 | 18 | 25432 | 25476 |
| httpbin | 11 | 11 | 7992 | 8000 |

The first eight pairs showed slower medians for httpbin (+9.7%) and
Flask (+1.6%). A follow-up ran 24 alternating pairs for each on CPU 2,
with the original compiler's active worker pinned to CPU 3. For httpbin
the wall medians were 592.46 and 591.83 ms, CPU 574.24 and 578.90 ms,
and RSS 52,600 and 52,514 KiB. For Flask the wall medians were 758.04
and 724.84 ms, CPU 742.93 and 716.36 ms, and RSS 69,352 and 69,248 KiB.
The slowdown did not repeat. Small differences varied between runs.

### Local validation for rounds 323–372

The standard single-module suite build stalled in Crystal's allocator.
The repository's serial `just test-compact` ran the full suite in three
groups (45,312 + 2,232 + 12,141 examples) with no failures, errors or
pending examples. The Python functional filter passed 498 examples.
The focused parser run passed 65 examples. Seven scorer tests, CLI build,
format, lint and a Crystal fixture scan of 136 endpoints also passed.

## HTTP method input precision (rounds 373–422)

Base `3342655339a06b1169259fc7d221ffe805929c0c` from `origin/main`.
A round covers one behavior or validation. Tests for related behaviors run
together. The primary unit of comparison is a unique (method, path, field
name, location) tuple. The route comparison uses just method and path.

| Round | Check | Evidence |
| --- | --- | --- |
| 373 | Repeat the API-only Airflow comparison. | 99 operations, 30 fields missing and 73 outside the contract. |
| 374 | Include the eight model files. | All 335 contract fields found, with the same 73 extras. |
| 375 | Trace the header differences to their dependencies. | 36 reads of `content-type`. |
| 376 | Trace query reads in logging. | 36 reads of `logical_date`. |
| 377 | Resolve the remaining query difference. | The permission check reads `section`. |
| 378 | Move ORM coverage into the control group. | 45 fully labeled fixtures. |
| 379 | Establish Flask labels independently. | Execute 35 handler and method combinations in test contexts. |
| 380 | Run the base against those labels. | 39 extra and four missing typed fields. |
| 381 | Cross ten predicates with four handler forms. | 120 runtime observations over three verbs. |
| 382 | Score the generated cases on the base. | 87 extra and 30 missing fields. |
| 383 | Resolve tuple membership. | POST and PUT share a header on `/membership`. |
| 384 | Check set exclusion. | Only GET reads the cookie on `/excluded`. |
| 385 | Check list membership. | `/mapping` reads different locations for the same key. |
| 386 | Reverse equality operands. | A quoted verb can precede the receiver. |
| 387 | Resolve inequality. | GET and POST take different outcomes. |
| 388 | Reverse inequality operands. | Form and header stay separate on `/reversed`. |
| 389 | Preserve string case. | Raw GET differs from lowercase get. |
| 390 | Evaluate explicit lowercasing. | Query and header separate on `/normalized`. |
| 391 | Evaluate explicit uppercasing. | The matrix selects POST. |
| 392 | Negate a grouped comparison. | GET takes the complement of POST and PUT. |
| 393 | Combine two literal predicates with OR. | GET and PUT take one arm. |
| 394 | Combine two literal predicates with AND. | Only POST satisfies both inequalities. |
| 395 | Select an inline first arm. | GET reads a query key on `/inline`. |
| 396 | Select an inline elif. | POST reads the creation header. |
| 397 | Select the inline fallback. | PATCH reads the edit cookie. |
| 398 | Continue past an unmatched guard. | POST reaches the second test on `/sequential`. |
| 399 | Stop at a nested return. | The write methods on `/nested` skip the GET tail. |
| 400 | Keep a shared tail after assignment. | The selected mapping supplies the later read. |
| 401 | Handle a mapping alias before a guard. | `/shared` distinguishes preview from confirm. |
| 402 | Specialize a helper before resolving its argument. | `/helper` selects show or update. |
| 403 | Select a local key. | Both missing fields on `/key` have runtime labels. |
| 404 | Select a getter argument. | Both missing fields on `/argument` have runtime labels. |
| 405 | Select the read itself. | `/expression` distinguishes query and header. |
| 406 | Check byte offsets. | A multibyte literal before a conditional survives. |
| 407 | Match a literal case. | GET reads the pattern query. |
| 408 | Match alternative literals. | POST and PATCH read the same header. |
| 409 | Match a wildcard. | DELETE reads the fallback cookie. |
| 410 | Allow a match with no selected case. | Preserve the following read. |
| 411 | Review sequence patterns and tuple subjects. | A comma changes the semantics even with one item. |
| 412 | Reject dynamic patterns. | Keep guards, captures and dotted values intact. |
| 413 | Reject unknown membership. | Preserve dynamic lists, substring tests and reversed membership. |
| 414 | Reject partial predicate evaluation. | Preserve runtime operands and chained comparisons. |
| 415 | Distinguish request bindings. | Test a shadowed Flask proxy and DRF action signatures. |
| 416 | Stop after potential mutation. | Test assignments, calls, loop and context targets. |
| 417 | Check expression-local scope. | Protect lambdas, comprehensions and later call arguments. |
| 418 | Recheck exits after calls. | A direct return still excludes the outer tail. |
| 419 | Recheck a conditional exit. | An unknown nested path can reach the shared tail. |
| 420 | Compare the candidate with runtime labels and existing controls. | See field scores below. |
| 421 | Repeat the external controls and measure process cost. | See external and timing results below. |
| 422 | Review the change and run repository checks. | See local validation below. |

### Reproducing the method checks

Use Python 3.12 with Flask 2.2.5, Werkzeug 2.3.8 and PyYAML. The optional
checker executes only the checked-in example and its own generated code.
It supplies distinct values for each input name and location, then calls
each handler inside a Flask test request context. Each handler returns
one value. The checker also compares the responses with the YAML labels.
No server is started. Noir itself continues to analyze source statically.

```sh
python3 scripts/check_python_method_inputs.py "$BASE"
python3 scripts/check_python_method_inputs.py bin/noir
python3 scripts/evaluate_python_inputs.py "$BASE"
python3 scripts/evaluate_python_inputs.py bin/noir
```

The first command exits with status 1 on the reproduced differences.
The generated cases vary the spelling of a predicate, the use of a block,
an inline return or a conditional expression, and the HTTP method.
They exercise related behavior, so report the two sets separately.

| Typed fields | Reference | Base TP / extra / missing | Branch TP / extra / missing |
| --- | ---: | ---: | ---: |
| 45 existing fixtures | 334 | 334 / 0 / 0 | 334 / 0 / 0 |
| Flask method fixture | 35 | 31 / 39 / 4 | 35 / 0 / 0 |
| Generated combinations | 120 | 90 / 87 / 30 | 120 / 0 / 0 |
| Airflow API only | 335 | 305 / 73 / 30 | 305 / 73 / 30 |
| Airflow API with models | 335 | 335 / 73 / 0 | 335 / 73 / 0 |

All 248 control routes, 35 method fixture routes and 120 generated
routes matched on both revisions. On the method fixture, precision
rose from 44.29% to 100% and recall from 88.57% to 100%. These scores
apply to the labeled examples. Dynamic conditions can still lead to
extra fields. The parser stops specializing at unknown control flow or
possible request mutations. Conditional expressions must fit on one line.

### External controls and cost

Repeat the httpbin and Airflow Core 3.0.6 comparisons from rounds 323–372.
The httpbin scan retained all 81 routes and 21 selected query positives.
The full set of extracted httpbin typed fields was unchanged. Both Airflow
comparisons preserved all 99 public operations and produced identical
lists of extra and missing fields across revisions.

For each Airflow extra, follow the operation's dependency to the nested
function returned by its factory. Compare the location and key with
the literal getter on the request parameter. In `logging/decorators.py`,
`action_logging` reads the `content-type` header and the `logical_date`
query key on 36 operations each. In `core_api/security.py`,
`requires_access_configuration` reads the `section` query key once.
Keep all 73 in the strict OpenAPI comparison. The code contains real
reads even though the contract omits them.

Measure eight alternating pairs of fresh CLI processes pinned to CPU 2.
Check each output against that binary's initial scan for the workload.
Use the matrix from the checker and the 1,000-route Flask workload from
`scripts/benchmark_python_cli.py`. The table shows medians.

| Workload | Base wall ms | Branch wall ms | Base CPU ms | Branch CPU ms | Base peak KiB | Branch peak KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Method matrix | 463.78 | 487.26 | 461.40 | 475.44 | 50820 | 52512 |
| httpbin | 580.69 | 600.33 | 572.66 | 584.23 | 56016 | 56582 |
| 1,000 Flask decorators | 833.50 | 772.91 | 808.62 | 755.25 | 73004 | 74948 |

The first sample showed slower medians for the method matrix and httpbin.
After the suite stopped, repeat those workloads for 24 alternating pairs
with the same binaries. For the matrix, wall time changed from 408.61 to
413.74 ms (+1.3%), CPU from 406.43 to 411.91 ms and peak RSS from
49,958 to 50,216 KiB (+258 KiB). For httpbin, wall time changed from
564.38 to 530.08 ms, CPU from 538.59 to 527.77 ms and peak RSS from
55,194 to 55,650 KiB. The httpbin slowdown did not repeat. These are
local debug builds and the small timing differences vary across runs.

### Local validation for rounds 373–422

The serial `just test-compact` run passed 45,629 runner and 12,399 core
examples. The components group deferred the two built-binary groups
after a style edit. After `just build`, rerunning the entire components
group passed 2,236 examples with none pending. The three groups total
60,264 passing examples. The Python functional filter passed 504 examples
and the focused parser run passed 43. Seven scorer tests, format, lint
and a smoke scan of 136 Crystal endpoints passed. The rebuilt CLI
reproduced the method scores and all fixture comparisons.

## Local method bindings and conditional reads (rounds 423–472)

Base `2a29c626649bd14eebe4ff896c30b268cdba4c5b` from `origin/main`.
Each round checks one behavior or validation step. Related checks share
test runs. Compare (method, path, field name, location) tuples separately
from (method, path) pairs. Keep the previous method examples as controls.

| Round | Behavior or check | Evidence |
| --- | --- | --- |
| 423 | Rescore the previous fixtures. | 46 fully labeled fixtures cover 283 operations and 369 fields. |
| 424 | Repeat the direct predicate matrix. | All 120 operations and fields match the base. |
| 425 | Collect independent labels. | Flask returns one sentinel per method on 15 new handlers. |
| 426 | Compare the base with the new fixture. | 28 extra and 10 missing fields. |
| 427 | Cross 12 local bindings with four forms and three methods. | 144 operations, 108 extra and 36 missing fields on the base. |
| 428 | Record every query getter with the runtime override on and off. | 16 extra fields on the base across 16 operations. |
| 429 | Track a local method. | GET and POST on `/alias` read different locations. |
| 430 | Copy a method binding. | The query key on `/copy` depends on the copy. |
| 431 | Normalize before assignment. | `/normalized` compares a lowercase method. |
| 432 | Normalize the local. | The generated membership case calls `verb.lower()`. |
| 433 | Apply uppercase to a lowercase alias. | Only POST takes the positive arm. |
| 434 | Preserve case without conversion. | GET does not equal lowercase get. |
| 435 | Read the old binding in a reassignment. | `/remapped` updates the same name. |
| 436 | Preserve copied values across rebinding. | `/rebound` compares the copy with a reassigned constant. |
| 437 | Use a constant on the right. | `/literal` separates published and draft reads. |
| 438 | Reverse the operands. | The matrix compares a literal with a local. |
| 439 | Resolve a local set. | `/group` routes POST and PUT to one header. |
| 440 | Resolve a local list. | The matrix checks negative membership. |
| 441 | Resolve a tuple of local and literal verbs. | A local GET and a literal HEAD are both known. |
| 442 | Track a false flag. | The parser distinguishes false from an unknown value. |
| 443 | Use a flag to select a mapping. | `/flag` reads the same key from different locations. |
| 444 | Negate a flag. | `/negated` separates GET from POST and PATCH. |
| 445 | Combine flags. | `/combine` selects DELETE separately. |
| 446 | Resolve a match subject. | `/cases` selects three different input locations. |
| 447 | Carry a selected branch assignment into the tail. | POST and PUT diverge on `/branch`. |
| 448 | Exclude a skipped binding. | The later unbound predicate stays unresolved. |
| 449 | Check helper scope. | `/helper` passes the query mapping into a helper. |
| 450 | Check request ownership. | Respect both the DRF action signature and Flask proxy shadowing. |
| 451 | Evaluate the first nested choice. | GET reads find on `/nested`. |
| 452 | Evaluate the second choice and fallback. | POST reads add and PUT reads edit. |
| 453 | Preserve an unknown inner choice. | Both runtime alternatives remain in the selected arm. |
| 454 | Keep a multiline key assignment valid. | Both methods select their own key on `/multiline`. |
| 455 | Retain multiline getter boundaries. | Preserve the selected argument's row and the default. |
| 456 | Use the prior alias on the right side of a conditional assignment. | The assignment selects the read key before overwriting its target. |
| 457 | Skip an unreachable AND operand. | A false method test skips the query override. |
| 458 | Skip an unreachable OR operand. | A true method test skips the query override. |
| 459 | Drop dead reads in a resolved single-line flag. | A substituted Boolean contains no query getter. |
| 460 | Keep a reachable override. | An unresolved right operand leaves both paths available. |
| 461 | Preserve a runtime left operand. | The later method check cannot suppress an earlier read. |
| 462 | Invalidate a mapping overwrite. | A previous verb is no longer used as a string. |
| 463 | Reject unsupported producers. | Unknown names, other objects and arbitrary calls keep both arms. |
| 464 | Stop after complex assignments. | Cover destructuring, augmented assignment and deletion. |
| 465 | Stop after possible request mutation. | Cover method assignment and calls receiving the request. |
| 466 | Reject dynamic collections. | Preserve unknown and unpacked elements. |
| 467 | Stop after collection changes. | Cover append and subscript assignment. |
| 468 | Rescore the fixtures and generated families. | Compare field scores below. |
| 469 | Check external controls. | Repeat both Airflow roots and httpbin. |
| 470 | Measure the generated method matrix. | Compare elapsed time, CPU and peak RSS. |
| 471 | Measure unrelated traffic. | Repeat httpbin and the 1,000-route Flask workload. |
| 472 | Review and validate the patch. | Run the repository checks and focused tests. |

### Runtime comparison

Use the checker and environment from rounds 373–422. Run the current
checker against each binary. The base exits with status 1 on differences.

```sh
python3 scripts/check_python_method_inputs.py "$BASE"
python3 scripts/check_python_method_inputs.py bin/noir
python3 scripts/evaluate_python_inputs.py "$BASE"
python3 scripts/evaluate_python_inputs.py bin/noir
```

The new matrix generates four forms for each local assignment and
predicate pair. The mixed cases combine AND or OR, direct or assigned
conditions and direct or copied methods. They use GET and POST with
an empty and a nonempty override. A request storage subclass records
every query getter during execution. The union of both runs per method
includes the condition itself whenever Python evaluates it. Only the
checker runs the local examples. The analyzer works on source alone.

| Typed fields | Reference | Base TP / extra / missing | Branch TP / extra / missing |
| --- | ---: | ---: | ---: |
| 46 existing fixtures | 369 | 369 / 0 / 0 | 369 / 0 / 0 |
| Previous direct predicate matrix | 120 | 120 / 0 / 0 | 120 / 0 / 0 |
| Local binding fixture | 37 | 27 / 28 / 10 | 37 / 0 / 0 |
| Generated binding matrix | 144 | 108 / 108 / 36 | 144 / 0 / 0 |
| Mixed conditions | 32 | 32 / 16 / 0 | 32 / 0 / 0 |

The previous 35 method examples are included in the 46 existing fixtures.
All 197 new operation identities matched on both revisions. The three
new groups cover related patterns. Their scores describe these examples
and do not estimate precision or recall on unrelated projects.

Repeat the external comparisons from rounds 373–422. The full httpbin
field set was unchanged, with all 81 operations and 21 selected query
positives present. Both Airflow reports matched the base exactly. They
include 99 public operations and 73 reads outside the contract. The
API-only scan still missed 30 fields. Including the model files recovered
all 335 contract fields.

The parser only retains local bindings on the path it can prove. An
unknown call, mutation or control flow can end specialization. Dynamic
collections, module constants and arbitrary helper return values can
still leave extra or missing fields. Multiline choices require a
surrounding continuation such as parentheses or a call argument list.

### Cost of local method tracking

Use identical debug builds in alternating order, one fresh process per
scan on CPU 2. Compare every generated method and httpbin output with the
initial output for that binary. For the 1,000-route control use
`scripts/benchmark_python_cli.py` with 12 pairs. The other two workloads
use 24 pairs. The table reports medians.

| Workload | Base wall ms | Branch wall ms | Base CPU ms | Branch CPU ms | Base peak KiB | Branch peak KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Method aliases | 482.68 | 435.71 | 461.08 | 434.00 | 51116 | 52448 |
| httpbin | 574.43 | 541.40 | 545.22 | 525.94 | 56082 | 57876 |
| 1,000 Flask decorators | 780.98 | 769.40 | 777.10 | 766.73 | 73440 | 74470 |

Median wall time for the method matrix fell by 9.7% and median CPU time
fell by 5.9%. Peak RSS rose by 1,332 KiB on the matrix, 1,794 KiB on
httpbin and 1,030 KiB on the generated decorators. Timing and memory
numbers include CLI startup and can vary across runs.

As a separate diagnostic, sample `/proc/<pid>/status` every 4 ms for
12 alternating pairs per workload. At each process's highest observed
RSS, median anonymous memory changed by +14 KiB on the matrix, +30 KiB
on httpbin and −22 KiB on the Flask decorators. File-backed memory
changed by −980, −502 and −1,184 KiB respectively. The sampled totals
decreased in this run. Sampling can miss short peaks, so keep the
process peak figures above. The measurements do not establish a
consistent reduction in memory use.

### Local validation for rounds 423–472

The serial `just test-compact` run passed 45,832 runner, 2,245 component
and 12,557 core examples (60,634 total) with no failures, errors or
pending examples. The Python functional filter passed 506 examples.
The focused parser suite passed 80 examples. Seven scorer tests, CLI
build, format, lint and a smoke scan of 136 Crystal endpoints passed.

## Computed request keys (rounds 473–522)

Base `8a20339501ae9eeb4fd0817a2351c1bfd7603cbd` from `origin/main`.
Each round checks one behavior or validation step. Related checks share
runs. A field identity includes the HTTP method, path, name and location.

| Round | Behavior or check | Evidence |
| --- | --- | --- |
| 473 | Rescore the control fixtures. | 49 fully labeled fixtures, 325 operations and 413 fields. |
| 474 | Recheck method-dependent inputs. | Repeat the previous direct, alias and mixed matrices. |
| 475 | Establish labels independently. | Evaluate 18 fixed handlers in Flask request contexts. |
| 476 | Measure the original analyzer. | Correct routes and 18 missing fields. |
| 477 | Vary expression, access form and location. | Eight expressions, three access forms and four locations produce 96 cases. |
| 478 | Score unresolved cases separately. | The base emits three extra fields and misses five inputs. |
| 479 | Keep indirect reads separate. | Unresolved expressions stay out of literal reads. |
| 480 | Resolve a qualified constant in a subscript. | `/module` reads the page query key. |
| 481 | Resolve a qualified constant in a getter. | `/getter` reads a cookie. |
| 482 | Resolve the named getter argument. | A keyword can hold a qualified key. |
| 483 | Resolve membership. | A module constant on the left identifies the queried key. |
| 484 | Follow a renamed import through an assignment. | `/alias` reads name. |
| 485 | Assign a qualified name. | `/dotted` reads page from cookies. |
| 486 | Add a suffix to a constant. | `/sum` reads local_limit. |
| 487 | Combine a local and a module value. | `/local` reads item_name. |
| 488 | Interpolate a dotted reference. | `/format` reads X-Trace. |
| 489 | Interpolate two names. | `/assigned` reads local_sort. |
| 490 | Join adjacent text and formatted strings. | The parser recovers pre_id. |
| 491 | Follow a parameterless imported function. | `/fixed` reads locale. |
| 492 | Bind a positional argument through an import alias. | `/import` reads filter_from. |
| 493 | Call through a module alias. | `/qualified` reads filter_to. |
| 494 | Bind a keyword argument. | `/keyword` reads X-Token. |
| 495 | Reverse the order of keyword arguments. | `/pair` reads display_name. |
| 496 | Resolve globals in the defining file. | The helper on `/call` uses filter_ while the caller defines local_. |
| 497 | Resolve a same-file helper. | `/inner` uses the local prefix. |
| 498 | Pass a computed key into a mapping reader. | `/forward` reads filter_status. |
| 499 | Save an argument before reassignment. | `/snapshot` retains filter_first. |
| 500 | Respect a local overwrite. | `/shadow` reads local_order. |
| 501 | Reject partial concatenation. | An unknown suffix cannot produce a prefix-only field. |
| 502 | Reject unsupported formatting. | Cover conversions, format specifications and debug displays. |
| 503 | Distinguish text from bytes. | A bytes literal cannot become a text key. |
| 504 | Restrict binary operations. | Repetition stays unresolved. |
| 505 | Reject incomplete arguments. | Missing arguments and unknown keywords produce no inferred key. |
| 506 | Reject dynamic arguments. | Check splats and unknown names. |
| 507 | Bound helper evaluation. | A nested helper call stays unresolved. |
| 508 | Protect a shadowed import. | Cover a parameter, a local overwrite and a later assignment. |
| 509 | Protect a shadowed function. | A replacement callable cannot reuse a previous return value. |
| 510 | Reject unsupported helper shapes. | Cover async, decorated, defaulted and variadic definitions. |
| 511 | Require a single return. | Reject side effects and conditional exits. |
| 512 | Check invalidation. | An import introduces one binding, a later deletion invalidates it. |
| 513 | Distinguish writes from reads. | Skip assignment and deletion targets with computed keys. |
| 514 | Honor local overrides in mapping copies. | A computed lookup of a replaced key contributes no input. |
| 515 | Keep nested reads. | An unknown outer key does not hide the header used to compute it. |
| 516 | Check stale module values. | Compare augmentation and rebinding with their runtime values. |
| 517 | Check unresolved URL placeholders. | A template containing an unknown interpolation is not a concrete field. |
| 518 | Review the new field sets. | Compare each test family separately below. |
| 519 | Check external project results. | Repeat httpbin and both Airflow source roots. |
| 520 | Measure computed inputs. | Compare fresh processes on the 96-case matrix. |
| 521 | Check unrelated workloads. | Compare httpbin and 1,000 Flask routes. |
| 522 | Review and run repository checks. | See local validation below. |

### Reproducing the key checks

Use the same Python, Flask, Werkzeug and PyYAML versions as in rounds
373–422. Run the current checker against each binary. The checker uses
Flask test request contexts with test mappings that return the name and
location passed to a getter or subscript. The fixed handlers each return
one such value. No application server is needed. The checker only runs
the checked-in example and its own templates. Noir does not run scanned
Python files.

```sh
python3 scripts/check_python_computed_keys.py "$BASE"
python3 scripts/check_python_computed_keys.py bin/noir
python3 scripts/check_python_computed_keys.py --dynamic bin/noir
python3 scripts/check_python_method_inputs.py bin/noir
python3 scripts/evaluate_python_inputs.py bin/noir
```

The checker exits with status 1 for differences. The optional
`--dynamic` run includes known gaps and reports them explicitly.

| Typed fields | Reference | Base TP / extra / missing | Branch TP / extra / missing |
| --- | ---: | ---: | ---: |
| 49 existing fixtures | 413 | 413 / 0 / 0 | 413 / 0 / 0 |
| New Flask fixture | 18 | 0 / 0 / 18 | 18 / 0 / 0 |
| Generated key matrix | 96 | 0 / 0 / 96 | 96 / 0 / 0 |
| Dynamic cases | 5 | 0 / 3 / 5 | 0 / 0 / 5 |

All 119 new operations and 325 existing fixture operations matched on
both builds. The three removed fields were the stale `page` key after an
augmented assignment, an unresolved `bad_{__name__}` interpolation and
the old import `previous` after a replacement. The correct keys in these
cases and in the decorated function and runtime class examples remain
unresolved. The combined score across the three new groups is 114 true
positives, zero extras and five missing inputs. These related examples
measure specific behaviors and cannot establish general accuracy.

The previous method checker produced the same results for both binaries.
The external checks from rounds 373–422 preserved the full httpbin field
set, all 81 operations and the 21 selected query inputs. Both public
Airflow comparisons were identical across builds. They still report 73
real reads outside the contract and 30 missing fields without model files.
With models present, all 335 contract fields were found.

The resolver accepts complete, bounded text expressions. It follows one
direct helper call with a single return and plain parameters. Unknown
formatting, dynamic callees and ambiguous bindings remain unresolved.
A caller passes argument values to the helper. Other names are resolved
in its defining module.

### Execution time and memory

Use debug builds on the same host and pin each fresh process to CPU 2.
Three earlier compiler invocations stalled during code generation with
an earlier version of the expression evaluator. They ran on CPU 4
during both measurements. Splitting the evaluator into smaller methods
allowed the final builds to finish. Use 24 alternating pairs on the
generated matrix and httpbin and 12 pairs on the 1,000-route control in
`scripts/benchmark_python_cli.py`. Verify each matrix and httpbin sample
against that binary's initial output. The table shows medians.

| Workload | Base wall ms | Branch wall ms | Base CPU ms | Branch CPU ms | Base peak KiB | Branch peak KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Computed keys | 423.85 | 420.70 | 419.92 | 418.71 | 49118 | 50026 |
| httpbin | 541.50 | 562.52 | 538.59 | 559.12 | 54078 | 55088 |
| 1,000 Flask decorators | 693.79 | 680.06 | 680.09 | 671.28 | 71374 | 71690 |

The computed-key workload took 0.7% less wall time while its peak RSS
increased by 908 KiB. The httpbin slowdown of 3.9% repeated in another
24 pairs, with wall times of 517.33 and 536.89 ms (+3.8%), CPU times
of 514.90 and 535.34 ms and peak RSS of 54,136 and 55,096 KiB. These
measurements show a cost on the external Flask control. The results
do not establish a general speed or memory improvement.

### Local validation for rounds 473–522

The serial `just test-compact` run passed 46,114 runner, 2,255 component
and 12,710 core examples, for 61,079 total with no failures, errors or
pending examples. The Python functional filter passed 512 examples,
and the focused key-flow run passed 103. Seven scorer tests, build,
format, lint and a smoke scan of 136 Crystal endpoints passed.

## Request key updates and helper reuse (rounds 523–572)

Base `6da5e5adc9e6a25c507c75db62fe199fae38aca6` from `origin/main`.
Each row records a behavior or validation step. Related rows share test
runs. The five earlier reproductions stay separate from the new fixture.

| Round | Check | Expected behavior or measurement |
| --- | --- | --- |
| 523 | Replay the five dynamic cases on main. | Five missing fields and no extra fields. |
| 524 | Resolve the absolute import. | The interpolated key is `bad_symbols`. |
| 525 | Replace an import with a list join. | Emit `new_name` and drop `previous`. |
| 526 | Apply a module suffix. | Emit `page_size` and drop `page`. |
| 527 | Follow a replacement lambda. | Read the cookie `actual`. |
| 528 | Mask an imported module with a local class. | Read the query field `runtime`. |
| 529 | Change the module name and alias the constant. | `/alias` reads `key_labels_tag`. |
| 530 | Use a qualified import. | `/module` reads the same name from cookies. |
| 531 | Reuse an index for different module names. | Keep the two interpolations separate. |
| 532 | Scan without a known import name. | Avoid guessing the entry point name. |
| 533 | Join a tuple over an imported name. | `/sort` reads `sort-order`. |
| 534 | Copy a name before an append. | `/before` still reads `item`. |
| 535 | Derive a key after the append. | `/after` reads `item_count_max` and drops `item_max`. |
| 536 | Append two imported suffixes. | `/page` reads `page_size`. |
| 537 | Append within a handler. | `/local` reads the form field `order_id`. |
| 538 | Append an unknown value. | Drop stale local and module values. |
| 539 | Multiply a module string. | Avoid treating other operators as appends. |
| 540 | Append conditionally. | Drop the uncertain module value. |
| 541 | Replace a key conditionally. | Avoid choosing one arm. |
| 542 | Delete a module key. | Drop the old value. |
| 543 | Unpack into a module key. | Clear the previous scalar. |
| 544 | Import over a previously assigned name. | Avoid keeping the first value. |
| 545 | Define a function over a scalar. | Remove the scalar from exported keys. |
| 546 | Reuse a name inside a function. | Keep the module value intact. |
| 547 | Join a local name with a literal. | `/tuple` reads `file.name`. |
| 548 | Use an empty separator. | `/parts` reads `X-Server`. |
| 549 | Join an unordered collection. | Avoid assuming set order. |
| 550 | Mix bytes and strings. | Reject both joins and appends. |
| 551 | Use an unknown splat. | Reject the partial join. |
| 552 | Call a custom join method. | Require a literal string receiver. |
| 553 | Expand a large separator. | Stop at the 4,096-byte output bound. |
| 554 | Call a replaced function through a direct import. | `/session` omits the discarded header read. |
| 555 | Call it through a module alias. | `/qualified` reads the session cookie. |
| 556 | Return a lambda with parameters. | Reject the unsupported wrapper. |
| 557 | Call the original function from the lambda. | Avoid folding an unknown return value. |
| 558 | Read one of several class attributes. | `/namespace` reads only `X-Id`. |
| 559 | Replace a class after an attribute write. | `/replaced` reads `current` and drops `old`. |
| 560 | Shadow the built-in type constructor. | Ignore module, parameter and local replacements. |
| 561 | Supply a base class. | Avoid resolving inherited behavior. |
| 562 | Unpack dynamic namespace members. | Reject unknown class attributes. |
| 563 | Mutate a class through an alias. | Invalidate the original attribute. |
| 564 | Delete a class attribute. | Suppress the previous key. |
| 565 | Forward a computed argument. | `/forward` reads the query field `item_type`. |
| 566 | Call the same helper with different inputs. | `/bound` reads only the header `X-Order`. |
| 567 | Reuse a helper with a guarded child. | GET and POST at `/shared` have distinct fields. |
| 568 | Check the earlier key and method matrices. | Compare both revisions with Flask handler results. |
| 569 | Rescore all fully labeled Python fixtures. | Separate existing fixtures from both key fixtures. |
| 570 | Compare the frozen external examples. | Check httpbin and both Airflow source sets. |
| 571 | Measure CLI performance. | Alternate fresh processes and verify output. |
| 572 | Review the changes and run repository checks. | See validation below. |

### Accuracy and scope

Repeat the commands from rounds 473–522 with the current checker,
including `--dynamic` on both binaries. The checker also verifies the
17 new labels against request reads in Flask contexts. Only the trusted
fixtures and generated examples run in Python. Noir analyzes source
statically. Each field includes the verb, path, name and location.

| Typed fields | Reference | Base TP / extra / missing | Branch TP / extra / missing |
| --- | ---: | ---: | ---: |
| Earlier dynamic cases | 5 | 0 / 0 / 5 | 5 / 0 / 0 |
| New key update fixture | 17 | 4 / 3 / 13 | 17 / 0 / 0 |
| Earlier computed key fixture | 18 | 18 / 0 / 0 | 18 / 0 / 0 |
| Generated key matrix | 96 | 96 / 0 / 0 | 96 / 0 / 0 |
| Other 49 labeled fixtures | 413 | 413 / 0 / 0 | 413 / 0 / 0 |

The three extra fields were a derived value using a pre-append prefix,
an uncalled function's header and a previous class's attribute. The
22 targeted cases were chosen to exercise these changes. Their scores
cannot estimate accuracy on arbitrary Python applications.

The method checker returned identical results. Sorted operation and field
identities matched across builds for the frozen httpbin and Airflow source
sets described above. The Airflow contract comparison still misses 30
fields without the model files and finds all 335 with them. The source
audit confirmed the same 73 extra reads outside the contract.

The evaluator knows an imported module's name only for explicit absolute
imports. It handles literal suffixes, literal separators with ordered
string parts, single decorators that return a constant zero-argument
lambda, and three-argument `type` calls with empty bases and literal
string members. Arbitrary wrappers, inheritance, dynamic mutations and
runtime module loading remain outside this model.

### CLI performance

Use the previous debug build procedure on CPU 2 with the same three
earlier compiler processes isolated on CPU 4. No new compilation ran
during measurement. Each sample uses a fresh CLI process. Alternate
the order, validate output and take medians. For the larger key matrix,
repeat the generated handlers ten times in one file with unique route
and function numbers. Check every field against its original matrix row.

| Workload | Pairs | Base wall ms | Branch wall ms | Base CPU ms | Branch CPU ms | Base peak KiB | Branch peak KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| httpbin | 24 | 637.77 | 565.55 | 613.69 | 556.84 | 56504 | 56420 |
| 96 computed keys | 24 | 466.78 | 468.27 | 464.74 | 466.29 | 51458 | 52424 |
| 960 computed keys | 12 | 873.99 | 793.25 | 870.02 | 774.40 | 72836 | 71422 |
| 1,000 Flask decorators | 12 | 812.27 | 840.63 | 782.20 | 822.69 | 72928 | 74290 |
| 1,000 Flask decorators, repeat | 12 | 762.61 | 760.56 | 760.22 | 744.59 | 73044 | 74484 |

The branch was faster in 21 of 24 httpbin pairs. Its median wall time
fell 11.3%. A second comparison used 18 runs per binary, cycling through
all six orderings of the earlier `8a2033950` binary, this base and this
branch. Median wall times were 686.68, 614.77 and 571.06 ms, respectively.
Peak RSS was 53,078, 56,198 and 56,772 KiB. The older binary also differs
in unrelated code. This run confirms the speedup over this base and
leaves the earlier peak memory regression unresolved.

In a separate 12 pairs, sample Linux process status every 4 ms. At the
highest sampled RSS, median anonymous memory on httpbin went from
28,304 to 27,604 KiB and file-backed memory from 28,052 to 29,268 KiB.
On 96 keys the corresponding figures were 24,190 to 24,204 KiB and
26,880 to 28,394 KiB. Sampling can miss short peaks. On the larger
matrix both time and peak RSS fell. Plain decorators showed variable
timings and a repeatable increase of about 1.4 MiB in peak RSS.

### Validation for rounds 523–572

The focused key flow and helper tests passed 159 examples. The seven
scorer tests, CLI build, format, lint and a strict smoke scan of 136
Crystal endpoints passed.
The serial `just test-compact` run passed 46,635 runner, 2,259 component
and 12,888 core examples (61,782 total). The Python functional filter
passed 528 examples. Both runs had zero failures, errors and pending
examples. These local counts and measurements precede the rebase.

## Flask header sources and index memory (rounds 573–622)

Compare with `9c14ceb60`. Each round below identifies a source read,
control or measurement. Related cases share test runs.

### Source checks

Use the frozen httpbin 0.10.2 sources described in rounds 323–372.
Check the five new header observations against the handlers and their
helpers. The two authentication handlers call `check_basic_auth`.
The other three use `get_headers`, which copies the items from
`request.headers` and returns a `CaseInsensitiveDict` of the remaining
items. The range handler passes this copy to `get_request_range`.

| Round | GET path or control | Expected observation |
| ---: | --- | --- |
| 573 | Baseline | All 81 operations and 21 selected query reads, none of the five headers below |
| 574 | `/basic-auth/<user>/<passwd>` | `Authorization` |
| 575 | `/hidden-basic-auth/<user>/<passwd>` | `Authorization` |
| 576 | `/user-agent` | `user-agent` |
| 577 | `/image` | `accept` |
| 578 | `/range/<int:numbytes>` | `range` |

Run `python3 scripts/check_python_flask_headers.py bin/noir` with Flask
2.2.5 and Werkzeug 2.3.8. For each property, compare a direct read, a
request alias and a helper accepting the request. The checker runs its
own fixed handlers in test request contexts. A recording header object
captures the key each property reads, including the spelling of
`Referer`. No external project code runs in this check.

| Round | Request property | Observed header |
| ---: | --- | --- |
| 579 | `authorization` | `Authorization` |
| 580 | `user_agent` | `User-Agent` |
| 581 | `accept_mimetypes` | `Accept` |
| 582 | `accept_languages` | `Accept-Language` |
| 583 | `accept_encodings` | `Accept-Encoding` |
| 584 | `accept_charsets` | `Accept-Charset` |
| 585 | `cache_control` | `Cache-Control` |
| 586 | `pragma` | `Pragma` |
| 587 | `if_match` | `If-Match` |
| 588 | `if_none_match` | `If-None-Match` |
| 589 | `if_modified_since` | `If-Modified-Since` |
| 590 | `if_unmodified_since` | `If-Unmodified-Since` |
| 591 | `if_range` | `If-Range` |
| 592 | `range` | `Range` |
| 593 | `referrer` | `Referer` |
| 594 | `content_type` | `Content-Type` |
| 595 | `mimetype` | `Content-Type` |
| 596 | `mimetype_params` | `Content-Type` |
| 597 | `content_encoding` | `Content-Encoding` |
| 598 | `content_md5` | `Content-MD5` |
| 599 | `date` | `Date` |
| 600 | `max_forwards` | `Max-Forwards` |
| 601 | `origin` | `Origin` |
| 602 | `access_control_request_headers` | `Access-Control-Request-Headers` |
| 603 | `access_control_request_method` | `Access-Control-Request-Method` |

| Round | Check | Expected result |
| ---: | --- | --- |
| 604 | Imported factory alias | Resolve the original header mapping |
| 605 | Dictionary subclass | Follow an inherited constructor and reject a custom initializer |
| 606 | Forward a returned copy | Read `X-Passed` in the consumer |
| 607 | Copy query pairs | Preserve the query source for `page` |
| 608 | Local override | Keep `X-Remote` and exclude `X-Local` |
| 609 | Independent calls | A write to one copy leaves the other copy readable |
| 610 | Handler parameter named `request` | Ignore the default object's internal header |
| 611 | Local rebinding | Stop tracking a replaced proxy, factory or result |
| 612 | Reachability | Ignore dead code and property reads in an unused nested function |
| 613 | Method guard | Associate `Range` with GET and `Origin` with POST |
| 614 | Empty call with whitespace | Resolve a factory called as `collect( )` |
| 615 | Case and source | Keep the first header spelling in either order and both query spellings |
| 616 | Shared events | Expose a read-only window into the module index |
| 617 | Local names | Deduplicate a single name and promote on a second distinct binding |
| 618 | Short names | Preserve repeated Unicode receivers with a bounded per-parse pool |
| 619 | Regression controls | Compare earlier fixtures, generated cases and Airflow source sets |
| 620 | Index measurements | Compare allocation volume and elapsed time |
| 621 | CLI measurements | Compare elapsed time, CPU and peak RSS in fresh processes |
| 622 | Review and validation | Check the diff, focused tests and full suite |

### Accuracy

| Typed fields | Base TP / FP / FN | Branch TP / FP / FN |
| --- | --- | --- |
| Flask property checks | 0 / 0 / 75 | 75 / 0 / 0 |
| New 20-operation fixture, case-insensitive header names | 4 / 1 / 13 | 17 / 0 / 0 |
| Same fixture, exact spelling | 3 / 2 / 14 | 17 / 0 / 0 |
| Earlier two challenge fixtures | 35 / 0 / 0 | 35 / 0 / 0 |
| Earlier 49 fixtures | 413 / 0 / 0 | 413 / 0 / 0 |

The default fixture scorer compares exact spelling. Lowercase only the
header names in each set of (method, path, name, type) tuples to obtain
the case-insensitive row. The extra mismatch on `/implicit` is entirely
due to capitalization. The actual false positive on `/shadow` comes
from a local object passed as a default argument. The 75 generated
checks reuse the same 25 properties in three shapes. These selected
tests overlap in behavior and cannot estimate project-wide recall.

Factory resolution covers direct calls without supplied arguments to
a uniquely bound module function with one unconditional return. It
uses the final local bindings to carry exclusions such as a key set
to a constant. Each call gets its own copy. The analysis skips decorated
factories, generators and constructors with custom initialization.
It does not model arbitrary dictionary overrides or resolve dynamic
filter lists. The Flask property table covers single-header sources only.

Both builds found the original 325 operations and all 55 operations
in the three challenge fixtures. The computed key checks (96 standard
and five dynamic), the method checks (120 direct, 144 alias and 32 mixed
fields) and their earlier fixtures still pass. On httpbin the field set
grew by exactly the five confirmed reads. No existing field disappeared.
This is a partial set of labels for httpbin.

On Airflow Core 3.0.6 both builds found 99 public operations and 305
of 335 documented inputs with the API files alone. Adding the same
eight model files as before brings both to 335. The 73 additional reads
are unchanged. A source check traces 36 each for `content-type` and
`logical_date` to `action_logging` and one for `section` to
`requires_access_configuration`.

### Index costs

Copy `scripts/benchmark_python_index.cr` to both revisions. Build with
`scripts/compile_gate.sh crystal build --no-debug scripts/benchmark_python_index.cr --link-flags=-Wl,--no-export-dynamic -o bin/measure`.
Pass the same four input directories to each binary. Run base then branch
twice on CPU 2. Take medians over 16 measured iterations per directory
and revision, skipping the first iteration in each process. Load files
and collect garbage before timing. Measure the change in
`GC.stats.total_bytes` across indexing and generic request field extraction
over function windows. This measures cumulative allocation volume.
The driver omits Flask traversal, imported helpers and module constants,
so it resolves zero computed keys. Check accuracy separately with the CLI.

The index shares its event array through read-only slices. Most single
local names fit in one tuple. In modules of at least 4 KiB, a temporary
pool holds up to 2,048 distinct strings of at most 64 bytes each.

| Input | Base bytes | Branch bytes | Change | Base ms | Branch ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| httpbin | 885336 | 866632 | -2.1% | 17.71 | 18.04 |
| 96 computed keys | 390432 | 350960 | -10.1% | 6.52 | 6.48 |
| 960 computed keys | 4417008 | 3964136 | -10.3% | 60.74 | 62.16 |
| 1,000 Flask decorators | 6214072 | 5512872 | -11.3% | 69.13 | 72.97 |

### CLI costs

Use the same four workloads and debug build procedure as in rounds
523–572. Pin fresh processes to CPU 2, leaving three earlier compiler
processes on CPU 4 and starting no builds during measurement. Alternate
the order of binaries within each pair. Check the CLI output against
each build's reference scan and the generated expectations. All 960
operations matched their corresponding 96-case field sets.

Timing varied considerably on the large matrix, so repeat all four
comparisons with 24 additional pairs each. Each row reports medians.
Pooled rows use every sample from both runs. Wall and CPU times are
in ms. Peak RSS and its change are in KiB.

| Input | Pairs | Base wall | Branch wall | Base CPU | Branch CPU | Base RSS | Branch RSS | Wall change | RSS change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| httpbin | 24 | 560.80 | 528.60 | 558.35 | 526.67 | 56134 | 56896 | -5.7% | +762 |
| httpbin, repeat | 24 | 580.49 | 537.52 | 518.64 | 535.25 | 56118 | 57068 | -7.4% | +950 |
| httpbin, pooled | 48 | 569.40 | 532.10 | 542.36 | 530.40 | 56124 | 56976 | -6.6% | +852 |
| 96 keys | 24 | 466.20 | 483.37 | 463.31 | 472.55 | 51650 | 52428 | +3.7% | +778 |
| 96 keys, repeat | 24 | 448.58 | 433.05 | 445.22 | 430.37 | 51614 | 52698 | -3.5% | +1084 |
| 96 keys, pooled | 48 | 455.41 | 461.99 | 450.97 | 456.31 | 51640 | 52554 | +1.4% | +914 |
| 960 keys | 12 | 766.84 | 850.08 | 765.61 | 820.19 | 70262 | 70766 | +10.9% | +504 |
| 960 keys, repeat | 24 | 755.73 | 726.90 | 717.05 | 717.84 | 70448 | 70838 | -3.8% | +390 |
| 960 keys, pooled | 36 | 755.73 | 738.31 | 720.72 | 724.66 | 70350 | 70826 | -2.3% | +476 |
| 1,000 decorators | 12 | 703.79 | 708.87 | 682.60 | 706.24 | 73272 | 73260 | +0.7% | -12 |
| 1,000 decorators, repeat | 24 | 746.89 | 717.01 | 719.39 | 704.56 | 73398 | 73308 | -4.0% | -90 |
| 1,000 decorators, pooled | 36 | 739.19 | 717.01 | 712.33 | 704.56 | 73370 | 73304 | -3.0% | -66 |

The httpbin wall time decreased in both runs. Both matrices and the
plain decorator workload changed direction between runs. Avoid inferring
a general speedup. The isolated index allocated less on all four inputs
but took longer on three of them. CLI peak RSS still increased on three
inputs. The earlier memory regression remains open.

For another 12 pairs per input, sample Linux process status every 4 ms
and select the highest sampled RSS in each process. The table gives
the median anonymous and file-backed components in KiB. Sampling can
miss peaks and these separate medians need not sum to the peaks above.

| Input | Base anonymous | Branch anonymous | Base file-backed | Branch file-backed |
| --- | ---: | ---: | ---: | ---: |
| httpbin | 27582 | 27890 | 28404 | 29630 |
| 96 keys | 24194 | 24212 | 27488 | 28374 |
| 960 keys | 42922 | 42724 | 27490 | 28588 |
| 1,000 decorators | 46794 | 45988 | 26776 | 27754 |

### Validation for rounds 573–622

Review exposed duplicate header spellings, an unused nested function's
property read and a missed call with whitespace inside empty parentheses.
Regression tests now cover all three. The 211 focused examples, seven
scorer tests, CLI build, format, lint and strict 136-endpoint Crystal
smoke scan passed.
The serial `just test-compact` run passed 46,983 runner, 2,265 component
and 13,031 core examples (62,279 total). The separate Python functional
filter passed 530 examples. All counts were free of failures, errors
and pending examples. Local test counts and measurements precede the
rebase onto the updated main branch.

## Flask helper chains and resident memory (rounds 623–672)

Start from `d9620e278`. Each round covers a distinct read, control or
measurement. Related cases share builds and scans.

### Source audit

In the six Python files from httpbin 0.10.2, the GET handlers `cache`,
`cache_control` and `etag` can all call `view_get`. That view calls
`get_dict`, which constructs its dictionary before selecting keys.
It calls `get_url(request)` and `get_headers()`. The former tests three
forwarding headers, with short-circuit evaluation. The latter checks
whether `show_env` is in the query when its default flag is true.
These are possible reads on a path through each handler. They need
not all execute on every request.

Check the twelve tuples below against the baseline and branch using
`bin/noir scan <source-directory> --strict --no-log -f json`.
The table is a partial reference for httpbin.

| Round | GET path | Source | Name |
| ---: | --- | --- | --- |
| 623 | `/cache` | header | `X-Forwarded-Proto` |
| 624 | `/cache` | header | `X-Forwarded-Protocol` |
| 625 | `/cache` | header | `X-Forwarded-Ssl` |
| 626 | `/cache` | query | `show_env` |
| 627 | `/cache/<int:value>` | header | `X-Forwarded-Proto` |
| 628 | `/cache/<int:value>` | header | `X-Forwarded-Protocol` |
| 629 | `/cache/<int:value>` | header | `X-Forwarded-Ssl` |
| 630 | `/cache/<int:value>` | query | `show_env` |
| 631 | `/etag/<etag>` | header | `X-Forwarded-Proto` |
| 632 | `/etag/<etag>` | header | `X-Forwarded-Protocol` |
| 633 | `/etag/<etag>` | header | `X-Forwarded-Ssl` |
| 634 | `/etag/<etag>` | query | `show_env` |

### Runtime check

With Flask 2.2.5 and Werkzeug 2.3.8, run
`python3 scripts/check_python_helper_chains.py bin/noir`. The checker
generates a fixed Flask application and runs its handlers in local
test contexts. Every input contains the same key, `Sample`, with a
different value per location. The return value identifies the location
that reached the lookup. The two outer helpers each call a relay which
forwards the inputs as reordered keyword arguments. The test executes
only its own templates.

| Round | Entry call | Mapping | Argument style |
| ---: | --- | --- | --- |
| 635 | `readers.lookup` | `request.args` | positional |
| 636 | `readers.lookup` | `request.args` | keyword |
| 637 | `readers.lookup` | `request.form` | positional |
| 638 | `readers.lookup` | `request.form` | keyword |
| 639 | `readers.lookup` | `request.headers` | positional |
| 640 | `readers.lookup` | `request.headers` | keyword |
| 641 | `readers.lookup` | `request.cookies` | positional |
| 642 | `readers.lookup` | `request.cookies` | keyword |
| 643 | `outer` | `request.args` | positional |
| 644 | `outer` | `request.args` | keyword |
| 645 | `outer` | `request.form` | positional |
| 646 | `outer` | `request.form` | keyword |
| 647 | `outer` | `request.headers` | positional |
| 648 | `outer` | `request.headers` | keyword |
| 649 | `outer` | `request.cookies` | positional |
| 650 | `outer` | `request.cookies` | keyword |
| 651 | `qualified` | `request.args` | positional |
| 652 | `qualified` | `request.args` | keyword |
| 653 | `qualified` | `request.form` | positional |
| 654 | `qualified` | `request.form` | keyword |
| 655 | `qualified` | `request.headers` | positional |
| 656 | `qualified` | `request.headers` | keyword |
| 657 | `qualified` | `request.cookies` | positional |
| 658 | `qualified` | `request.cookies` | keyword |

| Round | Control | Expected behavior |
| ---: | --- | --- |
| 659 | Third helper reads `request.method` | Keep GET query and POST form fields separate |
| 660 | Two calls to one function | Preserve both independent inputs and keys |
| 661 | Qualified factory | Read headers through a returned dictionary |
| 662 | Parameter or local hides the imported module | Ignore the original receiver |
| 663 | Replacement of a module member | Preserve earlier calls only |
| 664 | Unreachable assignment | Retain the active import and function |
| 665 | Rebound import or local function | Drop the stale query and cookie |
| 666 | Earlier class member with the same name | Use the module function |
| 667 | Mapping updated before forwarding | Exclude the local key and keep the remote key |
| 668 | Recursive and wide call graphs | Bound traversal and preserve shallow reads |
| 669 | Existing examples and Airflow | Check earlier operation and field identities |
| 670 | Fresh CLI processes | Compare time and peak RSS on five inputs |
| 671 | Linux mapping samples | Separate executable pages from anonymous memory |
| 672 | Review and validation | Run focused tests, the full suite and Python functional checks |

### Accuracy and limits

| Typed input set | Base TP / FP / FN | Branch TP / FP / FN |
| --- | --- | --- |
| 12 selected httpbin reads | 0 / — / 12 | 12 / — / 0 |
| Generated chains | 0 / 0 / 24 | 24 / 0 / 0 |
| New 14-operation fixture | 1 / 2 / 7 | 8 / 0 / 0 |
| Three earlier challenge fixtures | 52 / 0 / 0 | 52 / 0 / 0 |
| 50 other fully labeled fixtures | 420 / 0 / 0 | 420 / 0 / 0 |

Both builds found all 81 httpbin operations and all 21 earlier selected
query reads. The complete field delta was exactly the twelve audited
additions, with no losses. The fixture false positives were reads inside
a replaced import and a replaced local function. The 24 generated cases
cover related code paths. These scores describe the selected inputs
only. The other fixture sets retained their 332 and 55 operations.
The earlier method, property and computed-key checks were unchanged.

Both Airflow Core 3.0.6 comparisons were unchanged. With the API files
alone, 99 public operations and 305 of 335 documented fields matched.
Including the same eight model files brought the total to 335. All 73
reads outside the contract still have source evidence.

The helper walker uses the module event window for an unguarded helper
and specializes the source by verb for a method guard. Cache entries
include the function row so two functions in one index stay distinct.
The resolver requires a unique module binding, including for an
imported module accessed through a single receiver. Repeated imports,
dynamic rebinding, arbitrary object methods and a fourth hop remain
outside this model.

The new third hop stops once the per-handler visit set reaches 1,024
entries, including earlier levels. Direct and second-level reads can
still follow. In a stress check, two helpers led to 160 calls to a
third function with different literal keys. The scan found all 160,
plus a later second-level header and a direct cookie. With 1,200 calls,
the limit left 1,022 deep keys and both shallower fields. Very broad
graphs can therefore still have missing inputs.

### CLI measurements

Use Crystal 1.22.0 debug builds from `just build` on Linux. Run fresh
processes pinned to CPU 2 without compilation. Alternate the order in
each pair and take medians. For the two 1,000-route projects, run
`scripts/benchmark_python_cli.py BASE BRANCH --pairs 12` with Python
and repeat with `--helpers` to put each pair of reads in its own
function. The script checks every route and both typed fields.
Use the earlier 96-key and 960-key projects and the six httpbin files.
Validate every scan against its expected field set.

The first run compared a saved copy of the baseline with the branch
at its linker output path. To control for file placement, repeat
using fresh `cp --reflink=never` copies of both binaries, verified by
`cmp`. Keep the two series separate. Times are in ms and peak RSS
from `wait4` is in KiB.

| Series | Input | Pairs | Base wall | Branch wall | Base CPU | Branch CPU | Base peak | Branch peak |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| First | httpbin | 24 | 454.37 | 447.03 | 446.03 | 444.65 | 53516 | 55386 |
| First | 96 keys | 24 | 372.17 | 376.04 | 369.75 | 373.67 | 48958 | 50484 |
| First | 960 keys | 12 | 621.94 | 619.23 | 620.57 | 616.83 | 68612 | 70584 |
| First | 1,000 decorators | 12 | 685.73 | 770.32 | 683.71 | 723.98 | 71066 | 74280 |
| First | 1,000 helpers | 12 | 873.96 | 777.45 | 855.70 | 712.92 | 78608 | 78222 |
| Copies | httpbin | 24 | 468.18 | 461.26 | 465.54 | 449.92 | 62322 | 62374 |
| Copies | 96 keys | 24 | 392.93 | 407.85 | 371.95 | 381.90 | 57334 | 57404 |
| Copies | 960 keys | 12 | 776.01 | 796.56 | 759.99 | 749.07 | 77180 | 77060 |
| Copies | 1,000 decorators | 12 | 750.23 | 776.29 | 727.48 | 752.22 | 78904 | 80726 |
| Copies | 1,000 helpers | 12 | 1069.52 | 835.86 | 1015.87 | 821.59 | 86700 | 84822 |

The helper workload ran 11.0% faster in the first comparison and
21.8% faster with matched copies. Its peak RSS fell by 386 and
1,878 KiB respectively. Plain decorators regressed in both series,
including a 3.5% slowdown and an increase of 1,822 KiB with matched
copies. The 96-key input also slowed down. Neither a general speedup
nor a general reduction in peak RSS follows from these experiments.

### Separating RSS components

Run `python3 scripts/profile_python_rss.py DIRECTORY BASE BRANCH --runs 12`
on CPU 2 separately from the timing tests. The sampler reads Linux
`/proc/PID/smaps`, sleeps 4 ms between samples and selects the highest
observed total for each process. It assigns anonymous pages first,
including those inside file mappings. Code and data below are the
remaining executable and non-executable pages mapped from the CLI
binary. Other mappings are omitted. The values are independent
medians in KiB. Sampling can miss peaks and adds overhead.

| Series | Input | Base anonymous | Branch anonymous | Base code | Branch code | Base data | Branch data |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First | httpbin | 25876 | 25790 | 20572 | 22084 | 4468 | 4486 |
| First | 96 keys | 22080 | 22090 | 19740 | 21278 | 4460 | 4372 |
| First | 960 keys | 41972 | 41996 | 19912 | 21264 | 4500 | 4484 |
| First | 1,000 decorators | 45534 | 45804 | 18564 | 20572 | 4476 | 4466 |
| First | 1,000 helpers | 52580 | 50310 | 19010 | 21366 | 4500 | 4376 |
| Copies | httpbin | 25896 | 25754 | 27876 | 27942 | 5940 | 5912 |
| Copies | 96 keys | 22030 | 22102 | 26708 | 26738 | 5952 | 5854 |
| Copies | 960 keys | 41964 | 41988 | 26484 | 26712 | 6008 | 5914 |
| Copies | 1,000 decorators | 45522 | 45548 | 24310 | 25898 | 5864 | 5864 |
| Copies | 1,000 helpers | 52586 | 50316 | 25572 | 26314 | 5902 | 5842 |

Helper scans consistently used 2,270 KiB less anonymous memory.
With matched copies on plain decorators, the anonymous difference was
26 KiB and the executable code difference was 1,588 KiB. The code
mapping accounts for most of that sampled increase.

To investigate the previous round, repeat the same sampling on its
saved baseline (`9c14ceb60`) and a fresh build of the changes before
the rebase. To reconstruct that source, apply just the twelve files
changed in PR #4833 to its original baseline. Also run a copy made
with `strip --strip-debug` and compare the executable load segment
byte for byte. Then repeat with verified byte-identical copies of both
unstripped binaries, keeping the linker output as a third control.
Each series used 12 processes per binary and input.

| Previous comparison | Input | Total | Anonymous | Code | Data |
| --- | --- | ---: | ---: | ---: | ---: |
| Saved base | httpbin | 52922 | 27604 | 18484 | 4152 |
| Rebuilt branch | httpbin | 56722 | 27682 | 21988 | 4496 |
| Debug sections removed | httpbin | 53500 | 27634 | 19006 | 4218 |
| Base copy | httpbin | 63312 | 27596 | 27478 | 5780 |
| Branch copy | httpbin | 63932 | 27876 | 27200 | 6168 |
| Same branch, linker output | httpbin | 56310 | 27658 | 21678 | 4512 |
| Saved base | 96 keys | 48194 | 24200 | 17346 | 4088 |
| Rebuilt branch | 96 keys | 51804 | 24198 | 20596 | 4526 |
| Debug sections removed | 96 keys | 48914 | 24198 | 17888 | 4224 |
| Base copy | 96 keys | 58410 | 24224 | 26064 | 5698 |
| Branch copy | 96 keys | 58886 | 24196 | 26250 | 6104 |
| Same branch, linker output | 96 keys | 52296 | 24202 | 21002 | 4480 |

On httpbin, 3,504 KiB of additional executable pages accompanied
the initial 3,800 KiB increase. Even the byte-identical branch copy
and linker output differed by 7,622 KiB in total. Removing debug
sections changed the file and did not isolate the effect of debug
information. In eight more pairs on the same branch copy, alternating
a full sequential read with per-file `POSIX_FADV_DONTNEED` advice
before each run gave sampled totals of 53,194 and 53,264 KiB.
The advice is a hint and cannot guarantee a cold cache. These tests
locate the largest variation in file-backed mappings. They leave
the underlying OS behavior and the remaining RSS regression open.

### Validation for rounds 623–672

Review caught inactive writes blocking resolution and repeated checks
of the same module's mapping constructors. The focused tests passed
220 examples. The eight Python tests for scoring and memory accounting,
`just check`, `just build` and the strict 136-endpoint Crystal smoke
scan passed.
The serial `just test-compact` run passed 47,298 runner, 2,270 component
and 13,184 core examples (62,752 total). The Python functional filter
passed 538 examples. Both runs had zero failures, errors or pending
examples. Local results and benchmarks precede the rebase.

## ASGI request inputs and Flask route costs (rounds 673–722)

The baseline was `7f0291467`. Each round below checks a distinct
handler or comparison. Related cases share scans and builds.

### Runtime reference

Run `python scripts/check_python_asgi_inputs.py bin/noir` with
FastAPI 0.115.12, Starlette 0.46.2 and PyYAML. The script creates its
own two apps. It invokes only the generated handlers, passing a
Starlette request with a different value for the same key in the query,
headers and cookies. The returned value identifies the mapping read.
This tests handler logic without network traffic or HTTP dispatch.

The saved case reads before rebinding. The later case reads a local
dictionary before assigning a request mapping to the same variable.
The constant case uses a module key. The copy case overwrites an
internal key in a dictionary copy. The chain case aliases both the
request and its mapping. The computed case concatenates two strings.
Each handler has one expected field named `sample`.

| Round | Framework | Mapping | Case | Baseline | Candidate |
| ---: | --- | --- | --- | --- | --- |
| 673 | FastAPI | `query_params` | saved | FN | TP |
| 674 | FastAPI | `query_params` | later | TP + FP | TP |
| 675 | FastAPI | `query_params` | constant | FN | TP |
| 676 | FastAPI | `query_params` | copy | FN | TP |
| 677 | FastAPI | `query_params` | chain | FN | TP |
| 678 | FastAPI | `query_params` | computed | FN | TP |
| 679 | FastAPI | `headers` | saved | FN | TP |
| 680 | FastAPI | `headers` | later | TP + FP | TP |
| 681 | FastAPI | `headers` | constant | FN | TP |
| 682 | FastAPI | `headers` | copy | FN | TP |
| 683 | FastAPI | `headers` | chain | FN | TP |
| 684 | FastAPI | `headers` | computed | FN | TP |
| 685 | FastAPI | `cookies` | saved | FN | TP |
| 686 | FastAPI | `cookies` | later | TP + FP | TP |
| 687 | FastAPI | `cookies` | constant | FN | TP |
| 688 | FastAPI | `cookies` | copy | FN | TP |
| 689 | FastAPI | `cookies` | chain | FN | TP |
| 690 | FastAPI | `cookies` | computed | FN | TP |
| 691 | Starlette | `query_params` | saved | TP | TP |
| 692 | Starlette | `query_params` | later | TP | TP |
| 693 | Starlette | `query_params` | constant | FN | TP |
| 694 | Starlette | `query_params` | copy | TP | TP |
| 695 | Starlette | `query_params` | chain | TP | TP |
| 696 | Starlette | `query_params` | computed | TP | TP |
| 697 | Starlette | `headers` | saved | TP | TP |
| 698 | Starlette | `headers` | later | TP | TP |
| 699 | Starlette | `headers` | constant | FN | TP |
| 700 | Starlette | `headers` | copy | TP | TP |
| 701 | Starlette | `headers` | chain | TP | TP |
| 702 | Starlette | `headers` | computed | TP | TP |
| 703 | Starlette | `cookies` | saved | TP | TP |
| 704 | Starlette | `cookies` | later | TP | TP |
| 705 | Starlette | `cookies` | constant | FN | TP |
| 706 | Starlette | `cookies` | copy | TP | TP |
| 707 | Starlette | `cookies` | chain | TP | TP |
| 708 | Starlette | `cookies` | computed | TP | TP |

Both builds found all 36 routes. Field counts went from 18 TP,
3 FP and 18 FN to 36 TP, 0 FP and 0 FN. The three extra fields
were local reads of `internal`. These are targeted cases with
shared patterns across mappings. They do not estimate population
precision or recall.

### Additional checks

| Round | Fixture or workload | Check |
| ---: | --- | --- |
| 709 | FastAPI `/ordered` | Keep the read between two local bindings |
| 710 | FastAPI `/aliases` | Resolve the imported Starlette request alias |
| 711 | FastAPI `/copied` | Follow a qualified request annotation and exclude a local write |
| 712 | FastAPI `/body` | Keep the JSON field read before rebinding |
| 713 | FastAPI `/upload` | Read the form file list inside an async context manager |
| 714 | FastAPI `/scopes` | Exclude the nested parameter, dead arm and unreachable read |
| 715 | FastAPI `/local` | Ignore a foreign receiver and a replaced request |
| 716 | FastAPI `/model` | Check a local Request model against its OpenAPI schema |
| 717 | Starlette `/read` | Use the last module value and ignore signature defaults |
| 718 | Starlette `/scoped` | Prefer the local constant |
| 719 | Starlette `/dynamic` | Leave a request-dependent header name unresolved |
| 720 | Starlette `/detail` | Resolve a module constant from a class method |
| 721 | Ordinary Flask decorators | Compare three revisions in all six orders |
| 722 | Resource measurements | Compare strict CLI scans and sampled Linux mappings |

I called the thirteen handler examples locally, using pre-parsed
`FormData` for the upload, and inspected FastAPI's generated schema
for the model. The local Pydantic model declares two JSON fields,
`headers` and `command`. Reading `payload.headers.get("internal")`
does not read an HTTP header. The first implementation also reported
a header from a Starlette default argument. Handler event ranges now
begin at the body, leaving the default expression in the module index.

Two more handlers cover an issue found in source review. When the
last expansion is `**req.path_params`, the route placeholder wins over
the same key in an earlier `**req.query_params`. With the two sources
reversed, the query value can win. Both cases use `item` as the
placeholder and supply different query and path values.

### Accuracy and regression checks

Run `python scripts/evaluate_python_inputs.py bin/noir`. The score
uses exact method, URL, field name and location tuples. The seven
challenge fixtures include the four previous Flask sets and the
three new fixtures. The two runtime and fixture comparisons share
patterns, so their error reductions should be reported separately.

| Group | Fixtures | Routes matched | Base TP / FP / FN | Candidate TP / FP / FN |
| --- | ---: | ---: | ---: | ---: |
| Existing labeled | 50 | 332 / 332 | 420 / 0 / 0 | 420 / 0 / 0 |
| Challenge | 7 | 83 / 83 | 65 / 6 / 13 | 78 / 0 / 0 |

I also scanned all 133 fixture directories beginning with fastapi,
starlette, fastmcp, flask or quart. Sorted method, URL and typed field
lists changed only for the three new fixtures. This comparison includes
unlabeled examples and checks stability only. The previous Flask
runtime checks for methods, headers, helper chains, computed keys and
dynamic keys passed. In httpbin 0.10.2, the 81 routes and the full
typed field set stayed unchanged. All 21 reviewed query reads matched.

### Airflow Core 3.0.6

Reuse the two source sets and the `/api/v2/` OpenAPI comparison from
rounds 623–672. Both revisions matched all 99 operations. Without the
eight model sources both matched 305 of 335 declared fields. With
them both matched all 335. In each configuration the number of
additional fields outside the contract rose from 73 to 227. With
models this lowers contract precision from 82.11% to 59.61%.

I traced the 36 affected operations through the route dependencies
to `action_logging` in `airflow/api_fastapi/logging/decorators.py`.
The returned function expands the query first and path second, then
conditionally updates the copy with masked JSON. With no body update,
the logger tests `is_paused`, reads `task_id` and `dag_id`, and reads
`run_id` with a fallback to `dag_run_id`.

The first implementation reported all five keys on every operation.
Checking each route's placeholders against those five keys excluded
14 occurrences of `dag_id`, eight of `dag_run_id` and four of `task_id`.
The remaining 154 tuples exactly matched the added fields in both
scans. These are potential reads in a shared dependency. They are
not declared API parameters, and some requests will skip them.
This is a static source check. I did not start Airflow or exercise
these operations over HTTP.

### Performance and memory

Use debug builds from `just build` and byte-verified executable copies.
Use fresh processes pinned to CPU 2 and strict JSON output, with no
builds running. Values are independent medians. Wall and CPU times
are milliseconds. Peak RSS comes from `wait4` in KiB. Every benchmark
checks route and field results. Variations across runs can exceed
small changes in the medians.

For the three-way test, use the same 1,000-route Flask file from
`scripts/benchmark_python_cli.py` and call its `measure` function on
all six permutations of the previous baseline (`d9620e278`), current
baseline and candidate, four times. The saved older binary includes
other revision differences. The three-way result cannot isolate a
single prior commit.

| Revision | Runs | Wall | CPU | Peak RSS |
| --- | ---: | ---: | ---: | ---: |
| Previous baseline | 24 | 588.99 | 573.33 | 75830 |
| Current baseline | 24 | 563.23 | 560.61 | 78738 |
| Candidate | 24 | 563.83 | 562.53 | 79236 |

Alternate the order for each pair in the following tests. Regenerate
the plain and helper files using the benchmark CLI. Use the same
httpbin, computed key matrix and repeated matrix as in rounds 623–672.
For the additional FastAPI case, generate one module with a FastAPI
app, importing `Request` from FastAPI. Repeat the following definition
for each integer `N` from 0 through 999, replacing both occurrences.

```python
@app.get("/items/N")
async def items_N(req: Request):
    params = req.query_params
    return params.get("page"), req.headers.get("X-Trace")
```

| Input | Pairs | Base wall | New wall | Base CPU | New CPU | Base RSS | New RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| FastAPI requests | 12 | 611.99 | 516.96 | 610.18 | 513.88 | 72440 | 73144 |
| Flask decorators | 12 | 591.28 | 583.16 | 577.37 | 567.12 | 79002 | 79142 |
| Flask helpers | 12 | 619.17 | 622.15 | 606.94 | 598.13 | 83500 | 84042 |
| httpbin | 24 | 404.35 | 401.08 | 402.41 | 399.18 | 60596 | 62482 |
| 96 keys | 24 | 331.23 | 327.43 | 329.67 | 325.80 | 55774 | 57622 |
| 960 keys | 12 | 553.54 | 542.04 | 548.23 | 540.38 | 75542 | 77554 |

FastAPI request scans took 15.5% less wall time. The earlier slowdown
on ordinary Flask routes did not repeat consistently. Relative to
the current baseline, the two plain scans changed by +0.1% and
−1.4%. The runs give little evidence for a consistent Flask speedup.

In a separate pass, use `scripts/profile_python_rss.py` with 12 runs
per binary and input. Sample Linux process mappings as in round 671.
The table gives medians in KiB at each run's highest sampled total.

| Input | Base anonymous | New anonymous | Base code | New code |
| --- | ---: | ---: | ---: | ---: |
| FastAPI requests | 38758 | 37630 | 25898 | 27198 |
| Flask decorators | 45564 | 45290 | 24840 | 25466 |
| Flask helpers | 50316 | 49272 | 24882 | 26348 |
| httpbin | 25726 | 25636 | 26120 | 28248 |
| 96 keys | 22102 | 21984 | 25048 | 26918 |
| 960 keys | 41942 | 41980 | 25300 | 27176 |

Peak RSS rose by 140 to 2,012 KiB across the comparisons with the
current baseline. Sampled anonymous memory fell by 1,128 KiB for
FastAPI and 1,044 KiB for Flask helpers. Resident executable pages
increased in all six samples. The samples can miss peaks, and OS
mapping behavior varies even for identical files.

### Verification

`just check`, `just build`, 222 focused Crystal examples, eight Python
tests for scoring and memory accounting, and a strict smoke scan of
136 Crystal endpoints passed.
The first full run found one incorrect technology count in the new
FastAPI fixture. Its two imports trigger both FastAPI and Starlette
detection. After correcting that count, serial `just test-compact`
passed 47,388 runner, 2,285 component and 13,243 core examples
(62,916 total). The Python functional filter passed 544 examples.
Local measurements and counts precede the rebase onto the FastStream
change.

## FastAPI logging dependencies (rounds 723–772)

Baseline `a99c48f0e`. Each round checks a separate handler, guard
or measurement. Related checks share builds and scans.

### Two views of a request

A source inventory should keep reads made by logging code. Those
reads can be useful to a reviewer even when the application does
not declare the fields as API parameters. A FastAPI dependency in
`dependencies=[Depends(...)]` can run solely for its side effects.

For a recognized logging dependency, query, header and cookie reads
keep their original name and type in the inventory. A `logging-only`
parameter tag from `python_fastapi` identifies the dependency file and
definition line. To inspect them in a JSON scan, use

```sh
jq '.endpoints[] | .url as $url | .params[] |
    select(any(.tags[]; .name == "logging-only" and .tagger == "python_fastapi")) |
    [$url, .param_type, .name]' report.json
```

The OpenAPI 2 and 3 exporters omit these tagged reads. Explicit
signature fields, other dependency inputs, direct handler reads and
security dependencies retain priority. The source-only comparison
from `scripts/evaluate_python_inputs.py --compare` continues to score
the entire inventory. Filtering this score would hide a change in
source coverage.

Classification is conservative and syntactic. The supported cases
include Python logging functions, a logger created by `getLogger`
and a recognized imported audit record constructed with an event and
passed to a dependency argument's `add` method. Unknown effects,
validation, state writes, returned values or mandatory request
lookups keep the inputs in the contract. Unrecognized logging
wrappers can still add noise. The analysis cannot prove the runtime
behavior of imported model classes and formatting helpers. It does
not infer that arbitrary middleware is safe to ignore.

### Runtime checks

Run `python scripts/check_python_logging_inputs.py bin/noir` with
FastAPI 0.115.12 and Starlette 0.46.2. The script builds its own
module, resolves the dependency through each FastAPI route and
invokes the function with distinct query, header and cookie values
for `sample`. A log recorder checks which value was read. Controls
also check rejection, forwarding, return values, request state and
handler reads. The Security case tests the conservative export rule.
No server is started.

Each route has one source field. The expected action applies to the
generated API parameter. The JSON inventory retains the field in
both cases. Swagger 2 represents cookies using the Cookie header.

| Round | Source | Case | API parameter |
| ---: | --- | --- | --- |
| 723 | `query_params` | `module` | Omit |
| 724 | `query_params` | `alias` | Omit |
| 725 | `query_params` | `logger` | Omit |
| 726 | `query_params` | `local` | Omit |
| 727 | `query_params` | `factory` | Omit |
| 728 | `query_params` | `level` | Omit |
| 729 | `query_params` | `guard` | Keep |
| 730 | `query_params` | `forward` | Keep |
| 731 | `query_params` | `returns` | Keep |
| 732 | `query_params` | `state` | Keep |
| 733 | `query_params` | `shared` | Keep |
| 734 | `query_params` | `security` | Keep |
| 735 | `headers` | `module` | Omit |
| 736 | `headers` | `alias` | Omit |
| 737 | `headers` | `logger` | Omit |
| 738 | `headers` | `local` | Omit |
| 739 | `headers` | `factory` | Omit |
| 740 | `headers` | `level` | Omit |
| 741 | `headers` | `guard` | Keep |
| 742 | `headers` | `forward` | Keep |
| 743 | `headers` | `returns` | Keep |
| 744 | `headers` | `state` | Keep |
| 745 | `headers` | `shared` | Keep |
| 746 | `headers` | `security` | Keep |
| 747 | `cookies` | `module` | Omit |
| 748 | `cookies` | `alias` | Omit |
| 749 | `cookies` | `logger` | Omit |
| 750 | `cookies` | `local` | Omit |
| 751 | `cookies` | `factory` | Omit |
| 752 | `cookies` | `level` | Omit |
| 753 | `cookies` | `guard` | Keep |
| 754 | `cookies` | `forward` | Keep |
| 755 | `cookies` | `returns` | Keep |
| 756 | `cookies` | `state` | Keep |
| 757 | `cookies` | `shared` | Keep |
| 758 | `cookies` | `security` | Keep |

Both revisions found all 36 routes and source fields. Before the
change each exporter included 18 logging-only inputs. Afterwards
both retained all 18 controls and omitted all 18 logging-only inputs.
The generated checks validate the supported patterns, and do not
estimate a population-wide error rate.

### Integration and review

| Round | Check | Expected behavior |
| ---: | --- | --- |
| 759 | Logging dependency before a guard | Keep the shared field |
| 760 | Guard before a logging dependency | Keep the shared field |
| 761 | Explicit signature | Preserve the declared input |
| 762 | Result of Depends consumed as an argument | Isolate the cached side-effect result |
| 763 | Imported factory and audit model | Identify the saved record |
| 764 | Nested validation | Preserve the nested header |
| 765 | Same name in two mappings | Keep the handler header apart from the logged query |
| 766 | App middleware | Keep its private read out of route inputs |
| 767 | Chained logger factory | Treat the resulting custom object as unknown |
| 768 | Missing mandatory header | Preserve the input that can raise a key error |
| 769 | Two endpoint contributions | Remove the marker when another source uses the input |
| 770 | Airflow Core with and without model sources | Compare both exported formats to the reference |
| 771 | Fresh CLI processes | Check elapsed time, CPU time and peak RSS |
| 772 | Linux memory samples | Separate anonymous and executable pages |

The first implementation dropped a header read by subscript next
to an unrelated logging call. Invoking that dependency with no
header raised `KeyError`. The final version keeps that input.
A known local dictionary lookup protected by a matching membership
test can still be identified as a logging read.

### Airflow Core 3.0.6

Use the two source sets from rounds 623–672, with the contract
outside the scan root. For each source set run
`bin/noir scan DIR --strict --no-log -f FORMAT` for `json`, `oas2` and
`oas3`. Compare the exported operations under `/api/v2/` to the
published contract by method and path. For inline query, header,
cookie and path parameters compare name and location within each
operation. These counts exclude request bodies. All four export
comparisons matched 99 operations without additions or omissions.

| Source set | Format | Base TP / FP / FN | Candidate TP / FP / FN |
| --- | --- | ---: | ---: |
| Core | OpenAPI 2 | 305 / 226 / 30 | 305 / 0 / 30 |
| Core | OpenAPI 3 | 305 / 226 / 30 | 305 / 0 / 30 |
| Core with eight models | OpenAPI 2 | 335 / 226 / 0 | 335 / 0 / 0 |
| Core with eight models | OpenAPI 3 | 335 / 226 / 0 | 335 / 0 / 0 |

The 226 fields removed from each export were exactly the tagged
inventory tuples. The shared dependency reads `content-type`,
`logical_date`, `is_paused` and `run_id` on 36 operations each,
`task_id` on 32, `dag_run_id` on 28 and `dag_id` on 22. These counts
include the 154 potential reads from mapping expansion in the last
round and 72 earlier reads. The evidence comes from one repeated
dependency, so these counts do not represent 226 independent bugs.

Both raw inventories still have 227 additional fields compared
with the contract. The extra query input `section` in an access
check remains untagged. On that operation it shares its name with
a path placeholder. Both exporters already drop that query field
during path normalization. With model sources, inventory precision
remains 59.61% and export precision goes from 59.71% to 100% on this
reference. Omitting the models still costs 30 declared inputs.

### Performance and memory

Use debug builds from `just build` and identical copy procedures for
both executables. Pin fresh processes to CPU 2 and alternate the order
for 12 pairs. Check the output on every run. The table reports
independent medians for elapsed and CPU time in ms and peak RSS from
`wait4` in KiB. No builds ran during the measurements.

Reuse the 1,000 FastAPI Request handlers and plain Flask decorators
from rounds 673–722. For the logging case, generate 1,000 FastAPI
GET handlers at `/items/N`, each reading `req.query_params.get("page")`.
Each decorator supplies `dependencies=[Depends(observe)]` with one
shared dependency that calls `logging.info(req.query_params.get("trace"))`.
The JSON output gains evidence tags. The OpenAPI output loses
the logging parameters, so output volumes differ.

| Input | Format | Base wall | New wall | Base CPU | New CPU | Base RSS | New RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| FastAPI request | JSON | 568.13 | 550.76 | 566.24 | 548.84 | 69868 | 72458 |
| Plain Flask | JSON | 598.63 | 621.53 | 597.29 | 608.69 | 76392 | 78862 |
| FastAPI logging | JSON | 555.88 | 550.42 | 535.16 | 547.92 | 69012 | 72422 |
| FastAPI logging | OpenAPI 3 | 606.05 | 582.75 | 600.99 | 580.00 | 70324 | 73226 |
| Airflow with models | OpenAPI 3 | 2278.97 | 2239.74 | 2236.09 | 2193.87 | 112298 | 115486 |

Run `scripts/profile_python_rss.py` separately on the four JSON
workloads with eight runs per binary. The values below are median
KiB at each run's highest sampled total.

| Input | Base anonymous | New anonymous | Base executable | New executable |
| --- | ---: | ---: | ---: | ---: |
| FastAPI request | 37696 | 37580 | 24902 | 26904 |
| Plain Flask | 45368 | 45538 | 22606 | 24904 |
| FastAPI logging | 36720 | 37016 | 24508 | 26794 |
| Airflow with models | 71372 | 71482 | 30008 | 33428 |

Peak RSS increased by 2,470 to 3,410 KiB in the paired comparisons.
Anonymous memory changed by −116 to +296 KiB in the separate samples.
Resident executable pages increased by 2,002 to 3,420 KiB. Sampling
can miss peaks and file-backed residency can vary with OS behavior.

In 24 more alternating pairs using `scripts/benchmark_python_cli.py`
on plain Flask, wall time went from 609.24 to 620.12 ms (+1.8%),
CPU time from 605.88 to 605.16 ms and peak RSS from 73,866 to
74,962 KiB. Both series show slower elapsed time for Flask. The
CPU difference did not repeat consistently.

### Verification

The 58 fully labeled Python fixtures matched all 419 routes and
504 fields on both revisions. The sorted route and field lists
for 133 directories covering FastAPI, Starlette, FastMCP, Flask and
Quart were identical. All previous ASGI and Flask runtime comparisons
passed. The httpbin source inventory stayed unchanged.

The local run passed `just check`, `just build`, 62 focused Crystal
examples, eight Python tests and a strict 136-endpoint Crystal smoke
scan. Serial `just test-compact` passed 47,416 runner, 2,303 component
and 13,298 core examples (63,017 total). The Python functional filter
passed 546 examples. Local counts and measurements precede the rebase.

## FastAPI query aliases without model sources (rounds 773–822)

Base `657d6677f` on `origin/main`. When a dependency factory uses
`column.name`, a declared SQLAlchemy column still provides the best
evidence. A literal alias wins over the fallback. If a model resolves
but its member is ambiguous, the analyzer leaves that alias unknown.

When the model import cannot be resolved, inference requires all of
the following.

- An unambiguous class-like import and an unmodified public attribute.
- A factory argument annotated with a supported SQLAlchemy column
  type. A conditional type import must be under a verified positive
  `typing.TYPE_CHECKING` guard.
- A single parameter in the returned callable and a FastAPI `Query`
  alias derived from the column name. Conditional markers must agree.
- A `Depends` argument with the same name as the attribute.

The JSON inventory marks these fields `conditional` with tagger
`python_fastapi`. OpenAPI includes the inferred names. A missing model
can still map the attribute to a different physical name. Supplying
the model is the way to settle that ambiguity.

### Generated applications

Run `python scripts/check_python_column_inputs.py bin/noir` with
FastAPI 0.115.12 and SQLAlchemy 2.0.41. The script generates each
application locally and calls FastAPI's OpenAPI builder without
starting a server. It scans each application twice, first with the
API alone and then with the model. The analyzer never executes it.

Each numbered cell covers one generated application. The columns
exercise direct access, local assignment, omitted fallback argument,
explicit `None`, empty string and a conditional marker respectively.

| Type in the factory | Direct | Assigned | Omitted | None | Empty | Conditional |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Imported Column | 773 | 774 | 775 | 776 | 777 | 778 |
| Qualified Column | 779 | 780 | 781 | 782 | 783 | 784 |
| Aliased ColumnElement | 785 | 786 | 787 | 788 | 789 | 790 |
| Guarded ColumnElement | 791 | 792 | 793 | 794 | 795 | 796 |
| Guarded alias via typing.TYPE_CHECKING | 797 | 798 | 799 | 800 | 801 | 802 |

The base missed `state` in all 30 API-only scans. The candidate
recovers it in all 30. Both preserve the explicit alias `client`.
The `/renamed` control intentionally has a different handler name.
Its query key `physical` remains unknown in each API-only scan.
Both builds find all three inputs once the model is supplied.

| Round | Check | Expected result |
| ---: | --- | --- |
| 803 | Dynamic physical name on an available model | Omit |
| 804 | Explicit physical name on an available model | Use the mapped name |
| 805 | Imported Annotated alias | Match the consuming argument |
| 806 | Rebound model or overwritten attribute | Omit |
| 807 | Unrelated type or missing annotation | Omit |
| 808 | Unverified guard or opposite branch | Omit |
| 809 | Conflicting type imports or assignments | Omit |
| 810 | Unknown fallback argument | Omit |
| 811 | Reassigned column argument | Omit |
| 812 | Decorator dependency or Security | No name inference |
| 813 | Header or unrelated Query | No name inference |
| 814 | Formatted name | Require a resolved column |
| 815 | Extra parameter on returned callable | Keep independent inputs |
| 816 | Unpacked options or different marker on second arm | No name inference |
| 817 | Shared marker with different call arguments | Keep aliases separate |
| 818 | Long or numerous marker expressions | Bound syntax cache |
| 819 | Airflow Core API | Compare both exported formats |
| 820 | Airflow UI | Validate additional keys independently |
| 821 | Existing fixtures and runtime comparisons | Check for regressions |
| 822 | Allocations, elapsed time, CPU and RSS | Compare matched builds |

### Airflow Core 3.0.6

Use the same 156 Python files and the same eight additional model
files as in the previous round. Keep both reference documents outside
the scanned trees. Compare method, path, name and location for query,
header, cookie and path parameters. Request bodies are outside this
comparison.

| Reference and source set | Base TP / FP / FN | Candidate TP / FP / FN |
| --- | ---: | ---: |
| Public v2 API alone, OpenAPI 2 and 3 | 305 / 0 / 30 | 335 / 0 / 0 |
| Public v2 API with models, OpenAPI 2 and 3 | 335 / 0 / 0 | 335 / 0 / 0 |
| UI alone, JSON and both exports | 52 / 0 / 3 | 55 / 0 / 0 |
| UI with models, JSON and both exports | 54 / 0 / 1 | 55 / 0 / 0 |

All 99 public operations match. The 30 recovered inputs come from
seven GET operations covering asset events (5), DAG warnings (2),
DAG runs (2), task instances (6), mapped instances (5), DAG versions
(3) and event logs (7). They share one factory. Exactly these 30
public inputs carry the inference tag without model files. None
carry it with the models. Both JSON inventories still contain 226
logging-only reads and the additional `section` input described above.

The separate `_private_ui.yaml` reference confirms `dag_id` on
`/ui/backfills` and `state` and `run_type` on `/ui/grid/{dag_id}`.
The eight model files cover the grid fields but omit Backfill.

### Allocation and CLI measurements

The analyzer retains at most 128 parsed marker expressions of up to
1,024 bytes each. Each invocation binds arguments independently. The
source index sizes parameter arrays from the syntax tree and reuses
its existing short-name pool for parameter names and annotations.

For a separate allocation check, prepare 1,000 invocations of
`Depends(make("filterN"))` and bind them against one factory with
`Query(alias=key, default=None) if key else Query(alias=key)`.
Start with an empty marker cache on the candidate, check each alias
and measure the change in `GC.stats.total_bytes` across the loop.
The median of nine samples fell from 4,981,744 to 742,528 bytes.
This includes binding and excludes parsing the invocations.

With a fresh `PythonSourceIndex.new` per source, the corresponding
median allocated bytes changed from 5,216,208 to 5,102,480 for the
request workload, 5,063,648 to 5,068,816 for Flask, 4,164,944 to
4,050,592 for logging and 3,238,112 to 3,165,120 for factories.

Use the same CLI workloads and procedure as rounds 723–772. For
factories, generate 1,000 GET handlers with distinct `filterN`
aliases as above and verify each key against its route. Pin fresh
debug builds to CPU 2, alternate the order for 12 pairs and validate
every output. Time columns show medians in ms. RSS is the median
process peak in KiB from `wait4`.

| Input | Format | Base wall | New wall | Base CPU | New CPU | Base RSS | New RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| FastAPI request | JSON | 599.34 | 576.86 | 583.75 | 569.02 | 71588 | 72698 |
| Plain Flask | JSON | 653.22 | 616.85 | 637.98 | 613.09 | 77856 | 79390 |
| FastAPI logging | JSON | 626.15 | 558.46 | 572.99 | 556.39 | 71358 | 72720 |
| FastAPI logging | OpenAPI 3 | 637.33 | 620.93 | 622.51 | 615.26 | 72518 | 73396 |
| FastAPI factories | JSON | 960.86 | 919.18 | 927.35 | 901.63 | 71494 | 70366 |
| Airflow with models | OpenAPI 3 | 2222.56 | 2219.30 | 2169.21 | 2175.81 | 114782 | 116320 |
| Airflow API alone | OpenAPI 3 | 1846.86 | 1859.48 | 1800.01 | 1801.36 | 95996 | 97690 |

The factory workload saved 4.3% elapsed time and 1,128 KiB peak
RSS. The API-only scan took 0.7% longer and used 1,694 KiB more
peak RSS. The direction of peak RSS varied by workload.

Measure JSON scans separately with `scripts/profile_python_rss.py`
and eight runs per binary. Values are median KiB at the highest
sampled RSS in each run.

| Input | Base anonymous | New anonymous | Base executable | New executable |
| --- | ---: | ---: | ---: | ---: |
| FastAPI request | 37672 | 37572 | 26064 | 27072 |
| Plain Flask | 45326 | 45464 | 24250 | 25242 |
| FastAPI logging | 37048 | 36906 | 26024 | 27130 |
| FastAPI factories | 36492 | 34322 | 26536 | 27708 |
| Airflow with models | 71520 | 71452 | 31486 | 32842 |
| Airflow API alone | 55382 | 55424 | 31472 | 33232 |

The factory sample saved 2,170 KiB of anonymous memory. Other
anonymous medians changed by −142 to +138 KiB. The largest increases
were in file-backed executable pages. Sampling can miss peaks.

To check repeatability, copy the two binaries from rounds 723–772,
verify each copy with `cmp` and rerun the four earlier JSON profiles.
The change in resident executable pages ranged from −578 to +136 KiB
on this rerun, compared with +2,002 to +3,420 KiB previously. The
earlier size of that increase did not reproduce.

### Verification

Both builds matched all 419 routes and 504 fields in the 58 labeled
fixtures. The same 133 fixture directories produced identical sorted
route and field lists across 1,323 endpoints. The httpbin inventory
was unchanged. The ASGI, Flask and logging checks passed. The local
run passed `just check`, `just build`, 69 focused examples, eight
Python tests and a strict 136-endpoint Crystal smoke scan.
Serial `just test-compact` passed 47,446 runner, 2,319 component
and 13,324 core examples (63,089 total). The Python functional
filter passed 546 examples. The five new FastAPI integration
examples also passed separately.


## FastAPI model and dependency inputs (rounds 823–872)

Base `42bf500ad` from `origin/main`. Compare the generated examples
with FastAPI's OpenAPI builder, then check independent examples from
two additional Python distributions. All analyzer scans are static.

### Runtime comparison

Run `python scripts/check_python_fastapi_models.py bin/noir` with
Python 3.12, FastAPI 0.115.12 and Pydantic 2.14.4. The script executes
only its generated module and starts no server. It compares method,
path, input location and wire name. Body comparisons use top-level
JSON properties. Requiredness and nested schema fidelity are outside
the score. Two apps in the same module use distinct paths.

Each round corresponds to one route. The first four groups follow
the declaration order in the script. The last group tests shared
dependencies, router isolation and programmatic registration.

| Round | Route | Case |
| ---: | --- | --- |
| 823 | params0 | Header model with default conversion |
| 824 | params1 | Reuse the model with conversion disabled |
| 825 | params2 | Annotated header model |
| 826 | params3 | Annotated model with literal underscores |
| 827 | params4 | Per-field header options |
| 828 | params5 | A field enables conversion on a raw model |
| 829 | params6 | Preserve explicit header aliases |
| 830 | params7 | Alias and disabled conversion |
| 831 | params8 | Query names stay unchanged |
| 832 | params9 | Cookie names stay unchanged |
| 833 | body0 | Replace an inherited alias |
| 834 | body1 | Remove an inherited alias |
| 835 | body2 | Override with a validation alias |
| 836 | body3 | Annotated field alias |
| 837 | body4 | Annotated validation alias |
| 838 | body5 | Ignore output-only alias |
| 839 | body6 | Ignore alias text in a description |
| 840 | body7 | Qualified class variable |
| 841 | body8 | Imported class variable alias |
| 842 | body9 | Alias-like text in a string default |
| 843 | record0 | Standard dataclass |
| 844 | record1 | Qualified decorator and list factory |
| 845 | record2 | Aliased Pydantic dataclass |
| 846 | record3 | Frozen dataclass |
| 847 | record4 | Keyword-only dataclass |
| 848 | record5 | Inherited dataclass fields |
| 849 | record6 | Inheritance with a qualified class variable |
| 850 | record7 | Inheritance with an aliased class variable |
| 851 | record8 | Pydantic field alias in a dataclass |
| 852 | record9 | Exclude the KW_ONLY sentinel |
| 853 | checker_value | Callable with a nonstandard receiver name |
| 854 | checker_side | Same callable in a decorator dependency |
| 855 | async_check_value | Async callable reading a header |
| 856 | async_check_side | Async callable in a decorator |
| 857 | nested_value | Callable with a nested dependency |
| 858 | nested_side | Nested dependency in a decorator |
| 859 | configured_value | Callable with a cookie alias |
| 860 | configured_side | Cookie alias in a decorator |
| 861 | annotated | Annotated callable dependency |
| 862 | both | Two callable dependencies on one route |
| 863 | shared_blank | App defaults on an empty signature |
| 864 | shared_query | App defaults alongside a query |
| 865 | shared_duplicate | Duplicate handler header |
| 866 | router_blank | Router dependency |
| 867 | router_query | Router dependency and query |
| 868 | router_duplicate | Duplicate router and handler header |
| 869 | app_blank | Independent app without dependencies |
| 870 | app_query | Independent query |
| 871 | app_duplicate | Explicit header on independent app |
| 872 | direct | Programmatic registration on the shared app |

These examples target known gaps. Both builds found all 50 routes.
Field counts changed from 46 TP, 27 FP and 41 FN to 87 TP, 0 FP
and 0 FN. The counts include repeated patterns and should not be
extrapolated to arbitrary projects.

### Additional project examples

Use the PyPI source distributions of FastAPI 0.115.12 and SQLModel
0.0.24. Scan each selected file as `app.py` in an isolated directory
with `scan --strict --no-log -f json`. Do not include the surrounding
tutorials in the same scan. They intentionally reuse paths and names.

- SQLModel contributes 12 files under
  `docs_src/tutorial/fastapi/*/tutorial???.py`.
- FastAPI contributes 63 files matching `docs_src/<topic>/tutorial???.py`
  for background_tasks, body, body_fields, body_multiple_params,
  body_nested_models, cookie_param_models, cookie_params, dataclasses,
  dependencies, extra_data_types, header_param_models, header_params,
  query_param_models, query_params, request_files, request_form_models,
  request_forms, request_forms_and_files and sql_databases.

The 75 scans kept all 126 route identities. Six selected FastAPI
examples have manually checked field lists. Header model tutorials
001 and 002 use hyphenated headers, while 003 disables conversion.
Dataclasses tutorial 001 accepts four JSON properties. Dependencies
tutorial 011 accepts a query through a callable, and 012 shares two
headers between two routes. Those six examples went from 9 TP, 7 FP
and 15 FN to 24 TP, 0 FP and 0 FN. The other 69 examples had unchanged
field lists and serve as regression checks.

### Scope and review

Class field overrides now match the Python attribute before applying
a wire alias. Header conversion is part of the model cache key.
The analyzer reuses indexed class boundaries and a bounded module
line cache instead of splitting the whole source for each model.

Dependency inference covers direct registrations on a verified
module-level app or router. It does not propagate new defaults
through arbitrary mounts or chains of router includes. Callable
instances require a visible binding, a known class and a direct
undecorated call method. Constructor arguments configure the instance.

Review exposed cases involving shadowed instances, later assignments,
lookalike decorators and named dependency defaults. In the first
build, a named injection was misclassified as a query on ten Airflow
operations outside the public API. Resolving the marker in its defining
module removed those ten additions.

In both Airflow source sets the final inventory removed only two
fields. The request schema for POST `/api/v2/pools` contains `name`
and excludes the stale inherited `pool`. On GET `/ping`, `services`
is supplied by a named dependency. Both OpenAPI formats still match
all 335 public and 55 UI parameters in the scoped comparison from
rounds 773–822. The raw public inventory retains the 226 logging reads
and `section`, which the dependency reads from the query.

Pydantic 2.14.4 emitted a field metadata warning for `X_Explicit`.
The generated OpenAPI still used that alias. Running the same 50
routes with Pydantic 2.11.5 produced the same scores without a warning.

### Performance and memory

Reuse the debug CLI protocol and inputs from rounds 773–822 with
12 alternating pairs on CPU 2. The base binary matched the previous
candidate byte for byte. Add one module with 250 POST handlers and
250 distinct Pydantic models inheriting `project` and `size` from
the same base. Each child declares `label` and `quantity`. Verify
all four fields on every route. Times are medians in ms and RSS is
median process peak in KiB from `wait4`.

| Input | Format | Base wall | New wall | Base CPU | New CPU | Base RSS | New RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| FastAPI request | JSON | 525.63 | 587.79 | 523.42 | 567.10 | 63206 | 70384 |
| Plain Flask | JSON | 622.94 | 602.77 | 607.47 | 597.44 | 70264 | 76702 |
| FastAPI logging | JSON | 522.50 | 516.13 | 519.89 | 514.28 | 63144 | 69930 |
| FastAPI logging | OpenAPI 3 | 568.08 | 588.84 | 565.28 | 574.58 | 63516 | 70256 |
| FastAPI factories | JSON | 838.33 | 520.36 | 829.98 | 512.22 | 60622 | 67722 |
| FastAPI model bodies | JSON | 851.07 | 508.52 | 845.92 | 504.92 | 52512 | 58094 |
| Airflow with models | OpenAPI 3 | 2141.67 | 2123.41 | 2113.43 | 2103.89 | 104564 | 109792 |
| Airflow API alone | OpenAPI 3 | 1794.14 | 1779.15 | 1772.94 | 1761.83 | 85796 | 92600 |

Model bodies took 40.2% less elapsed time and factories took 37.9%
less. Plain FastAPI request reads took 11.8% longer. In a second
series of 16 pairs on CPU 0 with the verified copies, request reads
still took 5.9% longer (515.36 to 545.98 ms). Peak RSS went from
68,448 to 67,710 KiB in that repeat. Airflow elapsed time
changed by less than 1% in either configuration. Peak RSS increased
by 5,228 to 7,178 KiB across the original 12-pair runs.

A separate `GC_PRINT_STATS=1` diagnostic used four alternating pairs
on CPU 0 with JSON output. On the model workload, median collections
fell from 23 to 12 and the sum of allocated bytes reported at collection
boundaries fell from 71,232,950 to 18,883,518. The sum excludes bytes
allocated after the last collection. Median largest reported heap
size changed from 10,668 to 7,980 KiB. With Airflow model sources,
collections rose from 22 to 23 and the allocation sum rose from
135,730,686 to 144,817,078 bytes.

The diagnostic and CPU 0 profiles ran separately from timed scans,
with a local spec build in progress.

Use `scripts/profile_python_rss.py` for eight runs per binary on CPU 2.
Repeat four workloads with byte-verified copies on CPU 0 for six runs
each. The table shows changes in median KiB at the highest sampled RSS
of each JSON scan. Sampling can miss peaks.

| Workload | Anonymous | Executable | Total | Repeat total |
| --- | ---: | ---: | ---: | ---: |
| Model bodies | -532 | +5008 | +5672 | -544 |
| Factories | -350 | +5734 | +6590 | -1718 |
| Airflow API alone | -414 | +6254 | +7392 | +130 |
| Airflow with models | -792 | +5562 | +5730 | -60 |

Executable residency varied substantially. The sampled RSS change
reversed direction on three workloads. These measurements do not
establish a general reduction in peak memory.

### Large modules

The initial change failed the existing FastAPI scaling spec. Looking
up syntax by source text hashed the full file on each dependency.
The final version reuses the bounded line and syntax caches for
dependencies, factories and model classes. The original test and
three additional pinned runs all passed without changing its threshold.

Reproduce the spec module with 1,000 and 2,000 routes. Run four
alternating strict JSON scans of each size on CPU 2 and verify all
six fields per route including the path parameter. The table reports
median CLI wall time in ms. CLI startup is included here.

| Routes | Base | Before cache correction | Final |
| ---: | ---: | ---: | ---: |
| 1,000 | 666.30 | 1265.70 | 678.46 |
| 2,000 | 1043.55 | 3125.10 | 1034.48 |

### Verification

All 419 routes and 504 fields in 58 labeled fixtures still matched.
Across 133 directories, all 1,323 endpoints remained. The only
inventory additions were three header reads confirmed in the
`fastapi_authenticator_instance` and `fastapi_include_router_deps`
fixtures. The httpbin inventory was unchanged. The previous logging,
column, ASGI and Flask checks, eight Python tests, the 136-endpoint
Crystal smoke scan, `just build` and `just check` passed.
Serial `just test-compact` passed 47,446 runner, 2,329 component
and 13,324 core examples (63,099 total). The Python functional filter
passed 546 examples. The ten focused FastAPI integration examples
also passed separately. Local counts and measurements precede the rebase.

## FastAPI nested router inputs and field inheritance (rounds 873–922)

Baseline `79befeb45` on main. Run
`python scripts/check_python_fastapi_inheritance.py bin/noir` with
Python 3.12, FastAPI 0.115.12 and Pydantic 2.11.5 or 2.14.4.
The script runs two generated apps without a server. It compares the
analyzer's static inventory with each app's OpenAPI document by HTTP
method, path, parameter location and wire name. JSON checks use the
top-level keys. They do not score defaults, requiredness or nested schemas.

### Coverage

Each round checks one method and path. Within each router group, use
GET empty, query, header, cookie, nested and security, POST submit,
GET and PATCH multi, then GET direct. The last route uses
`add_api_route`. The leaf declares its own header. The first two
groups share an application header, a parent query and an include
cookie. The third group uses a separate app.

| Rounds | Prefix | Additional input |
| --- | --- | --- |
| 873–882 | `/a/group/leaf` | Header from Security on the outer include |
| 883–892 | `/b/{org}/group/leaf` | Dependency name bound to a path parameter |
| 893–902 | `/c/leaf` | Query on a direct include without the other app's inputs |

The remaining rounds cover POST requests to `/model00` through
`/model43`. Each row checks a plain child, an explicit alias, a
ClassVar and a further annotation on the aliased child.

| Rounds | Bases | What to check |
| --- | --- | --- |
| 903–906 | Left, Right | Left alias and both distinct fields |
| 907–910 | Right, Left | Reversed order selects the validation alias |
| 911–914 | Hide, Right | A ClassVar on the left hides the right input. Vary the second field |
| 915–918 | Record | A dataclass annotation retains the inherited Field default |
| 919–922 | Plain, Changed | A diamond inherits the left field even when only the right branch redeclares it |

The final corpus replaces some initial single-inheritance controls
with diamond and ClassVar cases. Both binaries are scored on the same
final inputs. The cases deliberately exercise specific failure modes.
Repeated declarations across mounts count separately.

### Implementation limits

An include carries references to its dependencies and its parent's
constructor dependencies. Resolve them in the original module with
the final mount path. A separate ASGI mount starts a new chain.
The analyzer follows explicit lists on statically resolved module-level
includes. Dynamic lists, arbitrary router factories and conflicting
registrations at the same method and path are outside this comparison.
Field resolution targets Pydantic input models and verified dataclasses.
It does not implement a general Python method resolution order.

### Accuracy checks

Both versions found all 50 routes. The initial router fix alone left
two incorrect keys, one in the diamond and one in the dataclass.
Both Pydantic versions gave the same final field counts.

| Comparison | Baseline TP / FP / FN | Final TP / FP / FN |
| --- | --- | --- |
| 50 generated routes | 103 / 8 / 81 | 184 / 0 / 0 |
| Previous 50 routes | 87 / 0 / 0 | 87 / 0 / 0 |
| FastAPI bigger applications, per variant | 7 / 0 / 8 | 15 / 0 / 0 |

For the independent check, scan each of `app`, `app_an` and
`app_an_py39` separately under `docs_src/bigger_applications` in the
FastAPI 0.115.12 source distribution. Run `scan DIR --strict --no-log -f json`.
These are variants of the same eight routes, so count them once.
The manually verified list is a query named `token` on all eight,
an `x-token` header on all three item operations and POST /admin/,
and the three path inputs. All three variants recovered the seven
missing queries and the admin header without adding other keys.

The 75 tutorial files from rounds 823–872 retained their 126 routes
and field inventories. All 58 labeled fixtures still matched 419 routes
and 504 fields. Across 133 fixture directories, all 1,323 endpoints
remained. Six routes gained a verified authorization header. The
private and member mounts gained it while the public and rate-limited
mounts of the same routers did not. The Airflow OpenAPI 2 and 3
comparisons retained all 335 public and 55 UI parameters without
extras in those scopes. Raw Airflow and httpbin inventories were
unchanged, including the previously documented logging reads.

### Timing and memory

Reuse the workloads and validation checks from rounds 823–872.
After the sequential full suite, run 12 alternating pairs of fresh
CLI processes per workload on CPU 2. Times include startup and output
generation. The table reports medians in ms and KiB (Linux ru_maxrss).
The plain Flask scan is a control.

| Workload | Output | Base ms | Final ms | Base CPU | Final CPU | Base RSS | Final RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| FastAPI Request | JSON | 530.26 | 542.58 | 527.11 | 534.66 | 65294 | 64336 |
| Plain Flask | JSON | 575.46 | 587.03 | 570.19 | 574.78 | 72184 | 72144 |
| FastAPI logging | JSON | 547.08 | 513.42 | 538.51 | 509.91 | 65044 | 64820 |
| FastAPI logging | OAS3 | 554.53 | 544.07 | 551.23 | 543.07 | 65592 | 65714 |
| FastAPI factories | JSON | 514.32 | 500.85 | 498.31 | 498.97 | 64012 | 64080 |
| FastAPI model bodies | JSON | 518.53 | 499.44 | 499.52 | 497.99 | 53912 | 53990 |
| Airflow with models | OAS3 | 2123.95 | 2116.54 | 2108.04 | 2091.83 | 104720 | 105448 |
| Airflow API alone | OAS3 | 1795.65 | 1798.64 | 1777.37 | 1778.31 | 87562 | 88108 |

The plain Request handler skips model inference when its only parameter
has a verified Request import and no default. Elapsed results varied.
An exploratory 12-pair run during compilation went from 509.20 to
503.45 ms. The table above shows a 2.3% increase. In 16 pairs on CPU 0
with byte-verified copies, time fell from 543.72 to 519.94 ms.
A final 32 pairs on CPU 2 balanced both binary copies and execution order.
Median time went from 516.91 to 513.78 ms (faster in 21 pairs).
CPU went from 515.01 to 503.88 ms. Peak RSS fell in all 32 pairs,
with medians of 67,956 and 65,994 KiB. These results do not establish
a general speedup or a reduction in memory across workloads.

In a separate diagnostic during the suite build, six runs per binary
on CPU 0 using `scripts/profile_python_rss.py` showed a decrease of
878 KiB in sampled anonymous memory for Request. Four pairs with
`GC_PRINT_STATS=1` still showed ten collections and a slight increase
in the largest reported heap (14,912 to 15,132 KiB). Airflow with
models still took 23 collections. Its peak RSS in the table rose
728 KiB. The scaling test retained its original threshold.

### Verification

`just build`, `just check` and the 136-endpoint Crystal smoke test
passed. Serial `NOIR_SPEC_JOBS=1 just test-compact` passed 47,726
runner, 2,362 component and 13,384 core examples (63,472 total).
The Python functional filter passed 546 examples. Both FastAPI
comparison scripts passed with both Pydantic versions. The ASGI,
column and logging checks and eight Python unit tests also passed.

## FastAPI composed dependencies and nested schemas (rounds 923–972)

Start at `a78f1573c` on main. With Python 3.12, FastAPI 0.115.12
and Pydantic 2.11.5 or 2.14.4, run
`python scripts/check_python_fastapi_composition.py bin/noir`.
Only the generated example executes. The analyzer itself is static.

Each round corresponds to one method and path. Compare against the
framework's OpenAPI document. Score parameters by location and name.
For JSON bodies, compare the nested path and type of every property and
array element. An object reported as a string counts as one extra type
and one missing type. Missing children count separately. The comparison
ignores nullability, requiredness, formats and other constraints. Swagger
2 represents cookie names in one header, which the check decodes before
scoring. Do not add the two output formats' counts together.

| Rounds | Routes | Cases in order |
| --- | --- | --- |
| 923–927 | deps0–4 | Named marker list, tuple, query list, extend, append |
| 928–932 | deps5–9 | Unpack, trailing marker, leading marker, sum of names, trailing literal |
| 933–937 | deps10–14 | Leading literal, tuple of calls, tuple unpack, Security with unpack, repeated inputs |
| 938–942 | deps15–19 | Parenthesized sum, three operands, duplicate marker, empty list, direct marker |
| 943–948 | /a | Root, query, repeated header, local cookie, POST create, programmatic registration |
| 949–954 | /b | Same factory with a keyword prefix and a different include dependency |
| 955–960 | body0–5 | Double quotes, single quotes, quoted element, quoted list, Optional, nullable union |
| 961–966 | body6–11 | Union, Annotated, Sequence, variadic tuple, set, nested list |
| 967–972 | body12–17 | Nullable element, quoted group, group array, group, ordinary array and model |

### Review

A dependency can be built before the route exists. Keep the scope and
row of the original marker. Expand explicit lists, tuples, concatenation,
unpacking and straight-line append and extend operations. Reuse parsed
expressions and the update history of a list across routes while applying
only earlier changes. The first implementation lost four cookie inputs
after a tuple was passed to extend. The tuple is immutable. A separate
negative check exposed a stale dependency after indexed deletion.

The factory case follows a directly returned APIRouter and evaluates
the local constructor and the caller's include in their own files.
It does not simulate general Python factories. Computed sequences,
conditional updates, imported lists and indirect mutations can remain
unresolved. Expansion is bounded to prevent cycles and excessive work.
Quoted model references use the existing schema ancestor and depth
guards. No reference string is executed.

### Results

Both binaries found all 50 routes. The targeted inputs repeated across
mounts count separately. The table uses the same examples before and
after. Pydantic 2.11.5 and 2.14.4 agreed on the reference data.

| Result per output format | Baseline TP / FP / FN | Final TP / FP / FN |
| --- | --- | --- |
| Routes | 50 / 0 / 0 | 50 / 0 / 0 |
| Query, header and cookie parameters | 13 / 0 / 50 | 63 / 0 / 0 |
| JSON body nodes with types | 17 / 16 / 53 | 70 / 0 / 0 |

The first full fixture comparison caught a regression on
`fastapi_guard_helpers`. The lookup rejected the factory-local
function referenced by a named marker on GET /internal/jobs.
Resolving that function at its declaration restored the authorization
header. A regression test gives two local functions and a module
function the same name and checks that their parameters stay separate.

The final build kept 1,323 endpoints and 919 input identities across
133 fixture directories. The 58 labeled fixtures still matched
419 routes and 504 inputs. The two previous 50-route comparisons
retained their 87 and 184 correct fields. All 75 prior tutorial files
retained their 126 routes and field inventories. For an independent
schema check, scan each FastAPI 0.115.12
`docs_src/body_nested_models/tutorial004.py` through `tutorial007.py`
as a standalone app. Both builds matched all 43 manually checked
property and item types in both formats, including the array of items
containing arrays of images. The bigger applications example retained
15 inputs per variant. Airflow retained 335 public and 55 UI OpenAPI
inputs within the earlier comparison scopes. The Airflow and httpbin
raw inventories were unchanged.

### Timing and memory

Reuse the workloads and validation checks from rounds 823–872.
After the sequential full suite, run 12 alternating pairs of fresh
CLI processes per workload on CPU 2. Times include startup and output
generation. The table reports medians in ms and KiB (Linux ru_maxrss).
The plain Flask scan is a control.

| Workload | Output | Base ms | Final ms | Base CPU | Final CPU | Base RSS | Final RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| FastAPI Request | JSON | 487.78 | 541.15 | 485.47 | 520.13 | 62588 | 62682 |
| Plain Flask | JSON | 603.71 | 545.23 | 597.51 | 543.10 | 70080 | 70782 |
| FastAPI logging | JSON | 533.24 | 562.64 | 530.23 | 555.71 | 63124 | 62758 |
| FastAPI logging | OAS3 | 564.69 | 541.06 | 541.58 | 538.93 | 63818 | 64540 |
| FastAPI factories | JSON | 524.74 | 546.01 | 512.25 | 536.03 | 62476 | 62772 |
| FastAPI model bodies | JSON | 495.04 | 528.20 | 493.10 | 502.54 | 52122 | 52608 |
| Airflow with models | OAS3 | 2266.32 | 2268.53 | 2230.16 | 2223.55 | 102664 | 102256 |
| Airflow API alone | OAS3 | 1911.08 | 1902.60 | 1883.24 | 1876.32 | 85274 | 86164 |

These measurements compare the patch and its original base before
rebasing onto `5fff4bc0c`. Request took 10.9% longer in this sample.
Another 32 pairs on CPU 2 balanced process order and byte-identical
copies of both executables. Median time went from 520.68 to 517.35 ms
(faster in 17 pairs), CPU from 510.56 to 512.00 ms, and peak RSS from
67,202 to 67,516 KiB. The middle half of paired elapsed time changes
ranged from −8.0% to +8.2%. The data show no consistent speedup.

In four pairs with GC statistics enabled on CPU 0, Request kept ten
collections and a maximum reported heap of 15,136 KiB. For Airflow
with models, the median collection count stayed at 23 and the maximum
reported heap rose from 59,926 to 60,272 KiB. In six separate samples
per binary with `scripts/profile_python_rss.py`, median anonymous
memory fell by 186 KiB for Request and 136 KiB for Airflow with models.
It held at 25,920 KiB for the body benchmark. Whole-process peak RSS
in the table varied by −408 to +890 KiB.

Four alternating pairs on CPU 2 kept all six inputs per route in the
existing scaling test. Median time went from 715.52 to 659.31 ms for
1,000 routes and 1,056.05 to 1,014.88 ms for 2,000 routes.

For a separate stress test, declare `shared = [Depends(trace), Depends(check)]`
once and use `dependencies=shared` on each GET route in one file.
Check for the x-tag header and offset query parameter on every route.
Run four times on CPU 2 with JSON output, reversing the binary order
between runs. The original base found the routes and missed every
input. Both implementations of the change recovered every input.
The first version rescanned the module for each use. Reusing the
list history cut 2,000-route time by 32.5% relative to that version.
Including the 4,000 inputs still cost 14.8% over the original base.

| Routes | Base ms | First version ms | Final ms | Final inputs |
| ---: | ---: | ---: | ---: | ---: |
| 500 | 405.00 | 464.95 | 397.50 | 1,000 |
| 1,000 | 428.75 | 577.70 | 489.60 | 2,000 |
| 2,000 | 581.55 | 989.60 | 667.75 | 4,000 |

### Verification

On the original base with the final patch, `just build`, `just check`
and the 136-endpoint Crystal smoke scan passed. Serial
`NOIR_SPEC_JOBS=1 just test-compact` passed 47,726 runner, 2,367
component and 13,384 core examples (63,477 total). The Python
functional filter passed 546 examples. The ASGI, column and logging
checks and eight Python unit tests passed.
