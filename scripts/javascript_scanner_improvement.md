# JavaScript scanner and static mount follow-up

Base revision `0bb01578f` includes the earlier JavaScript lexer and route
export changes. This pass focuses on argument boundaries, visibility of code
inside literals, and static mounts in Express and Fastify.

## Accuracy checks

Nine of the first twelve scanner examples failed on the base revision. For
example, the first argument in `f(/[)]/gi, router)` was cut off at `/[`.
A comment between an assignment and a regex could also leave the pattern's
text visible to downstream searches. All twelve examples pass with the
shared scanner, including the controls for division and partial input.

The new functional fixtures specify complete sets of GET endpoints. Counts
include the Express mount path itself under Noir's existing convention.
The baseline CLI was built from the preceding JavaScript PR head
`60dc68661`. Its JavaScript source matches the base revision. The intervening
source changes affect Go, Kotlin, Python and Rust.

| Fixture | Expected | Extra before | Missing before | Extra after | Missing after |
| --- | ---: | ---: | ---: | ---: | ---: |
| Express static boundaries | 7 | 2 | 1 | 0 | 0 |
| Fastify static boundaries | 3 | 1 | 2 | 0 | 0 |

Express reported two examples from string and template text as mounts.
It missed the asset served by a call with an options object. Fastify
attached an unrelated plugin's directory to the HTTP surface and missed
both actual assets. The tests compare method and URL, since the total
count alone would conceal errors across these two fixtures.

The Fastify pass checks direct package calls and module-level bindings.
It reads literal paths and supported `__dirname` joins, and skips dynamic
paths, computed keys and spreads. It does not resolve arbitrary wrappers,
cross-module aliases or all lexical shadowing. The scanner still uses
lexical context for ambiguous slashes. These fixtures measure particular
regressions and do not give a project-wide false positive or false negative rate.

## Reproducing the measurements

Copy `scripts/javascript_scanner_benchmark.cr` to the same path in a clean
checkout of the base revision. On each revision run the following with
Crystal 1.22.0 on Linux.

```sh
scripts/compile_gate.sh crystal build scripts/javascript_scanner_benchmark.cr \
  --release --no-debug --link-flags=-Wl,--no-export-dynamic -o /tmp/js-scanner
/tmp/js-scanner 11
```

Keep separate binaries for the two revisions. Run six pairs with the order
reversed on alternate pairs, without concurrent builds or tests. The table
gives the median of the six process medians for each revision. Each process
warms each operation three times and collects before each timed sample.
GC remains enabled. The input sizes and checksums agreed across all runs.
All six pairs favored the candidate on every measured workload.

| Operation | Base ms | New ms | Speed ratio | Base allocated bytes | New allocated bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| 10,000 ASCII argument reads | 11.344 | 1.381 | 8.21x | 6,880,048 | 640,000 |
| 10,000 Unicode argument reads | 12.681 | 1.383 | 9.17x | 5,920,048 | 640,000 |
| 10,000 argument reads with comments | 11.500 | 2.467 | 4.66x | 6,880,072 | 1,760,000 |
| Mask 5,000 route declarations | 2.883 | 1.682 | 1.71x | 1,300,368 | 570,016 |
| Mask 400 nested templates | 6.963 | 0.035 | 198.89x | 4,572,696 | 6,912 |
| Tokenize 300 long regex routes | 10.238 | 4.354 | 2.35x | 4,628,920 | 1,110,688 |

Allocated bytes are cumulative managed allocations during the measured
operation. Peak RSS and full project throughput were not measured.
The 400-level template case specifically stresses repeated copying in the
old algorithm. Ordinary route masking is a separate workload.

## Investigation log

| Round | Check and outcome |
| --- | --- |
| 1 | Verify the new branch includes the preceding fix and capture the base scanner and lexer sources. |
| 2 | Reproduce a first-argument regex truncated at a character class containing a closing parenthesis. |
| 3 | Exercise leading block and line comments before the first regex. Preserve intervening source whitespace. |
| 4 | Compare argument extraction with matching when consecutive comments follow a keyword. Use the same scan for both. |
| 5 | Check the opposite case of division after an identifier and a comment. |
| 6 | Distinguish keyword-shaped member names from keywords in the scanner and lexer. |
| 7 | Check a commented assignment followed by a regex. Hide regex text from code searches. |
| 8 | Compare character and byte offsets after a multibyte prefix and Unicode line separators. |
| 9 | Recover at an unescaped carriage return while retaining escaped CRLF in strings and substitutions. |
| 10 | Verify strings, regexes and comments inside substitutions stay hidden while nested executable code remains visible. |
| 11 | Treat an initial hashbang as a line comment without dropping subsequent code. |
| 12 | Check escaped interpolation and incomplete substitutions. Keep unconfirmed expressions hidden. |
| 13 | Replace rolling character windows and UTF-8 reconstruction with source spans. Check ASCII, Unicode and comment workloads. |
| 14 | Build masks directly in the output buffer. Preserve byte positions in literal masks and character positions in comment masks. |
| 15 | Eliminate recursive template restoration. Check an explicit stack at 6,000 levels and measure at 400. |
| 16 | Reuse the regex boundary when building a lexer token. Check escaped slashes, character classes, flags and Unicode offsets. |
| 17 | Compare actual CLI output against the two new endpoint sets. Identify compensating extra and missing results. |
| 18 | Restrict Express mount receivers to executable code and check real calls inside template expressions. |
| 19 | Test an isolated mount with whitespace or comments before arguments, an options object and a dynamic directory control. |
| 20 | Bind Fastify static options to one registration and reject unrelated plugins. |
| 21 | Check static plugin aliases, default and named imports, type-only imports and typed options. |
| 22 | Check directory joins, reverse key order, omitted prefix, disabled serving, nested keys, spreads and dynamic values. |
| 23 | Check middleware handler attribution and the ordering of the minified-file guard. Review the parser and adapters together. |
| 24 | Rebuild both benchmark binaries with identical scripts and compare timing, allocation and output checksums. |
| 25 | Validate the complete application, fixture outputs, suite and PR checks. |

## Validation

On Linux with Crystal 1.22.0, `just build`, `just spec-build` and
`just check` passed. Focused runs passed 116 lexer and scanner examples
and 5 Fastify examples. The full binary ran in sequential groups.

- `bin/noir_spec --tag '~functional'` passed 12,829 examples.
- `bin/noir_spec --tag functional` passed 41,863 examples, including the
  runtime reference comparisons for Express, Hono and NestJS.
- Neither group had failures, errors or pending cases.
- A fresh CLI scan of the Crystal fixtures reported 136 endpoints and
  no errors. The two new JavaScript fixtures matched the sets above.

The first unit run flagged the moved comment helper in the text helper
inventory. Updating its location and removing the retired argument reader
reduced the inventory by one definition. The boundary check and complete
unit rerun passed without changes to the check itself. PR checks are
reported separately on GitHub.
