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
