# JavaScript request field extraction

Base revision `a657b46eb`. The benchmark covers the five request field
extractors including endpoint creation, deduplication and tagging. The
functional fixture exercises the complete Express analyzer.

## Accuracy

The fixture `javascript/express_request_fields` specifies five routes and
13 distinct input fields. A field is identified by method, URL, parameter
type and name. The comparison uses the CLI from `caa1b7dc9` for the old
output. Its JavaScript sources match the base revision. The release
benchmark below was built directly against the base revision.

| Route | Expected fields | Extra before | Missing before | Extra after | Missing after |
| --- | ---: | ---: | ---: | ---: | ---: |
| GET /texts | 1 | 5 | 0 | 0 | 0 |
| GET /names | 2 | 4 | 2 | 0 | 0 |
| POST /bindings | 4 | 2 | 0 | 0 | 0 |
| GET /alias | 3 | 0 | 2 | 0 | 0 |
| GET /writes | 3 | 1 | 1 | 0 | 0 |

A separate comparison used the old and new CLIs on JavaScript and
TypeScript fixtures containing request access. Across 161
fixture directories, all 1,574 endpoints and 1,385 existing fields were
retained. The comparison used method, path and sorted field names,
types and tag names. The only additional field was the header read directly by
`ctx.headers.authorization` in `koa_advanced/advanced_patterns.js`.
The first comparison also exposed a missing Egg controller header.
The final comparison includes the fix and a dedicated regression test.

These are targeted regressions. The counts do not estimate precision or
recall on arbitrary projects. The scanner tracks simple local aliases in
source order. Branches, shadowing in nested functions and computed keys
can still require deeper analysis. The separate multipart and body flow
passes have their own coverage.

## Cost per handler

Copy `scripts/javascript_request_benchmark.cr` to the same path on the base
revision. Build and run on each revision from the repository root.

```sh
scripts/compile_gate.sh crystal build scripts/javascript_request_benchmark.cr \
  --release --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/js_request_bench
bin/js_request_bench 11
```

Crystal 1.22 on Linux. Each row shows the median of 11 batches after
20 warmup calls, with GC enabled. Time and the change in
`GC.stats.total_bytes` are divided by the batch size. Allocation measures
managed bytes per operation. Peak process memory and whole-project scan
times are outside this benchmark. The sorted names and parameter types
matched across revisions on all seven inputs.

| Handler | Before (µs) | After (µs) | Before (B) | After (B) |
| --- | ---: | ---: | ---: | ---: |
| No fields | 10.35 | 1.27 | 544 | 544 |
| One query field | 9.12 | 1.10 | 928 | 928 |
| Five request types | 21.85 | 4.96 | 2,032 | 2,064 |
| Signature and nested bindings | 641.17 | 7.54 | 5,955 | 5,279 |
| Local aliases | 281.93 | 3.76 | 3,040 | 1,856 |
| 100 object arguments | 257.23 | 12.22 | 82,956 | 929 |
| 200 object arguments | 830.47 | 23.92 | 292,841 | 929 |

The mixed case allocates 32 more bytes per handler (1.6%). The largest
allocation savings came from removing repeated prefix copies for object
arguments. Recognizing declarations once also removes the need to
compile a regular expression per alias and field category.

## Review and regression rounds

| Round | Case | Check or change |
| ---: | --- | --- |
| 1 | Baseline | Record exact sets for all five new Express routes. |
| 2 | Handler pipeline | Share a single pass across categories and preserve per-adapter category order. |
| 3 | Literal visibility | Ignore quoted examples, regex bodies and comments. |
| 4 | Template expressions | Keep executable reads inside interpolations. |
| 5 | Receiver boundaries | Reject suffixes and nested unrelated request objects. |
| 6 | Key boundaries | Retain dollar signs and reject container name prefixes. |
| 7 | Write targets | Drop assignments and deletes while retaining reads on the right. |
| 8 | Read and write | Keep logical assignment and equality tests. |
| 9 | Method calls | Ignore calls and optional calls on ordinary field containers. |
| 10 | Bracket keys | Accept static templates and skip dynamic interpolation or concatenation. |
| 11 | Symbolic keys | Check unresolved flags for cookie and header variables. |
| 12 | Nested patterns | Keep outer keys and skip rest bindings. |
| 13 | Defaults | Preserve commas in calls, strings and nested arrays. |
| 14 | Alias sources | Reject aliases of individual properties and nested destructuring of a subfield. |
| 15 | Alias lifetime | Start at declarations, follow simple copies and stop at reassignment. |
| 16 | Handler signatures | Distinguish a first argument pattern from response object literals. |
| 17 | Named functions | Fix invalidation of a renamed alias with a default. |
| 18 | Koa | Keep request reads and reject response body aliases. |
| 19 | Hono | Distinguish whole readers, single keys and parsed forms. |
| 20 | Oak | Fix partial matching of getAll and check presence and JSON reads. |
| 21 | Incomplete input | Keep later reads after an unfinished pattern. |
| 22 | UTF-8 and spread | Preserve whole non-ASCII names and spread operands. |
| 23 | TypeScript | Check an exported typed handler and typed local binding. |
| 24 | Cross-field defaults | Keep the field read from a default expression. |
| 25 | Allocation review | Replace per-dot regex matches and defer the result array until the first read. |
| 26 | Scaling | Compare 100 and 200 unrelated object arguments for field and allocation stability. |
| 27 | Egg controllers | Restore this.ctx after comparing route-level output across fixtures. |
| 28 | Lambda | Preserve destructured query fields first in the serverless extractor. |
