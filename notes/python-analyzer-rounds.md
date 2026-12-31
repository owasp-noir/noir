# Python analyzer accuracy and resource rounds

Base: `c0932b9b6e3e55d3e08ece9abee50c5b56829230`, fetched from
`origin/main` before branching to `fix/python-analyzer-accuracy-performance`.
Rebased onto the subsequent Rust-only main commit
`a290141b619ca026f102537d8973f9b450ba5d68` before publication.

A round is one separately checked behavior or resource investigation.
Related rounds share implementation commits and focused test builds.
The CPython oracle evaluates fixed expressions authored in the check script.
The analyzer uses static source analysis.

| Round | Investigation | Evidence |
| --- | --- | --- |
| 1 | Bound values returned by a request-key lookup. | Focused oversized-value regression. |
| 2 | Keep numeric tokens out of the identifier fast path. | Integer with a misleading lookup entry stays unresolved. |
| 3 | Normalize whitespace in attribute references. | Spaced attribute resolves to the same key. |
| 4 | Preserve Unicode identifiers. | Korean identifier control. |
| 5 | Preserve Unicode qualified identifiers. | Korean namespace control. |
| 6 | Re-evaluate a cached expression after assignment. | Same syntax, changed value. |
| 7 | Re-evaluate cached syntax in each lexical scope. | Same syntax, independent lookups. |
| 8 | Allow an unresolved name to become known. | No memoized evaluation result. |
| 9 | Allow a missing helper to become available. | Helper resolver remains per call. |
| 10 | Read helper globals at evaluation time. | Mutated helper namespace control. |
| 11 | Reject malformed expressions before lookup. | Repeated malformed syntax makes no lookup calls. |
| 12 | Clear expression plans at scan reset. | Shared reset preserves new-scan values. |
| 13 | Resolve a join separator from a known name. | Named-separator regression. |
| 14 | Resolve a concatenated separator. | Concatenation before joining. |
| 15 | Resolve a concrete interpolated separator. | F-string separator regression. |
| 16 | Unwrap a parenthesized list supplied to join. | Parenthesized-sequence regression. |
| 17 | Ignore comments between sequence elements. | Comment-bearing join control. |
| 18 | Preserve the empty result of joining an empty tuple. | Empty-sequence control. |
| 19 | Resolve names inside a joined sequence. | Independent separator and element lookups. |
| 20 | Retain nested literal joins. | Nested-join compatibility control. |
| 21 | Keep unknown separator objects opaque. | Unknown-object rejection. |
| 22 | Reject bytes separators for text keys. | Bytes/text rejection. |
| 23 | Reject keyword arguments to str.join. | Invalid-signature rejection. |
| 24 | Reject an unknown unpacked sequence. | Starred-sequence rejection. |
| 25 | Bound a symbol-supplied separator. | Oversized-separator regression. |
| 26 | Check total join size before appending. | Combined-output bound. |
| 27 | Select one character from a concrete string. | Positive index regression. |
| 28 | Index Unicode strings by characters. | Korean character selection. |
| 29 | Select a character with a negative index. | Negative-index regression. |
| 30 | Select a fully known tuple element. | Tuple-selector regression. |
| 31 | Select a fully known list element. | List-selector regression. |
| 32 | Select a string-keyed literal dictionary value. | Dictionary-selector regression. |
| 33 | Honor the last duplicate dictionary key. | Duplicate-key regression. |
| 34 | Slice a known string with an omitted start. | Prefix-slice regression. |
| 35 | Slice with a negative start and omitted stop. | Suffix-slice regression. |
| 36 | Slice Unicode strings by characters. | Unicode slice regression. |
| 37 | Reject an out-of-range character index. | Bounds rejection. |
| 38 | Do not partially resolve a dictionary with unknown values. | Unknown-value rejection. |
| 39 | Reject a runtime-computed numeric index. | Unknown-index rejection. |
| 40 | Do not assume a runtime collection is a literal. | Unknown-collection rejection. |
| 41 | Do not coerce floating-point indices. | Float-index rejection. |
| 42 | Keep boolean indexing outside the supported subset. | Boolean-index rejection. |
| 43 | Resolve raw f-string content without decoding its backslash. | Raw interpolation regression. |
| 44 | Decode Python escapes in normal f-string text. | Newline escape regression. |
| 45 | Collapse escaped f-string braces before decoding text. | Escaped-brace regression. |
| 46 | Resolve concatenation inside an interpolation. | Compound-field regression. |
| 47 | Resolve a literal expression inside an interpolation. | Literal-field regression. |
| 48 | Resolve a known join inside an interpolation. | Join-field regression. |
| 49 | Preserve multiline interpolated text. | Triple-quoted control. |
| 50 | Allow !s only for already resolved strings. | String-conversion regression. |
| 51 | Preserve adjacent f-string evaluation. | Adjacent-string control. |
| 52 | Decode an escaped quote in interpolated text. | Escaped-quote regression. |
| 53 | Preserve an empty interpolated string. | Empty-value control. |
| 54 | Keep Python repr conversion opaque. | Unsupported-conversion control. |
| 55 | Keep format specifications opaque. | Unsupported-format control. |
| 56 | Keep debug interpolation opaque. | Debug-field control. |
| 57 | Keep unresolved interpolations opaque. | Unknown-field control. |
| 58 | Bound the completed interpolation. | Repeated-value output bound. |
| 59 | Bound expression input before parsing. | Input-size control. |
| 60 | Bound nested expression compilation and evaluation. | Depth-budget control. |
| 61 | Resolve helpers with multiple namespace components. | Qualified-helper regression. |
| 62 | Bind reordered helper keywords by name. | Keyword-order control. |
| 63 | Reject duplicate helper formal parameters. | Invalid-signature regression. |
| 64 | Reject positional arguments after keywords. | Invalid-call regression. |
| 65 | Reject duplicate call keywords. | Duplicate-keyword control. |
| 66 | Keep variadic helper signatures opaque. | Positional-rest and keyword-rest controls. |
| 67 | Respect a helper parameter shadowing a global namespace. | Attribute-shadowing control. |
| 68 | Keep descriptor-bearing type namespaces opaque. | Descriptor control. |
| 69 | Resolve a selected literal before helper forwarding. | Selected-argument regression. |
| 70 | Respect a local binding that hides a helper. | Local-shadowing control. |
| 71 | Do not recursively invoke helper arguments. | Nested-helper control. |
| 72 | Do not execute recursive helper returns. | Recursive-return control. |
| 73 | Resolve named-separator module constants. | Source-index module key regression. |
| 74 | Propagate literal selectors through request events. | Module and direct dictionary selections reach their request fields. |
| 75 | Preserve request-local bindings when sharing expression plans. | Handler shadowing and reassignment controls. |
| 76 | Compare the Flask scanner with fixed CPython expression results. | 82 explicit GET declarations, 81 inputs: FP 1 to 0, FN 72 to 0. |
| 77 | Compare aiohttp and supply constants from each handler's defining module. | 82 explicit GET declarations, 81 inputs: FP 1 to 0, FN 78 to 0; five adapter scope controls pass. |
| 78 | Measure repeated expressions against the original implementation. | Eight measured alternating pairs; concatenation time falls 96.9%, join time 97.1%. |
| 79 | Measure cache churn and bound retained syntax. | Unique-expression allocation falls 4.8%; 128 entries and 8,192 retained nodes cap the cache; large flat expressions remain supported. |
| 80 | Review scope, ownership, literals and whole-project compatibility. | Fixed physical-newline, namespace-as-scalar and future-local shadowing defects; complete suite and publication checks recorded below. |

## Accuracy and validation

The original 72-example focused matrix failed 30 examples on the original
parser. The final change adds 90 unit examples, including additional scope,
precision, cache and adapter controls. The broader parser group passes
815 examples and the aiohttp adapter group passes five.

`scripts/check_python_key_expressions.py` generates fixed examples in
Flask and aiohttp syntax. CPython supplies the concrete string keys. A
namespace-plus-string control raises before a request read and must produce
no parameter. Scores cover the explicit GET declarations and query inputs
in these examples; implicit framework routes are outside this comparison.
Each key appears as a subscript, a getter argument and an assigned value.
The checked-in YAML fixtures and fresh generated sources agree.

| Scan | Routes TP / FP / FN, base and final | Base fields TP / FP / FN | Final fields TP / FP / FN |
| --- | --- | --- | --- |
| Flask | 82 / 0 / 0 | 9 / 1 / 72 | 81 / 0 / 0 |
| aiohttp | 82 / 0 / 0 | 3 / 1 / 78 | 81 / 0 / 0 |

The first core-only CLI restored all Flask inputs and 42 aiohttp inputs.
The aiohttp module lookup restored the remaining 39. Its exports are lazy
and shared per defining file. Local parameters and future local writes
hide those globals. Imported handlers use their own module's source.

The complete pre-escape-guard suite ran 16,758 unit and 48,287 functional
examples. Functional examples all pass. One C# DTO timing guard exceeded
its threshold in the unit run and passed when rerun independently. The
last literal-escape guard is covered by the complete affected parser
group (815 examples), the five adapter examples, and final CLI checks.
The final CLI repeats the zero-FP/zero-FN oracle results, rejects an
unsupported named-Unicode key, and finds 136 Crystal smoke-test endpoints
without errors. Formatting and lint pass across 2,646 files before the
Rust-only rebase. Final PR CI results will be
recorded on the pull request.

## Expression ownership and limits

Plans retain owned strings and immutable syntax structure. Each evaluation
uses the caller's current lookup and helper resolver. The cache retains at
most 128 expression texts and 8,192 syntax nodes, with eviction under its
mutex. Failed plans are cached and the shared scan reset clears them.
Leaf plans share empty storage. No native AST node or per-call resolved
binding is retained. Input and resolved output are limited to 4,096 bytes;
compilation and evaluation retain a 16-level depth limit. Large valid flat expressions
can displace older cache entries.

Only resolved text values are used as keys. Bytes, unknown values, arbitrary
calls, unpacked joins, unsupported formatting and non-string namespaces
remain unresolved. Named Unicode escapes and unrepresentable code points
also stop literal expression plans. Helper calls retain their existing
single-call boundary.
Physical CRLF and CR source newlines normalize before escape decoding, so
an explicit backslash-r still denotes CR. Byte fixtures opt out of Git's
line-ending conversion.

## Performance

Compile the same `scripts/benchmark_python_key_expressions.cr` on both
revisions using Crystal 1.22.0, `--release --no-debug` and
`--link-flags=-Wl,--no-export-dynamic`. Run fresh processes pinned to CPU 0.
After one warm-up pair, measure eight alternating base/final pairs, with
10,000 resolutions per workload and three samples per process. The table
reports the median of process medians. Successful resolution counts match
for both implementations. Allocations are GC-managed bytes, excluding
prebuilt inputs and process startup.

| Workload | Base ms | Final ms | Base allocated bytes | Final allocated bytes |
| --- | ---: | ---: | ---: | ---: |
| concat | 206.85 | 6.41 | 12,961,704 | 4,162,952 |
| join | 228.51 | 6.74 | 8,162,456 | 2,080,728 |
| unknown | 103.03 | 3.09 | 1,760,824 | 240 |
| reference | 0.99 | 1.46 | 0 | 0 |
| unique | 195.43 | 202.98 | 13,120,592 | 12,485,712 |

Repeated concatenation and join are faster in all eight pairs and allocate
67.9% and 74.5% fewer bytes respectively. Unique expressions allocate 4.8%
fewer bytes, with a 3.9% higher elapsed-time median in this run (six of eight
pairs are slower). Bare references allocate zero bytes in both versions;
their median rises by 0.47 ms per 10,000 resolutions, with five of eight
pairs slower. Reference and unique timings vary, and these measurements
establish no speedup for those workloads. These measurements cover the
request-key resolver; whole-scan runtime includes detection and other work.
