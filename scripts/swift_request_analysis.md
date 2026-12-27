# Swift request and command analysis

Work began at `ae160221b` and incorporated `51908003e` before building and testing. The commits group 42 rounds by component.

## Behavior and limits

Immutable request and container aliases resolve at their initializer, with lexical shadowing and a 32-iteration lookup limit. Mutable copies are excluded. Each framework scan can reuse a named handler's extracted fields and callees within one file. Endpoints still receive independent parameters and path details.

The Swift command extractor follows statically declared subcommands and typed option groups within a source file. It guards against cycles and ambiguous type names. Dynamic names fall back to a normalized type name. A static subcommand list can prove that a sibling is unregistered. Dynamic registration and cross-file command trees remain limitations.

## Regression comparison

Run the same four updated Swift precision fixtures with the CLI from the prior Swift change and the current build. The previous binary has the same Swift sources as `ae160221b`. Use `noir scan spec/functional_test/fixtures/swift/<name>_precision --strict --no-log -f json` and compare with each corresponding YAML tester. Count a route by method and URL and a field by method, URL, field name and type. A field assigned to the wrong command counts at both its actual and its expected location.

| Fixture | Expected routes or commands | Expected fields | Extra routes or commands | Missing routes or commands | Extra fields | Missing fields |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Vapor | 14 | 13 | 1 → 0 | 1 → 0 | 1 → 0 | 4 → 0 |
| Hummingbird | 8 | 11 | 0 → 0 | 0 → 0 | 0 → 0 | 2 → 0 |
| Kitura | 6 | 9 | 0 → 0 | 0 → 0 | 0 → 0 | 2 → 0 |
| CLI | 3 | 8 | 3 → 0 | 1 → 0 | 8 → 0 | 5 → 0 |
| Total | 31 | 41 | 4 → 0 | 2 → 0 | 9 → 0 | 13 → 0 |

These fixtures target known failures and do not estimate accuracy across arbitrary repositories.

## Extraction benchmark

Copy `scripts/swift_extraction_benchmark.cr` into the baseline checkout. On both revisions, build with Crystal 1.22.0 on Linux using `--release --no-debug --link-flags=-Wl,--no-export-dynamic`. Alternate process order for 11 pairs. Each process runs seven trials on each workload. The table reports medians across 77 observations per revision and workload. Input sizes and output counts matched.

| Workload | Time (ms) | Time reduction | Allocated bytes | Allocation reduction |
| --- | ---: | ---: | ---: | ---: |
| direct | 7.001 → 1.821 | 74.0% | 1,999,872 → 623,120 | 68.8% |
| typed | 9.765 → 6.986 | 28.5% | 2,695,856 → 1,455,312 | 46.0% |
| arguments | 6.862 → 6.381 | 7.0% | 2,284,864 → 1,697,792 | 25.7% |
| properties | 9.296 → 4.369 | 53.0% | 3,348,544 → 1,100,848 | 67.1% |

The direct and typed cases extract 800 fields from a supplied handler body. They exclude lexical alias resolution. The other cases index 800 calls and split their arguments, or index 800 property wrappers. GNU time (`-f %M`) measured median whole-process peak RSS of 6,248 → 4,920 KiB, including setup and all four workloads. These figures do not measure a complete project scan.

## Validation

- Focused checks passed at 156 examples after round 8, 162 after round 14, 171 after round 23 and 184 after round 36.
- Review reproduced three command ownership issues before correcting them. The final focused run passed 190 examples.
- The CLI build and smoke scan succeeded with 136 Crystal endpoints. All 16 Swift YAML fixtures matched 114 expected routes or commands, fields and declared callees. Formatting and lint passed across 2,454 files.
- The full local run covered 58,380 examples. All 44,144 functional examples passed. One of 14,236 unit examples exceeded a time limit on the first run. The unchanged JavaScript Fastify test took 6.68 s against a 5 s limit and passed in isolation on the same binary. No thresholds changed.

## Round log

| Round | Change |
| ---: | --- |
| 1 | Bypass general splitting for single arguments |
| 2 | Slice ASCII arguments without temporary character arrays |
| 3 | Avoid duplicate trimming and label scans on positional values |
| 4 | Reuse indexed wrapper spans and Unicode offsets |
| 5 | Share aligned code slices with field extraction |
| 6 | Read single static request keys without splitting argument lists |
| 7 | Avoid regular expression work on compact request members |
| 8 | Reuse immutable reference metadata across consumers |
| 9 | Resolve immutable request aliases at the assignment site |
| 10 | Preserve member paths across request container aliases |
| 11 | Read fields through local subscript containers |
| 12 | Normalize multiline and commented reference chains |
| 13 | Bound alias traversal and verify handler-local shadowing |
| 14 | Support explicitly typed immutable request copies |
| 15 | Preserve explicit router types on references to external values |
| 16 | Exclude write-only request subscripts while retaining comparisons |
| 17 | Distinguish named Vapor content fields from full decodes |
| 18 | Read single-key coding path arrays conservatively |
| 19 | Capture Vapor header presence checks |
| 20 | Map Vapor authorization reads to their HTTP header |
| 21 | Recognize conditional and CORS request header constants |
| 22 | Extract multi-verb handler details once per registration |
| 23 | Cache named handler fields and callees per file and framework |
| 24 | Read detector-registered CLI sources without a filesystem probe |
| 25 | Exclude SwiftPM dependencies from CLI discovery |
| 26 | Bind module-qualified wrappers across comments |
| 27 | Discover exact command declarations without a fixed header window |
| 28 | Restrict command configuration to the owning configuration property |
| 29 | Decode static command names and normalize fallback names |
| 30 | Choose the command root from explicit registration relationships |
| 31 | Traverse declared subcommands with cycle and ambiguity guards |
| 32 | Bind wrappers to command owners and inspect only the name argument |
| 33 | Select long or short ArgumentParser names by declared spelling |
| 34 | Resolve getenv reads against their lexical command and module |
| 35 | Decode multiline ProcessInfo keys from aligned syntax spans |
| 36 | Replace line splitting with command-aware argument index reads |
| 37 | Retain standalone argument reads inside main types |
| 38 | Prefer explicit main declarations over nearby command types |
| 39 | Follow typed option groups from their including command |
| 40 | Guard cyclic option groups and avoid unused type maps |
| 41 | Reject qualified container suffixes after optional chaining |
| 42 | Exercise aliases, shadowed routers and typed fields in strict CLI scans |
