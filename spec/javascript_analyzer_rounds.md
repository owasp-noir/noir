# JavaScript analyzer improvement rounds

Initial baseline: `c0932b9b6e3e55d3e08ece9abee50c5b56829230` (`origin/main` at branch creation).

Rebased onto `6d93228d58b796eec1f9c19d6cdf4cb9059ce442` during PR validation, including main's bounded-memory spec and Docker build profiles. The standalone benchmark kernels and their dependencies are unchanged by the upstream language/framework updates.

Each numbered round records a separate, tested improvement and an English commit.
Focused checks run during development; full build, suite and lint run before the PR.

| Round | Improvement | Validation |
| --- | --- | --- |
| 1 | Add a strict shared static string decoder | Static string unit spec |
| 2 | fix(javascript): decode escaped string delimiters | 2 static string examples passed |
| 3 | fix(javascript): preserve identity escape values | 3 static string examples passed |
| 4 | fix(javascript): decode common control escapes | 4 static string examples passed |
| 5 | fix(javascript): decode remaining control escapes | 5 static string examples passed |
| 6 | fix(javascript): distinguish null and legacy octal escapes | 6 static string examples passed |
| 7 | fix(javascript): decode hexadecimal string escapes | 7 static string examples passed |
| 8 | fix(javascript): decode fixed width Unicode literals | 8 static string examples passed |
| 9 | fix(javascript): combine escaped Unicode surrogate pairs | 9 static string examples passed |
| 10 | fix(javascript): validate braced Unicode scalar escapes | 10 static string examples passed |
| 11 | fix(javascript): retain template literal line feeds | 11 static string examples passed |
| 12 | fix(javascript): remove escaped line feed continuations | 12 static string examples passed |
| 13 | fix(javascript): remove CRLF string continuations | 13 static string examples passed |
| 14 | fix(javascript): remove Unicode line continuations | 14 static string examples passed |
| 15 | fix(javascript): normalize template line endings | 15 static string examples passed |
| 16 | fix(javascript): reject invalid UTF-8 literal values | 16 static string examples passed |
| 17 | perf(javascript): copy escaped literal spans in batches | 17 static string examples passed |
| 18 | perf(javascript): decode AST literal byte views directly | 18 static string examples passed |
| 19 | feat(javascript): share static AST string decoding | 2 AST static string examples passed |
| 20 | fix(javascript): keep dynamic config strings unresolved | Static config focused examples passed |
| 21 | fix(javascript): read object keys and values by AST fields | Static config focused examples passed |
| 22 | fix(javascript): retain canonical numeric object keys | Static config focused examples passed |
| 23 | fix(javascript): resolve static computed config keys | 4 static config examples passed |
| 24 | fix(javascript): track computed method config overrides | 5 static config examples passed |
| 25 | perf(javascript): filter object shapes before decoding values | Static config focused examples passed |
| 26 | perf(javascript): defer config key membership allocation | Static config focused examples passed |
| 27 | fix(javascript): decode framework strings consistently | Engine static string probe passed |
| 28 | fix(javascript): share AST helper literal decoding | AST helper string example passed |
| 29 | fix(javascript): decode AST request keys exactly | AST request field focused suite passed |
| 30 | fix(javascript): decode Fastify contract literal paths | Contract string focused examples passed |
| 31 | fix(javascript): decode resolved contract template fragments | 2 contract string examples passed |
| 32 | fix(javascript): decode file handler config strings | Handler config and method string example passed |
| 33 | fix(javascript): decode request method scope literals | Method scope focused examples passed |
| 34 | fix(javascript): isolate unrelated method assignments | Method scope focused examples passed |
| 35 | fix(javascript): distinguish request property writes | Method scope focused examples passed |
| 36 | fix(javascript): scope reversed request method tests | Method scope focused examples passed |
| 37 | fix(javascript): resolve request method references from AST | Method scope focused examples passed |
| 38 | fix(javascript): follow renamed request method aliases | Method scope focused examples passed |
| 39 | fix(javascript): scope method conjunction branches | Method scope focused examples passed |
| 40 | fix(javascript): recognize grouped request method writes | Method scope focused examples passed |
| 41 | fix(javascript): reject numeric dotted request keys | Request field syntax focused examples passed |
| 42 | fix(javascript): validate Unicode request property names | Request field syntax focused examples passed |
| 43 | fix(javascript): read canonical numeric bracket keys | Request field syntax focused examples passed |
| 44 | fix(javascript): unwrap grouped numeric request keys | Request field syntax focused examples passed |
| 45 | fix(javascript): accept nonbreaking request syntax spaces | Request field syntax focused examples passed |
| 46 | fix(javascript): handle Unicode request syntax separators | Request field syntax focused examples passed |
| 47 | perf(javascript): search request literal markers once | Request field syntax focused examples passed |
| 48 | perf(javascript): search comment markers in one pass | Request field syntax focused examples passed |
| 49 | perf(javascript): reuse UTF-8 validation for marker searches | Request field syntax focused examples passed |
| 50 | perf(javascript): reuse signed cookie and context group names | Request field syntax focused examples passed |
| 51 | perf(javascript): reuse Hono reader property names | 23 request field syntax examples passed |
| 52 | refactor(javascript): share escaped request key decoding | Request key focused suite passed |
| 53 | test(javascript): cover identity escaped request keys | Request key focused suite passed |
| 54 | test(javascript): cover Unicode request key continuations | Request key focused suite passed |
| 55 | fix(javascript): resolve escaped request key constants | Method scope focused examples passed |
| 56 | fix(javascript): resolve keys on bracket request containers | Method scope focused examples passed |
| 57 | fix(javascript): retain unresolved keys with mixed indexed uses | Method scope focused examples passed |
| 58 | fix(javascript): expose resolved final config strings | Static config focused examples passed |
| 59 | fix(javascript): reject overwritten Convex route values | Convex complete final route example passed |
| 60 | fix(javascript): align ECMAScript request identifier boundaries | Request field syntax focused examples passed |
| 61 | fix(javascript): decode escaped quoted route tokens | Lexer or route callee focused examples passed |
| 62 | fix(javascript): decode static template route tokens | Lexer or route callee focused examples passed |
| 63 | fix(javascript): align decoded route callee keys | Route callee focused examples passed |
| 64 | fix(javascript): preserve receiver boundaries across Unicode spaces | 25 request field syntax examples passed |
| 65 | perf(javascript): skip literal-only request key parses | Method scope focused examples passed |
| 66 | test(javascript): cover convex static strings | convex_static_strings functional checks passed |
| 67 | test(javascript): cover hapi static strings | hapi_static_strings functional checks passed |
| 68 | test(javascript): cover elysia static strings | elysia_static_strings functional checks passed |
| 69 | test(javascript): cover fastify static strings | fastify_static_strings functional checks passed |
| 70 | test(javascript): cover fastify contract strings | fastify_contract_strings functional checks passed |
| 71 | test(javascript): cover nextjs method strings | nextjs_method_strings functional checks passed |
| 72 | test(javascript): cover netlify static strings | netlify_static_strings functional checks passed |
| 73 | fix(javascript): align Fetch query key decoding | 23 HTTP and Fetch extractor examples passed |
| 74 | test(javascript): cover vercel request strings | vercel_request_strings functional checks passed |
| 75 | test(javascript): cover cloudflare request strings | cloudflare_request_strings functional checks passed |
| 76 | test(javascript): cover astro export strings | astro_export_strings functional checks passed |
| 77 | test(javascript): cover sveltekit export strings | sveltekit_export_strings functional checks passed |
| 78 | test(javascript): cover hono request separators | hono_request_separators functional checks passed |
| 79 | test(javascript): cover express numeric keys | express_numeric_keys functional checks passed |
| 80 | test(javascript): cover koa request strings | koa_request_strings functional checks passed |
| 81 | test(javascript): cover restify request strings | restify_request_strings functional checks passed |
| 82 | test(javascript): cover oak request strings | oak_request_strings functional checks passed |
| 83 | test(javascript): cover hapi computed strings | hapi_computed_strings functional checks passed |
| 84 | test(javascript): cover nextjs request key constants | nextjs_request_key_constants functional checks passed |
| 85 | fix(javascript): preserve Unicode query key spacing | 24 HTTP and Fetch extractor examples passed |
| 86 | fix(javascript): track request method aliases before scoping | 13 method scope examples passed |
| 87 | test(javascript): cover positional regex path params | 1 fixture count check and 3 regex endpoint checks passed |
| 88 | perf(javascript): use cheap request marker checks | 87 request field and key examples passed |
| 89 | perf(javascript): reduce config prefilter work | 53 config extractor examples and targeted lint passed |
| 90 | perf(javascript): add reproducible analyzer comparisons | 18 paired workloads, 31 samples per process, 11 exact accuracy cases passed |
| 91 | docs(javascript): record analyzer review and validation | Self-review, full local coverage and final focused/performance checks recorded |

## Accuracy comparison

The unchanged `scripts/javascript_accuracy_probe.cr` was compiled at the base and candidate revisions. These 11 selected regressions are an exact-result comparison, not a precision/recall estimate for arbitrary projects. An incorrect replacement can count as both an extra and a missing result. The config probe uses `resolved_string` when available and the base `string` API otherwise, following the Convex adapter's routing behavior.

| Case | Base extra | Base missing | Candidate extra | Candidate missing |
| --- | ---: | ---: | ---: | ---: |
| `numeric_keys` | 0 | 2 | 0 | 0 |
| `identity_escapes` | 0 | 1 | 0 | 0 |
| `unicode_spaces` | 0 | 1 | 0 | 0 |
| `invalid_identifier` | 1 | 0 | 0 | 0 |
| `dynamic_config` | 1 | 0 | 0 | 0 |
| `surrogate_path` | 1 | 1 | 0 | 0 |
| `computed_keys` | 0 | 1 | 0 | 0 |
| `overwritten_path` | 1 | 0 | 0 | 0 |
| `reversed_method` | 2 | 0 | 0 | 0 |
| `unrelated_method` | 2 | 0 | 0 | 0 |
| `method_conjunction` | 2 | 0 | 0 | 0 |
| **Total** | 10 | 6 | 0 | 0 |

## Performance comparison

Measured on the same Linux environment (4 CPU quota, 16 GiB memory limit), Crystal 1.22.0, release builds with `--release --no-debug --link-flags=-Wl,--no-export-dynamic`. Both revisions use identical benchmark sources. The baseline is the initial `origin/main` revision above; the candidate includes the final production changes through `ac2e34470`.

After compilation and regression tests finished, four process pairs alternated base/candidate order. Each process warmed its workloads and collected 31 samples with garbage collection enabled. Benchmark processes were pinned to the same available logical CPU with `GC_MARKERS=1`. Time values are the median of four process medians; parentheses show their minimum and maximum. Use these ranges to assess local timing variation. Allocation values are the median of four process summaries (sample medians for config/request/scope, sample means for lexer). Output routes, fields and token counts match across revisions and runs. Negative deltas mean a reduction.

Times are per extraction/handler for config, request and scope, and per entire source for lexer. Allocations are Crystal-managed bytes per operation; they exclude native Tree-sitter allocation and do not measure peak RSS or whole-project scan throughput.

| Kernel / workload | Unit | Base time | Candidate time | Time delta | Base B/op | Candidate B/op | Allocation delta |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `config/route` | us | 25.77 (19.83-29.31) | 23.53 (21.87-27.51) | -8.7% | 1,952 | 1,616 | -17.2% |
| `config/unrelated_100` | us | 6197 (5847-7965) | 3406 (3103-3584) | -45.0% | 1,150,500 | 126,509 | -89.0% |
| `config/unrelated_200` | us | 1.49e+04 (1.201e+04-1.825e+04) | 8538 (6660-1.073e+04) | -42.7% | 2,297,686 | 251,350 | -89.1% |
| `request/alias` | us | 2.06 (1.613-2.321) | 2.668 (1.702-3.199) | +29.5% | 368 | 368 | +0.0% |
| `request/aliases_100` | us | 35.97 (20.94-38.28) | 34.66 (31.72-52.41) | -3.7% | 336 | 336 | +0.0% |
| `request/aliases_200` | us | 56.91 (43.31-61.93) | 74.9 (57.47-100) | +31.6% | 336 | 336 | +0.0% |
| `request/direct` | us | 0.7552 (0.4182-1.054) | 0.8092 (0.4469-1.177) | +7.1% | 144 | 144 | +0.0% |
| `request/duplicate_100` | us | 36.52 (25.34-50.89) | 46.29 (43.38-52.21) | +26.7% | 144 | 144 | +0.0% |
| `request/empty` | us | 0.5723 (0.4972-0.8355) | 0.8205 (0.4685-1.145) | +43.4% | 48 | 48 | +0.0% |
| `request/mixed` | us | 3.626 (2.905-5.091) | 4.141 (2.962-5.936) | +14.2% | 528 | 528 | +0.0% |
| `request/unicode` | us | 4.265 (3.536-5.313) | 5.131 (4.439-5.826) | +20.3% | 688 | 688 | +0.0% |
| `lexer/ascii_routes` | ms | 13.1 (11.98-43.31) | 10 (8.169-12.74) | -23.7% | 7,204,494 | 7,204,434 | -0.0% |
| `lexer/escaped_routes` | ms | 13.23 (11.11-18.15) | 17.11 (14.92-36.46) | +29.3% | 7,732,187 | 7,732,202 | +0.0% |
| `lexer/long_string` | ms | 0.1682 (0.1341-0.5554) | 0.1752 (0.1218-1.499) | +4.1% | 1,000,346 | 1,000,345 | -0.0% |
| `lexer/long_template` | ms | 7.355 (7.237-7.693) | 5.291 (4.475-17.1) | -28.1% | 1,000,543 | 1,000,543 | +0.0% |
| `lexer/unicode_routes` | ms | 16.55 (14.31-43.2) | 16.91 (15.33-73.41) | +2.2% | 11,015,424 | 11,015,422 | -0.0% |
| `scope/constant_header` | us | 64.91 (36.45-86.86) | 47.16 (38.49-50.44) | -27.3% | 3,525 | 3,632 | +3.0% |
| `scope/literal_headers` | us | 23.91 (17.02-26.65) | 16.64 (10.37-22.14) | -30.4% | 602 | 608 | +1.0% |

The static-config workloads include one ordinary route and an object with 100 or 200 unrelated nested properties. Early key filtering avoids decoding those unrelated values. The scope workloads contrast repeated literal header reads (which need no constant-resolution parse) with a module constant that still requires parsing. Request and lexer rows retain the existing representative workload matrix so costs of the stricter handling remain visible.

Reproduction:

1. Create a detached worktree at the base revision and install the same dependencies. Copy the three new scripts listed below into its `scripts/` directory without changing them; the existing request and lexer benchmark scripts are already present at the base.
2. In each worktree, compile each script with the flags above, using separate output binaries. Run the accuracy probe once. Run each benchmark binary with argument `31` and `GC_MARKERS=1` on the same pinned logical CPU, alternating revision order across four pairs on an otherwise idle machine.

```text
scripts/javascript_accuracy_probe.cr
scripts/javascript_static_config_benchmark.cr
scripts/javascript_method_scope_benchmark.cr
scripts/benchmark_js_request_fields.cr
scripts/javascript_lexer_benchmark.cr
```

Large unrelated-config workloads reduced median time by 42.7–45.0% and managed allocation by 89.0–89.1%. The ordinary route workload used 17.2% fewer managed bytes. Request-field allocations stayed approximately flat. Several request and escaped-lexer workloads had higher timing medians; these costs and their measured ranges are retained in the table.

## Code review

Self-review compared the complete production diff with the base revision. It covered full-literal decoding and malformed input, byte offsets and callee keys, static versus dynamic config values, property overwrite order, request receiver boundaries, and method scoping under direct request aliases and mutations.

Existing Express RegExp coverage now explicitly expects the real unnamed capture read through `req.params[0]`.

Review findings were addressed with regression coverage: decoded route paths keep their callee association; Unicode whitespace does not turn a nested object into a request receiver; the Fetch query fallback uses the shared wire-key decoder; and writes through local request aliases preserve reachable method branches. Existing `ConfigObject#string` evidence access remains available, with `resolved_string` used when routing needs a final value.

The shared static decoder leaves dynamic templates, legacy octal escapes and isolated Unicode surrogate code units unresolved. The selected accuracy cases and kernel benchmarks do not establish corpus-wide accuracy or whole-project throughput.

## Validation

- `just build` completed, followed by exact CLI checks for 18 new JS/TS fixtures (27 endpoints, parameter sets and requested callee locations) and the Crystal smoke scan (136 endpoints, no errors). These CLI checks preceded the final marker/prefilter refinements and the upstream rebase.
- Full local compact coverage on the initial main baseline: runner 48,373 examples; components 2,572 examples; core 13,707 examples. All groups passed. The first core run had two timing-only failures in unchanged JAX-RS/Ruby tagger tests; isolated retries and a complete core rerun passed with the same GC settings. No unrelated thresholds or implementations were changed.
- After the final marker/prefilter refinements: 87 request-field/key examples and 53 config-extractor examples passed; the 11-case accuracy probe remained exact and all benchmark result checks matched.
- After the final rebase, 184 focused TypeScript contract/decorator/DTO and JavaScript config/request examples passed. Final local `just check`: 2,700 files, zero issues. `git diff --check` passed.
- Integration validation of the final rebased commit is provided by the PR checks, including both supported Crystal versions and native Windows where applicable.
