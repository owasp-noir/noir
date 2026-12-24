# JavaScript analyzer improvement rounds

Started from freshly fetched main `92142b000`; rebased onto `052c4fe92`,
then `9b09a275e` before final validation. The intervening upstream changes
leave the JavaScript lexer and benchmark dependencies unchanged.

Each round records a concrete investigation and its regression or measurement.
Related examples share focused builds; broad verification is separate.

| Round | Investigation and result |
| --- | --- |
| 1 | Inspect the language engine, extractors, adapters, existing specs and current main. Compile a source-verified baseline. |
| 2 | Correct punctuation token starts and remove parser compensation offsets for mount arguments and loop bindings. |
| 3 | Capture string, template and regex opening positions independently of decoded payload length. |
| 4 | Remove escaped LF, CR, CRLF, U+2028 and U+2029 continuations from route values. |
| 5 | Recognize leading regex literals consistently in lexing, delimiter matching and comment masking. |
| 6 | Recognize regex operands after await and yield. |
| 7 | Share modern regex flag handling, including v; slice flags once. |
| 8 | Stop regex literals at every JavaScript line terminator, including after a backslash. |
| 9 | End line comments correctly in both byte and character scanner APIs. |
| 10 | Apply the same comment boundaries inside template substitutions. |
| 11 | Consume unterminated block comments through EOF without exposing a final delimiter. |
| 12 | Reject negative/out-of-range offsets and mismatched opening delimiters. |
| 13 | Measure value-token storage; reject it because growing value arrays increased allocation by roughly 34–48%. |
| 14 | Trial delayed string assembly and pin escape/position behavior; later common-input measurements required the revised path in round 23. |
| 15 | Reuse the shared template boundary scan and copy the payload once. |
| 16 | Discover runtime exports from syntax instead of matching examples or local alias names as methods. |
| 17 | Cover multiple/destructured bindings, erased types, default/ambient declarations and the contextual type alias case. |
| 18 | Cache export metadata by source and grammar path, reset between scans, and test provenance/cache isolation. |
| 19 | Add HEAD/OPTIONS catch-all coverage and retain HonoX's existing offset-consuming regex constants. |
| 20 | Check real Astro/SvelteKit handler selection, distinguish ALL from fallback, and select actual catch-all callees. |
| 21 | Run the whole suite; detect a local-alias line regression and a separate Python wall-clock limit violation. |
| 22 | Preserve local declaration locations, including forward declarations; keep remote re-exports separate from same-named local functions. |
| 23 | Profile ordinary, Unicode and escaped routes as well as large literals. Use a bounded ASCII byte scan with a single-pass escape/Unicode fallback; prioritize common escapes. Add empty/leading-escape regressions and GC diagnostics. |
| 24 | Validate the final tree, review the complete patch, and verify PR CI before merging. See final validation below. |

## Accuracy and provenance evidence

The pre-change lexer/scanner source failed all **13** initial boundary
regressions. The final focused runs pass **97 lexer/scanner examples** and
**8 export metadata examples**. These cover existing adjacent tests as well
as the new cases.

New Astro and SvelteKit fixtures expect **10** and **8** endpoints respectively,
with negative cases for literal examples, type-only/default exports, renamed
locals and the other framework's catch-all spelling. Separate callee assertions
cover HEAD/OPTIONS and explicit method precedence.

Local aliases retain the implementation declaration line. A remote re-export
retains its export location and cannot resolve to an unrelated local binding.
This preserves the existing SvelteKit aliased-handler source contract.

Framework selection was checked against these upstream runtime files:

- [Astro endpoint runtime](https://github.com/withastro/astro/blob/main/packages/astro/src/runtime/server/endpoint.ts), blob `8359cb1c98177ae649229b1874342c59930e2e8b`: explicit method, then ALL, then GET for otherwise unhandled HEAD.
- [SvelteKit endpoint runtime](https://github.com/sveltejs/kit/blob/main/packages/kit/src/runtime/server/endpoint.js), blob `5766e9da211e1de935d68cf4d70bf0aeadfd3168`: explicit method or fallback, with GET serving HEAD when HEAD is absent.

## Performance reproduction

Build `scripts/javascript_lexer_benchmark.cr` on both revisions using Crystal
1.22.0, `--release --no-debug`, through `scripts/compile_gate.sh`. Use the same
benchmark script on the baseline and candidate. Run each binary with `11`.
The matrix warms before sampling; a separate non-inlined counting function
keeps temporary lexer instances out of the sampling frame. The script reports
allocated bytes, collector cycles and heap size. `11 --no-gc` additionally
isolates lexer execution from collector pauses.

The table uses normal GC operation: six interleaved process pairs, alternating
order, and medians of eleven samples per process. No compilation or test runs
were active. Inputs contain 75,000 tokens for each route case and five tokens
for each large-literal case. Both versions preserved those counts. Allocation
is cumulative managed allocation inside tokenization, including temporary
objects. It does not measure retained memory or whole-process peak RSS.

| Workload | Baseline ms | Candidate ms | Speed ratio | Baseline allocated bytes | Candidate allocated bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| ascii_routes | 6.524 | 5.879 | 1.11x | 7,732,402 | 7,204,610 |
| unicode_routes | 9.805 | 9.656 | 1.02x | 11,015,362 | 11,015,488 |
| escaped_routes | 6.506 | 6.240 | 1.04x | 7,732,716 | 7,732,760 |
| long_string | 6.628 | 0.112 | 59.12x | 2,097,706 | 1,000,018 |
| long_template | 9.938 | 2.353 | 4.22x | 2,098,866 | 1,000,434 |

Large-literal allocation falls by approximately **52.3%**; ASCII route
allocation falls by approximately **6.8%**. Unicode/escaped allocation is
unchanged within measurement variation. The corresponding collector-isolated
run also improved all five measured times. Identical-source controls exposed
collector-related timing variation during profiling, so the script retains
both normal and collector-isolated modes. These are synthetic lexer workloads;
they do not establish whole-project throughput or corpus-wide FP/FN rates.

## Final validation

Validated on main `9b09a275e` plus this patch, using Crystal 1.22.0 on
Linux with four CPU cores and 16 GiB available memory:

- `just build` and `just spec-build`: successful.
- Complete suite, using the same freshly built binary and sequential groups:
  `bin/noir_spec --tag '~functional'` — **12,673 examples, zero failures/errors**;
  `bin/noir_spec --tag functional` — **41,723 examples, zero failures/errors**.
- `bin/noir_spec --order 424242 -e JavaScript`: **47 examples, zero failures/errors**.
- `just check`: formatting and Ameba successful, **2,333 files** checked or cached.
- Fresh CLI Crystal smoke scan: **136 endpoints**. Astro/SvelteKit boundary
  fixtures: **10/8 endpoints**, with declaration-line and GET/HEAD/OPTIONS
  callee assertions checked against the CLI JSON output.
- Complete diff reviewed for parser offsets, literal boundaries, runtime/type
  exports, alias provenance, framework handler precedence and cache lifetime.
  `git diff --check` is clean. PR checks must also pass before merging;
  their final results are recorded on the pull request.

The first broad run had one alias-source failure, corrected in round 22. Its
unchanged Python Flask scaling bound also measured 32.04 seconds during
concurrent tests/lint, and 20.95 seconds in isolation, against a 20-second
limit. Python code and timing assertions were not relaxed. The upstream Ruby
improvement report records similar timing sensitivity. Both complete final
suite groups passed when run sequentially, without concurrent builds or lint.
