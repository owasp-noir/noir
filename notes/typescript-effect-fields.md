# Effect request fields

## Which name goes on the wire?

A field can have two names. In Effect 3, a struct may select `id` with `User.pick("id")` even though the request sends `user_id` after a `Schema.fromKey("user_id")` annotation. Effect 4 can use `Schema.encodeKeys` to assign external names. Selections and spread overrides operate on the declared names. The extractor reports the encoded names and keeps their request locations separate.

The reader follows immutable declarations within one file. It bounds traversal and caches complete shapes, copying them before a projection. It does not run project code. Dynamic keys, imported schema definitions and arbitrary transformation callbacks cannot in general be resolved.

## Runtime comparison

The evaluator checks every subset of four fields with pick and omit, with and without renaming, in both Effect versions. It executes only its own generated examples with locally installed dependencies. For each of the 128 endpoints it reads the encoded payload, headers and query schemas from the runtime. It checks the route set separately, including endpoints that take no fields.

A match requires the same HTTP method, URL, parameter name and location. A wrong name or location can cause both an extra and a missing entry. These generated cases deliberately exercise projections. They do not estimate the frequency of errors in real applications.

| Runtime | Expected | Correct before → after | Extra before → after | Missing before → after |
|---|---:|---:|---:|---:|
| Effect 3 | 384 | 192 → 384 | 384 → 0 | 192 → 0 |
| Effect 4 | 384 | 288 → 384 | 480 → 0 | 96 → 0 |

The two executable fixtures under `spec/functional_test/fixtures/typescript/effect_fields` cover seven additional endpoints. Their 21 fields include a form, tagged schemas and overrides. The previous CLI matched four fields, added 11 and missed 17. The new CLI matched all 21 without extras. The earlier route comparison also matched all 832 method/path pairs. CLI results use the previous build at `321d8b7a6` and a fresh compact build of this change. The TypeScript extractor was unchanged between that prior build and the branch base `8a2033950`.

To reproduce, build Noir and run these commands from the repository root with Node and Python installed. Pass `--noir` to compare a different binary. A mismatch exits nonzero.

```sh
work=$(mktemp -d)
npm install --prefix "$work/v3" --ignore-scripts @effect/platform@0.97.2 effect@3.22.6
npm install --prefix "$work/v4" --ignore-scripts effect@4.2.2
python3 scripts/evaluate_effect_fields.py --v3 "$work/v3" --v4 "$work/v4"
python3 scripts/evaluate_effect_routes.py --v3 "$work/v3" --v4 "$work/v4"
```

## Performance

The [release benchmark](typescript-effect-inputs.md) used the same original harness for the before and after runs. Both builds ran on the same pinned CPU. The table shows medians of process medians for nine alternating pairs at 4,000 routes with five iterations per process and five pairs at 20,000 routes with three iterations. The parser control only constructs the tree. The extraction workloads check the output outside each timed interval.

| Case | Routes | Wall ms before → after | CPU ms before → after | Managed bytes before → after | Faster pairs |
|---|---:|---:|---:|---:|---:|
| parse | 4,000 | 132.38 → 139.81 | 132.39 → 139.83 | 672 → 800 | 5/9 |
| literal | 4,000 | 6.87 → 6.46 | 6.88 → 6.47 | 958,960 → 958,080 | 5/9 |
| templates | 4,000 | 6.64 → 6.56 | 6.65 → 6.57 | 1,086,864 → 1,086,608 | 5/9 |
| schemas | 4,000 | 13.45 → 13.03 | 13.46 → 13.04 | 2,496,208 → 2,496,176 | 5/9 |
| wrapped | 4,000 | 6.45 → 5.13 | 6.46 → 5.14 | 959,504 → 957,872 | 5/9 |
| shared | 4,000 | 18.00 → 14.72 | 18.00 → 14.90 | 2,499,040 → 2,497,472 | 6/9 |
| nested | 4,000 | 22.90 → 22.00 | 22.91 → 22.01 | 3,069,104 → 3,068,864 | 6/9 |
| general | 4,000 | 471.24 → 490.74 | 471.23 → 490.73 | 5,272,080 → 5,400,832 | 7/9 |
| shared | 20,000 | 99.91 → 69.46 | 99.92 → 69.47 | 12,551,264 → 12,552,048 | 3/5 |

The general AST case allocated about 32 more bytes per route (+2.4%). Its wall median increased by 4.1% despite seven faster pairs. The parser control also varied, so timings alone do not establish a consistent speed change. Other extraction workloads changed by less than 0.2% in managed allocations.

The new `projected` scenario exercises a shared Effect 4 schema with `Struct.omit` and `Schema.encodeKeys`. It checks for exactly `title` and `item_id` in the query. Run the updated benchmark binary with `4000 5 projected`. Only the updated extractor returns the expected fields, so no baseline time is reported for this workload. Each row summarizes five processes with five iterations each.

| Routes | Wall ms | CPU ms | Managed bytes |
|---:|---:|---:|---:|
| 1,000 | 67.02 | 67.03 | 1,025,008 |
| 4,000 | 249.64 | 249.44 | 4,382,768 |

## Regression rounds

Each round ran one named example from `spec/unit_test/miniparser/ts_effect_fields_spec.cr` against the branch base and final code. Every filter matched one example. The baseline failed 43 of 60 checks. All 60 passed after review. Three tests that passed at baseline regressed during development. Rounds 40–42 restored the root namespace, CommonJS and legacy schema imports.

| Round | Example | Baseline | Final |
|---:|---|---|---|
| 1 | selects only the named struct fields | fail | pass |
| 2 | omits the named struct fields | fail | pass |
| 3 | applies piped pick to the schema on the left | fail | pass |
| 4 | applies piped omit before other annotations | fail | pass |
| 5 | resolves static projection keys and skips unknown picks | fail | pass |
| 6 | keeps a zero-key pick empty | fail | pass |
| 7 | reads a tuple spread in a selector | fail | pass |
| 8 | does not interpret lookalike pipe functions as selectors | pass | pass |
| 9 | expands struct fields into a larger request | fail | pass |
| 10 | resolves aliases of projected field maps | fail | pass |
| 11 | ignores unrelated objects with a fields property | pass | pass |
| 12 | combines both operands of Schema extend | fail | pass |
| 13 | combines a piped extension with a projection | fail | pass |
| 14 | appends the fields assigned by an Effect 4 pipeline | fail | pass |
| 15 | reads a property signature fromKey annotation | fail | pass |
| 16 | reads the data-first form of fromKey | fail | pass |
| 17 | resolves aliased property signatures and constant wire names | fail | pass |
| 18 | selects by the decoded key before reporting the encoded name | fail | pass |
| 19 | overwrites a renamed field when spreading a base shape | fail | pass |
| 20 | keeps a renamed field when the spread wins | fail | pass |
| 21 | does not leak a decoded name for a dynamic fromKey | fail | pass |
| 22 | ignores fromKey on a foreign module | pass | pass |
| 23 | preserves unmapped keys and ignores absent encodeKeys entries | fail | pass |
| 24 | uses the winning mapping and resolves computed property names | fail | pass |
| 25 | drops only a field whose external key is unknown | fail | pass |
| 26 | does not apply another module's encodeKeys | pass | pass |
| 27 | keeps the encoded side of a decode-only rename | pass | pass |
| 28 | includes the encoded discriminator of a tagged struct | fail | pass |
| 29 | reads a tagged class's second argument without its annotations | fail | pass |
| 30 | extracts only the payload and tag of a tagged request | fail | pass |
| 31 | combines tagged alternatives without duplicating the discriminator | fail | pass |
| 32 | does not report a foreign Struct constructor | fail | pass |
| 33 | ignores a type-only Schema import | fail | pass |
| 34 | rejects a shadowed schema module | fail | pass |
| 35 | supports a namespace import from effect Schema | fail | pass |
| 36 | keeps cached projections independent across locations | fail | pass |
| 37 | keeps wire names in the correct v4 request locations | fail | pass |
| 38 | does not leak nested properties into the request | pass | pass |
| 39 | bounds cyclic field spreads without losing siblings | pass | pass |
| 40 | preserves a schema from the root Effect namespace | pass | pass |
| 41 | keeps an immutable CommonJS namespace | pass | pass |
| 42 | keeps legacy standalone schema imports | pass | pass |
| 43 | does not expose endpoint constructors on the schema package | pass | pass |
| 44 | rejects foreign tagged classes | pass | pass |
| 45 | does not expand mutable aliases of field maps | pass | pass |
| 46 | preserves both encodings of a union with a shared decoded name | fail | pass |
| 47 | does not lose projected fields through a metadata pipeline | fail | pass |
| 48 | filters an Effect 4 field map with Struct pick | fail | pass |
| 49 | supports omit through an aliased Struct namespace | fail | pass |
| 50 | does not apply an untrusted mapFields selector | pass | pass |
| 51 | retains both the parent and child schema class fields | fail | pass |
| 52 | retains keys from a nested property signature pipeline | fail | pass |
| 53 | does not conflate aliases of different cached key maps | fail | pass |
| 54 | resolves a repeated spread graph within the schema visit limit | fail | pass |
| 55 | keeps all keys across sixteen derived structs | fail | pass |
| 56 | treats a raw fields property as form data | fail | pass |
| 57 | keeps a wrapped fields property as JSON | fail | pass |
| 58 | does not expand a spread schema as its fields | pass | pass |
| 59 | does not read an unrelated class factory from a plain record | pass | pass |
| 60 | does not trust type-only field mapping helpers | pass | pass |
