# Ruby input provenance improvement rounds

Starting main: `b2455969b` (`fix(grape): resolve constants in route paths`).
Final integration base: `a05a899b7` (`fix(javascript): track handler assignments and reduce traversal cost`). Ruby parsing dependencies are unchanged between these main revisions.
Branch: `improve/ruby-analyzer-30-rounds`. An independent checkout of the
starting revision is retained for identical-input performance comparisons.

A round is an independently checked behavior or resource change below.
Related rounds share compiler invocations; they are not separate commits or
repeated executions of the same test. All extraction is static. Application
code and interpolation expressions are never executed.

| Round | Investigation and correction | Regression evidence |
| --- | --- | --- |
| 1 | Explicit `Hash#[]` and safe-navigation calls were missed. | Query and cookie index calls. |
| 2 | Presence checks also consume input keys. | `key?`, `has_key?`, `include?`, `member?`. |
| 3 | Selection methods read every literal key. | `slice`/`slice!` with multiple and dynamic keys. |
| 4 | A reassigned collection is no longer the request. | Original reads retained; replacement-hash reads excluded. |
| 5 | Local aliases preserve collection provenance. | Direct query alias. |
| 6 | Wrapping and alias chains must preserve provenance independently. | Wrapped alias, second alias and rebind. |
| 7 | Rebinding the original does not change a previously copied reference. | Live alias after replacing `params`. |
| 8 | A request-object alias carries its known collection receivers. | Aliased Rack env and normalized headers. |
| 9 | Replacing a request invalidates dependent receivers. | Rebound env is no longer a header source. |
| 10 | Parallel alias assignment must read one incoming state. | Query/cookie tuple and alias swap. |
| 11 | Unknown and rest assignments invalidate every target. | No fields on replaced query/cookie roots. |
| 12 | `||=` preserves a proven, truthy collection. | Read after default-hash assignment. |
| 13 | Arithmetic assignment is not a reference copy. | Unknown result of `+=` excluded. |
| 14 | Block parameters hide outer aliases temporarily. | Inner fields excluded, outer fields retained. |
| 15 | Explicit block-local declarations restore the outer binding. | Local cookie alias and outer query alias. |
| 16 | Newly introduced block aliases cannot escape the block. | Inner field retained; outside read excluded. |
| 17 | Lambda parameters have their own bindings. | Captured outer cookie restored. |
| 18 | Partial branches cannot establish unconditional provenance. | Live branch read retained; uncertain join excluded. |
| 19 | Equal branches can establish a common alias. | Both alternatives assign query provenance. |
| 20 | `elsif` and `else` start from their incoming state. | Cookie branch does not contaminate query alternatives. |
| 21 | Case statements need complete alternatives for a new alias. | Missing-else exclusion and equal complete alternatives. |
| 22 | Optional loops and short-circuit expressions may not execute. | Reads inside loops retained; new aliases do not escape. |
| 23 | Singleton-class declarations have their own receiver context. | Collection and body reads excluded. |
| 24 | Exception variables can replace input collections. | Request read before rescue retained, exception read excluded. |
| 25 | Custom receiver maps must support aliases without mutation. | WEBrick-shaped query/header map, preserved caller hash. |
| 26 | Inherited shadowing applies before creating aliases. | Shadowed request/params cannot regain provenance. |
| 27 | `JSON.load` accepts a request body/IO. | JSON field with body evidence. |
| 28 | Rack nested-query parsing produces form fields. | `parse_nested_query` field and WEBrick functional route. |
| 29 | An arbitrary lowercase `json` object is not proven to be JSON. | Custom lowercase parser excluded. |
| 30 | Argument-bearing helpers must not look like ordinary body reads. | Invalid body/to_s calls excluded; empty parentheses accepted. |
| 31 | Body aliases survive independently of request reassignment. | Rebound request excluded, copied IO retained. |
| 32 | Parallel assignment also applies to raw/parsed body values. | Parsed target invalidation and raw tuple alias. |
| 33 | Parsed aliases must respect branch/block boundaries. | No conditionally created data alias after the join. |
| 34 | Parsed keys use the same accessor semantics as collections. | Explicit index, slice and membership keys. |
| 35 | Route-shaped method bodies are not registrations by themselves. | Instance/singleton helper routes excluded. |
| 36 | An outbound call is not a routing ancestor. | Registered callback route retained, nested handler helper excluded. |
| 37 | Candidate filtering and routing must agree on LINK/UNLINK. | Both verbs at parser and Sinatra fixture levels. |
| 38 | Explicit `self.namespace` contributes a prefix. | Self prefix retained; unrelated receiver ignored. |
| 39 | Sinatra registrations need inline or supplied-handler evidence. | Bare client-shaped call excluded; callback and compatibility API retained. |
| 40 | Collections and body values can share one parse and cache context. | Combined inputs, custom request name, shadowing, reset and mutation isolation. |
| 41 | Owned syntax results need fewer temporary arrays. | Flat literal values use one accumulator; keyword lookup avoids singleton arrays; visibility mapping is in-place. |
| 42 | No-body and no-cookie cases should avoid extra parses. | Body evidence text gate and optional WEBrick cookie-index pass; existing cookie coverage retained. |
| 43 | Rescue fallbacks must not inherit a possibly failed assignment. | Separate incoming/completed states for modifier rescue; fallback field retained without an escaped alias. |
| 44 | Unknown and uninitialized locals have different `||=` behavior. | Preserve first-use JSON memoization and proven collections; exclude defaults on unknown locals and at ambiguous joins. |
| 45 | Text gates must admit normalized custom request chains. | Dotted body receivers with spaces/parentheses work in both the body-only and combined APIs. |
| 46 | Wide handlers must not scan every unrelated local for each assignment. | Index dotted descendants by receiver; exercise 4,000 locals, copied request aliases and original-root invalidation. |
| 47 | Unknown-local markers are only needed to resolve conditional defaults. | Skip retaining ordinary unknown locals when `||=` is absent; stress and benchmark both modes. |
| 48 | A plain request alias must not disable WEBrick method projection. | GET-only query fields stay out of POST; real receiver rebinding and parameter shadowing remain unresolved. |
| 49 | Method projection must use normalized request receiver syntax. | Wrapped receivers and empty method-call parentheses select the correct WEBrick branches. |
| 50 | Projected bodies must preserve source lines without retaining discarded code. | Keep the removed line count, handle inline empty arms, and cover multibyte handler text. |
| 51 | Outer handler captures can hide framework input helpers too. | Carry block parameter names through Sinatra/Padrino routes; suppress captured `params`/`request` reads while retaining independent cookies. |
| 52 | Primitive assignments cannot introduce input aliases. | Skip leaf walks and temporary alias maps; keep invalidation, copied references, and indexed compound reads. |
| 53 | Explicit nil/false initialization differs from an unknown value. | Preserve JSON/collection defaults on known falsey locals without treating unknown conditional defaults as executed. |
| 54 | Shared WEBrick extraction must preserve collection/cookie/body ordering. | Keep the existing cookie/body expectation and cover JSON reads before later query reads. |

## Accuracy and compatibility

The original 43-case reproduction subset produced **40 failures** on the
starting revision. The expanded regression file passes **78 cases**, including combined
extraction, cache ownership, rescue fallbacks, conditional defaults and
custom request chains. The final focused run with adjacent Ruby, Roda and
Grape parser examples and four real adapter checks passed **191 examples**,
with no failures or errors.
The receiver-index review includes a 4,000-local stress case in both default
tracking modes and two wide handler benchmarks. Only dotted receivers enter the descendant index, so
ordinary assignments do not scan unrelated local bindings.

Four functional fixtures cover Sinatra, Padrino, Roda and WEBrick, including
13 expected endpoints and the absence of ghost routes/fields. Existing
framework, controller, callee, runtime-reference and complete-suite checks
are included in the final validation results below.

Collection and body readers share `RubyInputExtractor`, which owns only
names, provenance types and output fields. Tree-sitter nodes stay within the
parse callback. Assignment reads its RHS before updating bindings. Joins
retain a provenance only when all analyzed alternatives agree. Blocks
restore explicit local/parameter bindings; optional execution cannot create
an unconditional outer alias.

This intentionally leaves uncertain joins unresolved. Arbitrary calls,
reflection, in-place object mutation, interprocedural aliasing, and general
pattern matching are not modeled. Conditional defaults preserve proven values
and initialize new locals; unknown initial values remain unresolved. These targeted examples do not estimate
corpus-wide false-positive or false-negative rates.

## Review coverage

Manual review covered native-node lifetimes, byte offsets, copied alias
independence, branch/exception joins, initial/local shadowing, cache ownership
and resets, descendant invalidation, and candidate-gate completeness. The
receiver index is rebuilt when a control-flow snapshot is restored. Stale
prefix entries cannot supply a binding after its source root is invalidated.
Adapters continue to use the engine's file set and shared parsing layer.

Route helpers requiring interprocedural execution and in-place object
mutation remain outside this change's model. Unknown branch results are
left unresolved. No blocking issue remains in the reviewed Ruby diff;
whole-project validation and measurements are recorded separately below.

## Performance reproduction

Use the unchanged `scripts/ruby_input_benchmark.cr` on both revisions. Build
the starting revision without a feature flag, and this branch with
`-D ruby_input_combined` to select the combined input API for mixed inputs.
Both versions assert identical output counts on every pass.

```sh
scripts/compile_gate.sh crystal build scripts/ruby_input_benchmark.cr \
  --release --no-debug --link-flags=-Wl,--no-export-dynamic \
  -o bin/ruby_input_benchmark
# Add -D ruby_input_combined for the branch build.
./bin/ruby_input_benchmark
```

The script defaults to 500 distinct handlers and seven trials. Set
`NOIR_RUBY_BENCH_HANDLERS=50 NOIR_RUBY_BENCH_TRIALS=3 GC_MARKERS=2` for the final
comparison recorded below. The two wide workloads use up to 100 handlers
each, with 1,000 local assignments and with or without a conditional default.
Run four fresh process pairs, alternating baseline/branch order, with no
compilation or tests running. Report medians of process medians for cold and
warm caches.
GC bytes measure allocations, not retained heap or process RSS. Timings
cover synthetic extraction, not complete scans. Keep slower paths in the
reported comparison and do not enforce timing thresholds in specs.

## Final validation

- `just build`: passed with Crystal 1.22.0.
- `just check`: passed; 2,424 Crystal files checked or served from the lint cache, no issues.
- Focused parser and real adapter run: 191 examples, no failures or errors.
- Fresh CLI scan of Crystal fixtures: 136 endpoints, valid JSON, exit 0.
- Fresh CLI scans of all four new Ruby fixtures: all 13 routes and complete input sets match their YAML expectations; no scan errors. The Sinatra fixture declares its dependencies so the normal detector selects it.
- `NOIR_SPEC_JOBS=1 just test`: all 57,504 examples executed. Functional: 43,848 examples, zero failures/errors/pending. Unit: 13,656 examples, three existing timing-guard failures, zero errors/pending; no Ruby failure.
- The optimizer and Go tagger timing cases pass in separate fresh unit-only processes. The unchanged Effect 60,000-link case exceeds its three-second deadline on both the starting revision (5.41 s) and this branch (5.05 s), with the expected route count in both. No timing threshold or unrelated implementation was changed.
- Final performance measurements are recorded below.

## Measured results

Linux, Crystal 1.22.0, release binaries; 50 distinct handlers, three trials per process, four alternating fresh process pairs, `GC_MARKERS=2`. No compilation or tests ran concurrently. Values are medians of process medians. All 12 workload/cache combinations retained their expected extraction counts.

| Workload | Cache | Base ms | Branch ms | Time change | Base GC B | Branch GC B | GC change |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| request | cold | 36.568 | 37.884 | +3.6% | 318,792 | 363,912 | +14.2% |
| request | warm | 0.020026 | 0.025334 | +26.5% | 24 | 0 | -100.0% |
| body | cold | 38.883 | 40.394 | +3.9% | 389,520 | 454,240 | +16.6% |
| body | warm | 0.024274 | 0.029351 | +20.9% | 2,944 | 3,520 | +19.6% |
| mixed | cold | 74.545 | 39.009 | -47.7% | 790,712 | 520,048 | -34.2% |
| mixed | warm | 0.053568 | 0.026496 | -50.5% | 6,624 | 4,000 | -39.6% |
| no_body | cold | 38.162 | 0.066 | -99.8% | 298,336 | 0 | -100.0% |
| no_body | warm | 0.022476 | 0.058140 | +158.7% | 0 | 3,232 | n/a |
| wide | cold | 1008.215 | 1059.140 | +5.1% | 4,847,864 | 6,486,696 | +33.8% |
| wide | warm | 0.213909 | 0.215876 | +0.9% | 3,040 | 6,560 | +115.8% |
| wide_defaults | cold | 1157.786 | 1045.230 | -9.7% | 4,853,560 | 9,405,696 | +93.8% |
| wide_defaults | warm | 0.276145 | 0.267814 | -3.0% | 2,704 | 6,384 | +136.1% |

Combined cold inputs take 47.7% less time and allocate 34.2% fewer GC bytes. Warm combined inputs take 50.5% less time and allocate 39.6% fewer GC bytes. The no-body cold gate avoids parsing unrelated parser calls.

Precision has costs: standalone cold request/body processing is 3.6%/3.9% slower and allocates 14.2%/16.6% more. Wide handlers allocate more for binding tracking; the conditional-default workload allocates 93.8% more. Several warm paths are slower, including the no-body text gate versus the baseline negative cache. These microsecond-scale warm measurements and small allocation counters are sensitive to process/allocator variation.

Native peak RSS was sampled from `/proc/PID/status` (`VmHWM`, 10 ms polling) in two separate alternating process pairs with the same inputs and settings. This excludes the launcher image: baseline 8,920–9,048 KiB (median 8,984), branch 8,728–8,920 KiB (median 8,824). The small overlapping sample supports no strong RSS conclusion. Launcher-dominated `wait4` RSS values are excluded.

The improvements apply to these synthetic extraction workloads. They do not establish whole-scan speedups or corpus-wide accuracy rates.
