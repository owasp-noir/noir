# Ruby analyzer improvement rounds

Initial base: `92142b000263dfaeadad60da255b06f7f51103f3` (`origin/main` fetched before branching).
Before opening the PR, rebased onto `052c4fe92c38a49015f60c22f078bb83b273d730`.
The five intervening upstream commits change other language analyzers; the
Ruby extraction code and benchmark dependencies are unchanged. The full local
suite and CLI checks below ran before this rebase; PR CI validates the combined
latest-main tree.

Each round below records a focused hypothesis, the resulting code decision and
its regression check. Related hypotheses share focused spec runs. The full
suite and cross-revision benchmark are separate validation steps.

| Round | Investigation and decision | Evidence |
| --- | --- | --- |
| 1 | Establish the latest-main baseline and preserve engine/extractor/adapter boundaries. | Clean checkout, fetched main, reviewed RubyEngine and all request-extractor consumers. |
| 2 | Slash-delimited regex routes were excluded before parsing. Admit `/` in the candidate filter. | `admits slash-delimited regex registrations` |
| 3 | Percent-quoted route strings were absent from literal extraction. Read `%q`, `%Q` and `%()` contents. | `reads percent quoted and interpolated route paths` |
| 4 | Escaped single quotes made a literal unresolved. Decode only Ruby's single-quote/delimiter escapes. | `decodes single quoted escapes` |
| 5 | Literal or escaped interpolation was being rewritten as executable interpolation. Normalize only dynamic string templates. | Literal `#{literal}`, `%q` and escaped double-quote cases in the same regression. |
| 6 | A Ruby line continuation between a verb and its path failed the candidate gate. Preserve it. | `admits Ruby line continuations` |
| 7 | Parentheses hid otherwise known request receivers. Unwrap only single-expression receiver nodes. | `normalizes only single-expression wrapped request receivers` |
| 8 | Quoted symbol keys were missed. Accept literal quoted symbols and `%s`, keep interpolated keys unresolved. | `reads quoted literal symbol keys` |
| 9 | Preserve executable interpolation, deduplication and documentation/data exclusion while changing the request walk. | `keeps executable interpolation and ignores documentation and data sections` |
| 10 | Query `dig` was missing. Read its first key, which is the top-level request field. | `reads fetch and dig consistently` |
| 11 | Cookie/header `fetch` and custom receiver mappings were missing. Apply the supplied collection mapping to each accessor. | Default cookies/headers and spaced `request . headers` regression. |
| 12 | Preserve the existing `HTTP_` environment filtering and header normalization while handling `fetch`/`dig` as well as brackets. | `HTTP_X_TRACE_ID`, `HTTP_VERSION` and `CONTENT_TYPE` cases. |
| 13 | Writes must not become input parameters. Exclude simple/parallel assignment targets, preserve RHS and compound reads. | `ignores writes`, `distinguishes parallel assignment targets` |
| 14 | Declarations nested in a handler have a separate request context. Prune class/module/method declarations. | `ignores writes and declaration scopes` |
| 15 | Block/lambda parameters and block-local names can hide request receivers. Restore the outer context on exit. | `restores request receivers`, `respects lambda and block-local request names` |
| 16 | Raw request IO aliases were not followed through `.read`/`.to_s`. Propagate the raw binding to the parser. | `follows a raw request IO through read and parsed aliases` |
| 17 | Parsed JSON writes were falsely reported as input. Reuse the write-only target predicate. | `excludes JSON body writes` |
| 18 | Parsed aliases and the request object can be shadowed in a block. Suspend and restore those bindings. | `suspends shadowed parsed bindings`, `ignores body parsers on a shadowed request` |
| 19 | Reusing an extractor instance retained bindings from the preceding handler. Reset each extraction. | `clears body bindings when an extractor instance is reused` |
| 20 | A method named `parse_query` is insufficient evidence of standard form decoding. Require `Rack::Utils` or `WEBrick::HTTPUtils` and request-body provenance. | `accepts standard Rack and WEBrick form parsers with evidence of the request body` |
| 21 | Hanami passes a whole action rather than a handler fragment. Adapt it to pass method bodies and preserve existing whole-action helper coverage. | Existing Hanami specs plus `preserves whole-action Hanami field coverage`. |
| 22 | A full source index for every handler retains unrelated syntax. Use a narrow request walk, a permissive negative gate and a bounded result cache. Include collection mappings in keys, copy returned arrays and register scan resets. | `isolates caller mutations and collection mappings`, `does not reuse a mapping after its parameter type changes`; existing shared cache cap specs. |
| 23 | Validate improvements across revisions without claiming whole-corpus precision. Run the new focused regressions against original baseline sources and the branch. | Baseline: **21 examples, 18 failures**. Original branch comparison: **21 examples, 0 failures**. After the compatibility guard added in round 26: **22 focused examples, 0 failures**, or **32 examples, 0 failures** with adjacent parser specs. |
| 24 | Compare both cache states, including the negative gate. The first benchmark exposed a warm-cache regression for empty handlers; cache negative results before repeating substring scans. | Initial warm no-field time: 2.28 ms baseline vs 6.46 ms branch. Corrected and remeasured below. |
| 25 | Validate consumers end to end, then review the patch and run repository gates. | Four `Ruby precision integration` scans cover Sinatra, Grape, Roda and WEBrick. See final validation below. |
| 26 | The full functional suite exposed a Rails range-loop regression: unwrapping `(1..2)` changed the route-loop receiver syntax. Restrict parenthesis normalization to receiver chains and preserve collection/range expressions. | `preserves parentheses around range and collection receivers`; existing `rails_loop_bindings` fixture. |
| 27 | The full functional suite exposed missing WEBrick form fields after narrowing parser receivers. Include the standard `WEBrick::HTTPUtils.parse_query` alongside Rack. | Positive standard-parser and negative custom-parser tests; existing WEBrick functional fixture. |

## Performance reproduction

Compile `scripts/ruby_extractor_benchmark.cr` with Crystal 1.22.0, `--release`
and `--no-debug`. On Linux include `--link-flags=-Wl,--no-export-dynamic`.
Use `scripts/compile_gate.sh` for compilation. Run the same script against the
baseline and branch sources, with no other compilation in progress.

The script reports the median of seven trials for 1,000 distinct handler
fragments, with cold and warm result caches. It checks both fragments without
request references and fragments with three request fields. Parameter counts
must stay at 0 and 3,000 respectively for every trial. Allocated bytes are
Crystal GC allocation, including temporary objects. They are not retained
memory or whole-process peak RSS. These are synthetic extractor workloads;
they do not establish a whole-project scan speedup or corpus-wide FP/FN rates.

| Workload / cache | Baseline ms | Branch ms | Baseline allocated bytes | Branch allocated bytes |
| --- | ---: | ---: | ---: | ---: |
| no_request_fields / cold | 488.391 | 14.735 | 45,155,024 | 64,080 |
| no_request_fields / warm | 3.045 | 0.494 | 64,000 | 29,504 |
| request_fields / cold | 363.702 | 304.788 | 47,458,752 | 8,226,480 |
| request_fields / warm | 5.978 | 1.011 | 192,320 | 96,768 |

All trials preserved the expected parameter counts (0 or 3,000). The initial
warm negative-result regression was eliminated: the final branch measured
0.494 ms against 3.045 ms on the baseline.

The full benchmark process peaked at **50,624 KiB RSS** on the baseline and
**10,680 KiB RSS** on the branch, measured by Linux `getrusage(RUSAGE_CHILDREN)`
from a separate Python parent for each executable. This includes native parser
memory and the complete synthetic workload, rather than one handler or trial.
The final measurements ran with no other builds or tests active.

## Final validation

- Focused parser specs: 32 examples, 0 failures (22 new focused examples plus adjacent existing specs).
- Changed-file Ameba check: 8 files, 0 failures.
- Baseline comparison: 18 previously failing focused regressions now pass.
- Full `just test`: **12,549 unit examples, 0 failures, 2 existing pending**; **41,646 functional examples, 0 failures**.
- `just check`: passed on the final source.
- Four new end-to-end integration examples: passed.
- The first concurrent full run exceeded the unchanged Python scaling test limit
  by 0.46 seconds (20.46 vs 20 seconds). The full rerun passed without changing
  Python code or timing assertions.
- `just build`: passed. CLI smoke: 136 Crystal fixture endpoints and 10 WEBrick fixture endpoints; the POST `/api/users` field `name` is still `form`.
- Manual review: checked accessor ordering, custom collection mappings, caller
  mutations, cache caps/reset registration, assignment semantics, shadowing and
  Hanami's whole-action contract. Kept dynamic evaluation and framework file
  access outside the extractor.
