# Effect group and schema re-exports

## Runtime checks

Two additional MIT-licensed contract packages exercise different module layouts. The [runtime evaluator](../scripts/evaluate_effect_projects.mjs) uses the same exact method, path, encoded request key and location criteria as the [previous three projects](typescript-effect-projects.md). This checks the selected declarations, including named path parameters. Middleware, nested properties, handlers and deployed services are outside the comparison.

| Contract | Previously missed | Routes (TP / FP / FN) | Fields (TP / FP / FN) |
|---|---|---|---|
| [TeamWarp](https://github.com/TeamWarp/effect-api-example/tree/22ecb09427c05a2467a44929cb0491edde3edf65/packages/api/src/definition) | Namespace members via two star exports, three fields from a pagination factory | 0 / 3 / 3 → 3 / 0 / 0 | 0 / 2 / 5 → 5 / 0 / 0 |
| [Effect Worker](https://github.com/backpine/effect-worker-mono/tree/71cd2a70d3695f479c7c5d851f45fc22b2d76fa4/packages/contracts/src/api) | Named group re-exports, two fields from a workspace schema | 0 / 4 / 4 → 4 / 0 / 0 | 0 / 1 / 3 → 3 / 0 / 0 |

The baseline is the TypeScript analyzer at `7f0291467`. Missing parent prefixes displaced all seven routes and their associated fields. Five fields remained missing after correcting the paths alone. The original three projects retained all 140 routes and 285 fields. The five projects were used to develop these changes, so the totals do not estimate accuracy on other repositories.

## Resolution limits

Only paths in the scan can supply exports. An explicit value takes precedence over a star. Conflicting stars, type-only entries, unresolved branches and cycles do not authorize a mount. Each lookup stops after 16 module edges or 256 visits. Workspace resolution requires a scoped `workspace:` dependency, a unique sibling package, a root import entry and a matching source/output mapping in `tsconfig.build.json`. The factory reader recognizes a directly returned `Schema.Struct` object from a constant arrow function spread via `.fields`. Dynamic returns and arbitrary package aliases are unsupported.

## Reproduction

Use Node 24, a built Noir binary and local clones of both repositories. Review the contract sources before using the reference reader. It imports the pinned TypeScript modules in a disposable directory, with workspace names mapped to their local source entries. The analyzer only reads source. The reference reader exits nonzero on a mismatch.

```bash
set -euo pipefail
work=$(mktemp -d)
repos=/path/to/local/clones
for name in warp worker; do
  dir="$work/$name"
  mkdir -p "$dir/src"
  if [ "$name" = warp ]; then
    git -C "$repos/effect-api-example" archive 22ecb09427c05a2467a44929cb0491edde3edf65 \
      packages/api/src/definition packages/shared/src/index.ts | tar -x -C "$dir/src"
    deps=(effect@3.19.13 @effect/platform@0.94.0)
  else
    git -C "$repos/effect-worker-mono" archive 71cd2a70d3695f479c7c5d851f45fc22b2d76fa4 \
      package.json packages/contracts/package.json packages/contracts/src/api \
      packages/domain/src packages/domain/package.json packages/domain/tsconfig.build.json \
      packages/domain/tsconfig.json | tar -x -C "$dir/src"
    deps=(effect@4.1.5)
  fi
  echo '{"type":"module"}' > "$dir/package.json"
  npm install --prefix "$dir" --ignore-scripts typescript@5.9.3 "${deps[@]}"
  cp scripts/evaluate_effect_projects.mjs "$dir/"
  ./bin/noir scan "$dir/src" --only-techs ts_effect -f json --no-log > "$dir/report.json"
  (cd "$dir" && env -i PATH="$PATH" node --permission --allow-fs-read="$dir" \
    evaluate_effect_projects.mjs "$name" < report.json)
done
```

## Independent regression checks

* Replayed all 36 [module examples](../spec/unit_test/miniparser/ts_effect_exports_spec.cr) individually. The baseline missed 14. All 36 passed after the change. Review caught a false mount when a local function hid a star export and a missed named factory import.
* In 30 additional runs, selected one JSON Resume group at a time in declaration order. In odd rounds, forwarded it through a renamed named export and imported the alias under the original name. In even rounds, used a star export and a namespace member. Kept every other group unchanged. Compared the full set of 110 routes and 177 fields against the original runtime registry each time. All 30 runs missed the selected group before the change and matched the complete registry afterwards. These are controlled variations, separate from the unmodified project totals.

## Cost

The [benchmark](../scripts/benchmark_effect_projects.cr) now reads nested contract directories and includes package and build metadata. Use the [previous build instructions](typescript-effect-projects.md#project-benchmark) with the five source directories. For the baseline at `7f0291467`, copy the same harness and omit the third argument to `EffectProject.new`, which supplies the new lazy source reader. Both runs include project extraction. No per-file flag was used.

These are medians of 15 alternating pairs of release processes on one pinned CPU after the test suite exited. Each process took the median of nine timed extractions after warmup. The benchmark excludes source file reads, CLI work and native allocations.

| Project | Wall ms before → after | Managed bytes before → after |
|---|---:|---:|
| JSON Resume | 33.79 → 34.07 | 1,030,176 → 1,001,760 |
| Motel | 5.12 → 5.11 | 106,304 → 106,496 |
| Effect Warehouse App | 1.23 → 1.19 | 49,984 → 48,624 |
| TeamWarp | 0.97 → 2.30 | 41,792 → 82,592 |
| Effect Worker | 0.79 → 1.56 | 43,552 → 103,008 |

Both new samples cost more in every pair as the analyzer now traverses the group exports and schema providers. The three existing samples have mixed timings on this shared machine. Restricting the parent API walk to sources with an `HttpApi` token reduced managed allocations on JSON Resume in all 15 pairs.
