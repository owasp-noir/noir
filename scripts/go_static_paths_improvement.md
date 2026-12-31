# Go static path improvement rounds

Base: main `c0932b9b6e3e55d3e08ece9abee50c5b56829230`.

Each round is a separately asserted behavior. Related rounds share parser fixes.
The preserved main checkout is used to replay the same regression cases.
These controlled cases do not estimate precision or recall on arbitrary projects.
| Rounds | Behavior | Main | Updated |
|---|---|---|---|
| 01–10 | Import aliases, package shadows, blank and dot imports | 4/10 pass | 10/10 pass |
| 11–30 | Unicode trimming, bounded repetition and replacement, slice joins | 5/20 pass | 20/20 pass |
| 31–45 | Path components, URL escaping, scalar conversions | 1/15 pass | 15/15 pass |
| 46–65 | Go format fragments, scalar spacing, padding, precision and quoting | 2/20 pass | 20/20 pass |
| 66–75 | Expansion budgets and Go byte-slice bounds | 6/10 pass | 10/10 pass |
| 76–80 | Grouped shadows, forward dependencies and allocation scaling | 2/5 pass | 5/5 pass |

All 80 primary rounds pass. Preserved main passes 20 of those rounds.
Including review follow-up, preserved main passes 24/93 and the update passes 93/93.

The first group fixes four false static values and two missed static values.

## Review follow-up

Rounds 81–93 cover issues found during review: Go zero padding with precision,
zero-value integer precision, alternate base prefixes, general integer flags,
octal O, unsupported raw quoting, non-path dynamic messages, local type aliases,
unrelated dot imports, escaped import paths and bounded wrapper/argument growth.
All 93 focused examples pass. Package initializers keep their existing fast path by indexing function locals only when a helper is used inside a function.

A differential check generated 4,198 Go reference expressions using Go 1.27.5.
The analyzer folded 3,811 of them; every returned value matched Go. Unsupported
representations remain unread. These combinations are validation inputs, not
additional improvement rounds. The first broad Go parser run found a non-path
message regression, which the review fixed without changing its expectation.

Author review covered import identity, local and type shadows, byte and rune
semantics, expansion budgets, and metadata lifetimes across nested parses.
This is author review; it does not claim independent reviewer approval.


## Reproducing the reference comparison

Build the probe and supply a Go compiler executable:

```sh
scripts/compile_gate.sh crystal build scripts/go_static_paths_reference.cr \
  --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/go_static_paths_reference
python3 scripts/go_static_paths_reference.py \
  --go /path/to/go --probe bin/go_static_paths_reference
```

The generated inputs cover format flags, widths and precision for strings and
integers, POSIX path components, Unicode cutsets and replacement counts.
The probe checks every returned value and counts unread expressions separately.

## Route expression benchmark

Both builds use Crystal 1.22.0 with `--release --no-debug` and the Linux
`--no-export-dynamic` linker flag. Each process validates one warmup, then
measures five samples per input size. The table takes the median of those
medians across three paired process runs, alternating build order. All methods
and complete paths are asserted outside the timed region. The input registers
routes through `path.Join` and `strings.ToLower`.

This measures route extraction including parsing. GC bytes count Crystal-managed
allocations; tree-sitter allocations are native. The source, runtime and output
validation are the same on both refs.

| Routes | Main ms | Updated ms | Speedup | Main GC bytes | Updated GC bytes | Allocation reduction |
|---|---:|---:|---:|---:|---:|---:|
| 100 | 12.669 | 10.039 | 1.26x | 891,072 | 350,720 | 60.6% |
| 400 | 107.398 | 40.721 | 2.64x | 9,289,296 | 1,358,816 | 85.4% |
| 1,000 | 744.114 | 82.789 | 8.99x | 51,766,560 | 3,137,712 | 93.9% |

Median peak RSS across the benchmark processes was 17,592 KiB on main and
11,608 KiB after the update. Run the same benchmark on either checkout:

```sh
scripts/compile_gate.sh crystal build scripts/go_path_calls_benchmark.cr \
  --release --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/go_path_calls_benchmark
./bin/go_path_calls_benchmark
```

## Final local validation

Code was fixed at `e68f8e769` in a separate worktree before the final build.
The follow-up report commit changes this document only.

- Full compact suite: 64,591 examples, zero errors or pending examples.
  Runner: 48,288/48,288. Components: 2,570/2,570. Core: 13,732/13,733
  on the first run. The unchanged Java DTO timing guard measured 481.552 ms
  against 459.604 ms. Its isolated group then passed all three examples in
  4.13 seconds, with no code or threshold changes.
- Go parser suite: 782 examples, zero failures, errors or pending examples.
  The focused round corpus has 93 examples; preserved main fails 69 and the
  update passes all 93.
- Go runtime reference: 4,198 expressions, 3,811 folded, 387 unread and
  zero differences among returned values.
- Actual Gin analyzer and final CLI: all nine new routes and every parameter
  set match the functional tester. The existing Crystal CLI fixture emits
  136 endpoints.
- Full format check and lint pass: 2,641 files inspected, zero lint failures.
- Author code review is complete. No existing functional expectations or
  timing thresholds were relaxed.

The full suite uses the repository's staged compiler and suite partitions
from `scripts/low_memory_specs.py`, with `NOIR_SPEC_JOBS=1`. Compiler-only GC
settings limited the initial heap to 256 MiB and used free-space divisors
64 for the app and 32 for suite groups. Test children kept the repository's
normal runtime settings. The supported standard entry points are
`just build-compact` and `NOIR_SPEC_JOBS=1 just test-compact`.

## Individual rounds

| Round | Independently checked behavior | Main | Updated |
|---|---|---|---|
| 01 | resolves a renamed fmt import | Pass | Pass |
| 02 | resolves a renamed strings import | Pass | Pass |
| 03 | resolves a renamed path import | Pass | Pass |
| 04 | rejects unrelated imports using a standard qualifier | Pass | Pass |
| 05 | rejects a package variable named fmt | Fail | Pass |
| 06 | rejects a package variable named strings | Fail | Pass |
| 07 | does not expose a blank imported package | Fail | Pass |
| 08 | does not expose the original name of a dot import | Fail | Pass |
| 09 | folds helpers from a dot imported strings package | Fail | Pass |
| 10 | folds Sprint from a dot imported fmt package | Fail | Pass |
| 11 | trims Go Unicode whitespace | Fail | Pass |
| 12 | trims a Unicode cutset | Fail | Pass |
| 13 | trims only the left cutset | Fail | Pass |
| 14 | trims only the right cutset | Fail | Pass |
| 15 | folds ASCII title case | Fail | Pass |
| 16 | repeats static segments | Fail | Pass |
| 17 | keeps zero repetitions empty | Fail | Pass |
| 18 | rejects negative repetition counts | Pass | Pass |
| 19 | bounds repetition allocations | Pass | Pass |
| 20 | does not allocate an empty repeated string | Fail | Pass |
| 21 | replaces every literal match | Fail | Pass |
| 22 | limits literal replacements | Fail | Pass |
| 23 | keeps zero replacement counts | Fail | Pass |
| 24 | treats negative replacement counts as unlimited | Fail | Pass |
| 25 | inserts empty matches at Unicode boundaries | Fail | Pass |
| 26 | bounds replacement growth | Pass | Pass |
| 27 | keeps replacements without a match | Fail | Pass |
| 28 | rejects a replacement with missing arguments | Pass | Pass |
| 29 | joins an empty string slice | Pass | Pass |
| 30 | recognizes a commented slice element type | Fail | Pass |
| 31 | reads a basename after trailing slashes | Fail | Pass |
| 32 | cleans a directory name | Fail | Pass |
| 33 | reads only the last extension | Fail | Pass |
| 34 | retains the root basename | Fail | Pass |
| 35 | treats a dotfile as an extension | Fail | Pass |
| 36 | escapes path segments using Go reserved characters | Fail | Pass |
| 37 | escapes query components including plus signs | Fail | Pass |
| 38 | formats integer versions | Fail | Pass |
| 39 | formats integers in an explicit base | Fail | Pass |
| 40 | keeps the full unsigned range | Fail | Pass |
| 41 | formats signed integer versions | Fail | Pass |
| 42 | unwraps a builtin string conversion | Fail | Pass |
| 43 | converts an integer code point to a string | Fail | Pass |
| 44 | converts a literal byte slice | Fail | Pass |
| 45 | rejects invalid numeric formatting bases | Pass | Pass |
| 46 | formats a segment without requiring a slash | Fail | Pass |
| 47 | keeps Sprint without arguments empty | Fail | Pass |
| 48 | prints mixed strings and integers | Fail | Pass |
| 49 | prints boolean segments | Fail | Pass |
| 50 | separates consecutive non-string Sprint arguments | Fail | Pass |
| 51 | formats a negative decimal | Fail | Pass |
| 52 | pads after the negative sign | Fail | Pass |
| 53 | quotes ASCII strings with Go escapes | Fail | Pass |
| 54 | hex encodes string bytes | Fail | Pass |
| 55 | hex encodes string bytes in uppercase | Fail | Pass |
| 56 | spaces hexadecimal byte pairs | Fail | Pass |
| 57 | left aligns format fields | Fail | Pass |
| 58 | includes a requested positive sign | Fail | Pass |
| 59 | includes a requested sign space | Fail | Pass |
| 60 | counts string precision in Unicode code points | Fail | Pass |
| 61 | pads integer precision with zeroes | Fail | Pass |
| 62 | keeps alternate hexadecimal prefixes | Fail | Pass |
| 63 | formats a Unicode code point | Fail | Pass |
| 64 | keeps an escaped percent without value slots | Pass | Pass |
| 65 | rejects unsupported format verbs | Pass | Pass |
| 66 | bounds concatenation before allocating the result | Pass | Pass |
| 67 | bounds seeded wrapper expansion | Fail | Pass |
| 68 | bounds Sprint before concatenating static arguments | Pass | Pass |
| 69 | bounds single-element joins | Fail | Pass |
| 70 | bounds path joins before cleaning | Pass | Pass |
| 71 | supports omitted slice bounds | Fail | Pass |
| 72 | uses byte offsets in Unicode slices | Fail | Pass |
| 73 | rejects negative string slice bounds | Pass | Pass |
| 74 | rejects string slices past the end | Pass | Pass |
| 75 | rejects reversed string slice bounds | Pass | Pass |
| 76 | rejects grouped package variables with library names | Fail | Pass |
| 77 | preserves parameter shadows of library imports | Pass | Pass |
| 78 | rejects a shadowed builtin string conversion | Pass | Pass |
| 79 | resolves forward dependencies inside commented string slices | Fail | Pass |
| 80 | keeps helper metadata allocations linear in route count | Fail | Pass |
| 81 | keeps string zero padding with precision | Fail | Pass |
| 82 | suppresses signs and prefixes for zero integer precision | Fail | Pass |
| 83 | pads base digits before adding alternate prefixes | Fail | Pass |
| 84 | uses general formatting flags for integers | Fail | Pass |
| 85 | combines octal O and alternate form | Fail | Pass |
| 86 | declines unsupported raw quoting flags | Pass | Pass |
| 87 | leaves unresolved non-path format messages out of routes | Pass | Pass |
| 88 | rejects local type aliases with library names | Fail | Pass |
| 89 | does not assume the origin of an unrelated dot imported helper | Fail | Pass |
| 90 | decodes escaped import paths | Fail | Pass |
| 91 | bounds constant wrapper templates | Fail | Pass |
| 92 | stops materializing rejected variadic arguments | Pass | Pass |
| 93 | avoids indexing locals for package-only string facts | Pass | Pass |
