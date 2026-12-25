# Ruby analyzer follow-up rounds

Initial base: `0bb01578f11f69a422adaf9be32bf2d7397a5922`, fetched from main
before creating `fix/ruby-analyzer-followup`.

Before publication the branch was rebased onto main at
`bd111e0a6`. Intervening changes did not overlap any file in this PR.
The complete local suite/build/smoke results below precede that rebase;
focused Ruby specs and lint were repeated afterward. PR CI validates the
combined tree on both supported Crystal versions.

Each round records a separate behavior or compatibility check. Related rounds
share focused spec runs. The final suite, builds and benchmark are separate
checks. No Ruby application code is executed to discover routes.

| Round | Investigation and implementation | Validation |
| --- | --- | --- |
| 1 | Preserve a snapshot of the original Ruby modules and establish latest-main ancestry. | Original-source comparison uses the same new spec and unchanged native parser. |
| 2 | Ordinary quoted literals should not enter a regex/escape decoder. Add a byte-slice fast path. | Existing literal tests and syntax-index benchmark. |
| 3 | Percent strings with escaped delimiters were reported with raw backslashes. Decode paired and unpaired delimiters. | Percent `%Q`, `%q` and `%()` cases. |
| 4 | Hexadecimal bytes in paths and keys were unresolved. Decode one or two hex digits. | Encoded slashes and `page` query field. |
| 5 | Octal bytes were unresolved. Consume at most three digits. | Encoded path slashes and a following numeric character. |
| 6 | Preserve fixed Unicode decoding. | Four-digit codepoint regression. |
| 7 | Support braced Unicode lists and supplementary codepoints. | Korean text and an emoji codepoint. |
| 8 | Byte escapes can form UTF-8 sequences or invalid bytes. Combine bytes before validating output. | Hex/octal UTF-8 sequences; invalid byte rejected. |
| 9 | Invalid Unicode and unsupported control/meta escapes must stay unresolved. Stop falling back to raw literal paths. | Invalid surrogate, out-of-range codepoint and control escape cases. |
| 10 | Ruby double quotes have escapes beyond JSON's set. Decode Ruby's standard characters and preserve single-quote semantics. | Bell, escape, whitespace and unknown-escape cases. |
| 11 | Ruby line continuations are absent from the runtime string. Consume LF and CRLF continuations. | Both newline forms. |
| 12 | Escaped markers are literal even beside actual interpolation. Record only AST interpolation spans. | Mixed escaped and executable markers in one path. |
| 13 | Decoding backslashes before interpolation changes textual parity. Use AST spans rather than a replacement regex. | Decoded slash immediately before a placeholder. |
| 14 | Span offsets must remain bytes after Unicode content. | Multibyte prefix followed by an escape and interpolation. |
| 15 | Bare class/global variable interpolation was incomplete. Normalize only the AST-marked expression. | Class and global variable placeholders. |
| 16 | Regex escapes have different semantics from strings. Preserve them and replace only actual interpolation nodes. | Regex containing escaped and actual markers. |
| 17 | Quoted symbol names use the same literal semantics. Decode literal names, retain dynamic names as unknown. | Encoded query key and escaped percent-symbol delimiter. |
| 18 | Interpolated percent-array elements are not static values. Leave them unresolved. | `%W` and `%I` known/unknown elements. |
| 19 | Rails substitutes raw Ruby templates. Preserve that API and expose decoded path templates separately. | Raw template compatibility and existing Rails parser specs. |
| 20 | Hanami, Padrino and WEBrick must consume path templates exactly once. Adapt URL mapping, without introducing file walking or parsing in adapters. | Framework parser specs and new functional fixtures. |
| 21 | Optional parameter declarations were missing from shadowing. Collect the declaration name without treating default-expression identifiers as bindings. | Optional/default query and cookie cases. |
| 22 | Rest, keyword, keyword-rest and block-capture names hide outer receivers. Share one parameter-binding reader. | Lambda and request-shadowing regressions. |
| 23 | Destructured parameters hide multiple names. Recurse through parameter patterns and restore outer bindings. | Nested destructuring and parsed-body aliases. |
| 24 | Parentheses around body IO and parsed aliases hid provenance. Unwrap one expression while preserving ambiguous multi-expression forms. | Wrapped aliases and uncertain expression rejection. |
| 25 | Hash plural accessors read multiple independent input keys. Yield all keys for `values_at`/`fetch_values`, only the first for `fetch`/`dig`. | Query/cookie/JSON plural reads and dynamic-key exclusion. |
| 26 | A parser namespace does not make every parse method a JSON decoder. Match both namespace and method before tracing arguments. | Negative custom/JSON query parser and positive standard parsers. |
| 27 | Default servlet arguments still identify the request variable. Expand indexed parameter names. | WEBrick servlet with default arguments. |
| 28 | Quoted symbol/string visibility lists affect Action Cable actions. Resolve only static names. | Private actions omitted; a literal public override restored. |
| 29 | Repeated body analysis need not reparse identical fragments. Cache owned field lists by source and request name, with shared caps/reset callbacks and copied return arrays. | Mutation/context/reset checks and cold/warm benchmarks. |
| 30 | Interpolation metadata must not enlarge every argument or duplicate dynamic strings. Reuse the child-storage slot for spans and omit leaf arrays. | Argument size remains 32 bytes; existing container consumers and allocation benchmark. |
| 31 | Validate corrections against the original modules, then across consumers and the complete project. | Baseline: 34 examples, 32 failures. Branch: 34 examples, 0 failures; 76 examples with adjacent parser specs. |
| 32 | Review correctness, representation, resource costs and integration before publishing. | Final validation and CI results below. |

## Representation and scope

String interpolation stores relative byte ranges, not native nodes or a second
copy of the source. Literal children remain available as argument arrays. Leaf
arguments allocate no empty child array. The argument record is 32 bytes on this
64-bit environment, matching the baseline. Parser results are owned records;
native nodes never escape their parse callback.

Control/meta escape combinations remain unresolved. Escape decoding never
executes interpolation. Raw dynamic string templates remain available for the
Rails binding API. URL consumers use decoded templates that replace only AST
interpolation spans. This avoids rewriting escaped literal markers.

## Performance reproduction

Compile `scripts/ruby_followup_benchmark.cr` with Crystal 1.22.0, `--release`
and `--no-debug`, through `scripts/compile_gate.sh`. On Linux append
`--link-flags=-Wl,--no-export-dynamic`. Run the same script against the baseline
and branch with no other builds or tests active.

The default is 500 distinct sources and seven trials, with cold and warm
extractor caches. The syntax-index counter must remain 10,500 calls; body field
counts must remain 1,000 or zero. Allocated bytes are Crystal GC allocations,
not retained memory. These synthetic workloads do not measure whole-project
scan speed or corpus-wide FP/FN rates. All workload results, including cold
costs, belong in the comparison.

Final idle measurements use four baseline/branch process pairs, alternating
their order. Each process reports seven-trial medians; the table takes the
median of those four process medians. All seven semantic counts in every
process agreed across revisions. Put the unchanged benchmark script at the
same relative path in the baseline checkout to reproduce it there.

| Workload | Cache | Baseline ms | Branch ms | Baseline GC bytes | Branch GC bytes |
| --- | --- | ---: | ---: | ---: | ---: |
| source_index | cold | 307.808 | 295.529 | 58,713,592 | 49,544,008 |
| source_index | warm | 0.437 | 0.403 | 0 | 0 |
| body_fields | cold | 113.574 | 105.622 | 6,384,352 | 5,392,640 |
| body_fields | warm | 109.456 | 0.345 | 6,381,536 | 41,040 |
| body_no_fields | cold | 92.446 | 91.958 | 5,376,296 | 4,312,336 |
| body_no_fields | warm | 93.899 | 0.263 | 5,379,184 | 15,728 |
| body_no_hint | cold | 0.561 | 0.675 | 15,872 | 16,000 |
| body_no_hint | warm | 0.511 | 0.476 | 17,808 | 15,664 |

Cold syntax-index GC allocations fell 15.6%; cold body-field allocations fell
15.5%. Warm body-field time fell 99.7% with the new bounded result cache.
Whole-process peak RSS medians were 67,648 KiB baseline and 67,018 KiB branch
(four fresh children per revision, Python `resource.getrusage(RUSAGE_CHILDREN)`).
RSS improvement is modest; GC allocation reduction is not a retained-memory
reduction of the same size.

Cold syntax-index time medians ranged 276.009–312.713 ms baseline and
275.489–307.084 ms branch. Their ranges overlap; the aggregate 4.0% decrease
does not establish a reliable index-speed improvement. The no-hint cold gate
was 0.114 ms slower per 500 handlers, despite keeping the original early return;
its full result is included rather than treating this submillisecond path as
a speed win. No timings are enforced as test thresholds.

## Final validation

- Original-source comparison: 34 examples, 32 failures; current focused comparison: 34 examples, 0 failures.
- Adjacent standalone Ruby parser specs: 76 examples, 0 failures.
- Changed Crystal files: Ameba passed.
- `just test`: 12,740 unit examples and 41,885 functional examples, no failures
  or errors. The two unit pending entries were built-binary CLI groups;
  rerunning `bin/noir_spec -e 'built binary'` after `just build` passed all
  98 examples with no pending entries. All five new functional fixtures passed.
- `just build` passed. CLI JSON smoke: Crystal fixtures returned 136 endpoints,
  and the Sinatra follow-up returned exactly two paths and six expected
  parameters without shadowed fields; both reports had no errors.
- Manual code review checked native-node lifetimes, byte/character offsets,
  delimiter and interpolation handling, Rails template compatibility, receiver
  provenance, scope restoration, cache ownership/caps/reset and framework
  consumers. Record equality/hash/clone still use the stored instance variables;
  overriding the child-array accessor does not drop interpolation metadata.
  No remaining blocker was found in the reviewed Ruby diff.
