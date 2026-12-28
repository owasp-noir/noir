# Effect request schemas and chain performance

The baseline for this pass is `b50d2f83c`. See [the earlier literal group measurements](typescript-effect-extraction.md) for the original shortcut.

## Behavior

- Effect 4.2.2 exports `effect/http-api`. Its endpoint constructors accept request options in the third argument. Read only query, headers and payload. Path parameters come from the URL. For methods with bodies, bare payload field maps are form encoded and structs default to JSON. The reader recognizes explicit form and multipart annotations on a schema pipe.
- In `@effect/platform` 0.97.2, calling a setter again replaces that schema. Keep URL parameters and payload distinct until the final prefix is known. Both can contribute query keys on methods without bodies.
- The literal reader accepts simple structs, named structs, bounded field wrappers, success schemas and literal metadata. Computed properties, unresolved references and unsupported links trigger a complete AST pass. Resolution remains local to each source file.
- A small field list uses bounded tuple comparisons. Larger lists still use a hash set. Both readers check field locations and existing path names after mounting.

## Benchmark

Use the same version of `scripts/benchmark_effect.cr` in both checkouts. These Linux measurements use Crystal 1.22.0 release builds.

```sh
scripts/compile_gate.sh crystal build scripts/benchmark_effect.cr --release --no-debug --link-flags=-Wl,--no-export-dynamic -o /tmp/effect-bench
/tmp/effect-bench 4000 5
/tmp/effect-bench 20000 3 shared
```

Each measurement is the median of process medians. The order alternated across nine fresh process pairs at 4,000 endpoints and five pairs at 20,000. Each extraction checks count, method, path, line and parameters after timing. GC bytes exclude native memory. Times cover generated route extraction only.

| Case | Routes | Wall ms before → after | CPU ms before → after | GC bytes before → after | Faster pairs |
|---|---:|---:|---:|---:|---:|
| parse | 4,000 | 83.63 → 72.16 | 84.63 → 72.46 | 432 → 336 | 8/9 |
| literal | 4,000 | 5.52 → 3.47 | 6.09 → 3.99 | 957,232 → 957,792 | 7/9 |
| templates | 4,000 | 4.80 → 3.06 | 4.86 → 3.09 | 1,086,736 → 1,086,432 | 9/9 |
| schemas | 4,000 | 225.34 → 6.92 | 228.36 → 7.75 | 5,462,448 → 2,496,720 | 9/9 |
| wrapped | 4,000 | 99.59 → 3.38 | 100.13 → 3.41 | 1,812,576 → 959,760 | 9/9 |
| shared | 4,000 | 270.56 → 7.04 | 274.66 → 7.40 | 7,510,256 → 2,498,784 | 9/9 |
| nested | 4,000 | 289.64 → 8.85 | 290.75 → 8.90 | 5,458,960 → 3,069,408 | 9/9 |
| general | 4,000 | 315.69 → 190.91 | 318.65 → 193.26 | 5,717,728 → 5,268,992 | 9/9 |
| shared | 20,000 | 1251.40 → 44.71 | 1273.47 → 44.89 | 37,756,592 → 12,551,296 | 5/5 |

The parse control builds and releases a native tree. The wrapped workload ends in a group annotation. Shared routes reference two named schemas and include a success declaration. The general workload uses computed field names so both versions require the AST. Median process peak RSS for the isolated 20,000-route shared workload went from 118,164 to 26,692 KiB including input generation and validation.

### Isolated AST control

The unchanged parse control also moved in the combined run. To check the general reader separately, run `/tmp/effect-bench 4000 5 general` in fresh processes at both revisions. With CPU affinity, use `taskset -c 2 /tmp/effect-bench 4000 7 general`.

| Process pairs | Baseline ms | Final ms | Wall change | GC byte change |
|---|---:|---:|---:|---:|
| 7 | 195.94 | 198.93 | +1.5% | −7.8% |
| 9 | 236.52 | 251.09 | +6.2% | −7.8% |
| 13 pinned to one core | 266.34 | 249.59 | −6.3% | −7.8% |

The general reader consistently used fewer managed bytes. Its timing varied in both directions, so the speedup claims apply only to groups accepted by the shortcut. Unsupported syntax near the end of a group can still cause a partial scan before AST extraction.

## Regression rounds

Each round ran one matching example from `spec/unit_test/miniparser/ts_effect_inputs_spec.cr` against both builds. The baseline failed 31 behavior checks and the allocation budget. Review also caught three intermediate regressions in rounds 43–45 involving unsupported HTTP methods and mutable schemas. These checks target known cases and do not estimate an error rate across repositories.

| Round | Example | Baseline | Final |
|---:|---|---|---|
| 1 | detects the stable HTTP API import with an alias | fail | pass |
| 2 | reads a namespace from the stable HTTP API root | fail | pass |
| 3 | ignores lookalike module names | pass | pass |
| 4 | reads inline query field maps | fail | pass |
| 5 | reads structured JSON payloads on an inline group member | fail | pass |
| 6 | marks bare payload maps as URL encoded forms | fail | pass |
| 7 | decodes quoted header names and ignores response declarations | fail | pass |
| 8 | does not count params as request body fields | fail | pass |
| 9 | uses the winning request schema after spreading options | fail | pass |
| 10 | supports shorthand option properties | fail | pass |
| 11 | resolves a computed option key and an aliased form | fail | pass |
| 12 | keeps an unknown dynamic request configuration empty | pass | pass |
| 13 | skips shadowed options inside a factory | pass | pass |
| 14 | reads static request alternatives without duplicating shared keys | fail | pass |
| 15 | reads the array form of Schema Union without its metadata | fail | pass |
| 16 | recognizes explicit form encoding on a piped struct | fail | pass |
| 17 | does not trust a foreign form annotation | fail | pass |
| 18 | supports multipart and JSON alternatives in the same payload | fail | pass |
| 19 | treats OPTIONS payloads as query input | fail | pass |
| 20 | merges GET payload and query without duplicating fields | fail | pass |
| 21 | keeps HEAD payloads out of the JSON body | fail | pass |
| 22 | accepts the curried make constructor in a group | fail | pass |
| 23 | reads a curried endpoint with a constant method and a payload setter | fail | pass |
| 24 | keeps tagged paths on a curried endpoint | fail | pass |
| 25 | does not invent arbitrary HTTP methods | pass | pass |
| 26 | replaces earlier headers on a named endpoint | fail | pass |
| 27 | overwrites only the payload on a GET with URL params | fail | pass |
| 28 | clears stale search fields when the last setter is dynamic | fail | pass |
| 29 | retains multi-line verb locations after imported shared schemas | pass | pass |
| 30 | shares one struct without leaking fields between methods | pass | pass |
| 31 | skips success fields when reading chained schemas | pass | pass |
| 32 | keeps only top-level keys on nested objects and arrays | pass | pass |
| 33 | deduplicates keys per final request location | pass | pass |
| 34 | replaces fields without changing the next use of a shared declaration | fail | pass |
| 35 | handles an empty schema in a final setter | fail | pass |
| 36 | filters path names after applying group prefixes | fail | pass |
| 37 | keeps metadata and prefixes independent across groups | pass | pass |
| 38 | restarts extraction for a late mount of a previous group | pass | pass |
| 39 | delegates uncommon schema syntax and comments | pass | pass |
| 40 | keeps a setter alias from being read as a setter | pass | pass |
| 41 | falls back safely on deeply nested field types | pass | pass |
| 42 | bounds the allocation cost of repeated header schemas | fail | pass |
| 43 | rejects CONNECT outside the Effect method set | pass | pass |
| 44 | does not use a stale mutable payload map | pass | pass |
| 45 | does not infer query fields from mutable configuration | pass | pass |
| 46 | retains schema classes with v4 request options | fail | pass |
| 47 | resolves an aliased multipart builder | fail | pass |
| 48 | does not confuse response-only success schemas with request options | pass | pass |
| 49 | drops an overridden query even when its earlier declaration is wider | fail | pass |
| 50 | keeps prefix filtering and request types equal across both readers | fail | pass |

For a separate differential check, a deterministic generator mixed setters, nested fields, method order, prefixes and annotations in 3,000 JS, TS and TSX files. A trailing comment forced the general reader on a second pass. Every ordered method, path, line and parameter tuple agreed. Two CLI scans covering 256 generated files across eight extensions returned the expected 1,536 endpoints and 1,696 parameters.
