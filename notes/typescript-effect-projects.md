# Effect contract evaluation on open-source projects

## Scope and reference

The sample covers three MIT-licensed projects with self-contained contract modules. It includes a multi-file API, a single entry point and a mixture of an API and a standalone group. These are measurements of declared contracts. They say nothing about whether a handler is deployed or reachable. The same projects informed the fixes, so these results cannot estimate accuracy across all Effect applications.

| Project and revision | Contract scope | Effect |
|---|---|---|
| [JSON Resume](https://github.com/jsonresume/jsonresume.org/tree/8e98840335d3a51e40f15db43d7d4e5a5ddfda44/packages/api/src) | `JsonResumeApi`, all 30 groups | 4.0.6 |
| [Motel](https://github.com/kitlangton/motel/tree/31186212365f705ba539c4befbf34a9b9e4bbcfe/src) | `MotelHttpApi` | 4.0.0-beta.90 |
| [Effect Warehouse App](https://github.com/mattiamanzati/effect-warehouse-app/tree/19a544add22efa529df7aad2be3ec9b051ca2464/packages/domain/src) | `ProductApi` and the separately declared `UserApi` group | 3.17.4 with `@effect/platform` 0.90.0 |

[The reference reader](../scripts/evaluate_effect_projects.mjs) loads those contracts with their corresponding libraries and enumerates the runtime endpoint registry. It compares sets of exact (method, path) pairs and (method, path, field, location) tuples. It reads encoded top-level request properties and named path slots. Seven `Schema.Unknown` bodies have no enumerable keys. Responses, nested properties, multiplicity and optionality are outside this metric. A misplaced route counts as one extra and one missing route, and displaces every field on it.

## Results

| Project | Correct routes | Extra | Missing | Correct fields | Extra | Missing |
|---|---:|---:|---:|---:|---:|---:|
| JSON Resume | 0 → 110 | 110 → 0 | 110 → 0 | 0 → 177 | 159 → 0 | 177 → 0 |
| Motel | 24 → 24 | 0 | 0 | 96 → 96 | 0 | 0 |
| Effect Warehouse App | 6 → 6 | 0 | 0 | 12 → 12 | 0 | 0 |

The baseline CLI came from `59d4f5884`. Its TypeScript analyzer, detector rules and contract extractor were unchanged at the branch point `d9620e278`. The original analyzer found all 110 JSON Resume declarations but missed the parent `/api` mount. Correcting that prefix alone left 19 mismatches where a child root contributed an extra slash. After accounting for both path issues, 18 missing body fields remained across two imports, `EmailSettingsChange` and `JobPreferences`.

The project reader links direct named relative imports to exported groups and immutable `Schema.Struct` declarations. It works within the scanned file list, preserves each endpoint's definition site and applies only prefixes following its addition. Re-export chains, path aliases, dynamic builders, ambiguous file matches and transitive schema imports remain unresolved. Repeated mounts share a per-file budget of 10,000 additional route copies. The initial mount is uncapped by this budget.

## Cross-checks

* For each of the 30 groups in JSON Resume declaration order, keep only that group's `.add` in a temporary copy of `index.ts`. Leave all 52 source files in the scan. The selected group's entries must match the runtime registry exactly. Remove the leading `/api` from every other group's reference paths because those declarations are now standalone. The baseline missed every selected mount. After the fix all 30 runs matched both the selected and remaining contracts, including field locations.
* Automatic technology detection and `--only-techs ts_effect` gave the same 140 routes and 285 fields after the fix. The locations pointed into 25 endpoint files in JSON Resume, one in Motel and two in Warehouse.
* The [project specs](../spec/unit_test/miniparser/ts_effect_project_spec.cr) include 46 examples replayed individually against the original per-file extractor and the project reader. Of these, 24 changed from failing to passing and 22 stayed green. Four further examples cover deferred inputs and literal fallback. The three-file CLI fixture checks group order, an emitted JS import and request fields together.

## Reproduction

Build Noir first. Use Node 24 and a disposable directory with the three local Git repositories at the paths below. Review the pinned modules before running the reference reader, which executes their top-level code. Noir itself never executes them. The commands extract the selected files directly from Git objects, skip npm install scripts and run the reader with filesystem reads limited to the fixture directory. No application server is needed. The reader exits nonzero on a mismatch.

```bash
set -eu
noir="$PWD/bin/noir"
work=$(mktemp -d)
repos=/path/to/local/clones
for name in resume motel warehouse; do
  dir="$work/$name"
  mkdir -p "$dir/src"
  case "$name" in
    resume)
      repo=jsonresume.org
      rev=8e98840335d3a51e40f15db43d7d4e5a5ddfda44
      path=packages/api/src
      files=$(git -C "$repos/$repo" ls-tree --name-only "$rev:$path" | grep -E '\.ts$')
      deps=(effect@4.0.6) ;;
    motel)
      repo=motel
      rev=31186212365f705ba539c4befbf34a9b9e4bbcfe
      path=src
      files="httpApi.ts domain.ts"
      deps=(effect@4.0.0-beta.90) ;;
    warehouse)
      repo=effect-warehouse-app
      rev=19a544add22efa529df7aad2be3ec9b051ca2464
      path=packages/domain/src
      files="ProductApi.ts Product.ts User.ts"
      deps=(effect@3.17.4 @effect/platform@0.90.0) ;;
  esac
  for file in $files; do
    git -C "$repos/$repo" show "$rev:$path/$file" > "$dir/src/$file"
  done
  cp scripts/evaluate_effect_projects.mjs "$dir/"
  echo '{"type":"module"}' > "$dir/package.json"
  npm install --prefix "$dir" --ignore-scripts typescript@5.9.3 "${deps[@]}"
  "$noir" scan "$dir/src" --only-techs ts_effect -f json --no-log > "$dir/report.json"
  (cd "$dir" && env -i PATH="$PATH" node --permission --allow-fs-read="$dir" \
    evaluate_effect_projects.mjs "$name" < report.json)
done
```

## Project benchmark

[The release benchmark](../scripts/benchmark_effect_projects.cr) preloads the same contract sources, warms each project once and reports medians over nine extractions. It includes import resolution and request schema processing. It excludes file I/O, CLI startup, detection and output formatting. Managed allocation totals exclude native Tree-sitter memory. To compare with the original reader, copy the same script into the baseline worktree and add `-Dper_file` to its build command.

```bash
scripts/compile_gate.sh crystal build scripts/benchmark_effect_projects.cr --release \
  --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/benchmark_effect_projects
bin/benchmark_effect_projects "$work"/{resume,motel,warehouse}/src
```

Linux, Crystal 1.22.0, one pinned CPU, 15 paired runs alternating execution order. Each cell reports the median of the 15 process medians. Timings on a shared runner vary.

| Project | Wall ms before → after | CPU ms before → after | Managed bytes before → after |
|---|---:|---:|---:|
| JSON Resume | 16.30 → 19.08 | 16.30 → 19.08 | 752,624 → 1,030,144 |
| Motel | 3.23 → 3.14 | 3.23 → 3.13 | 97,168 → 105,408 |
| Effect Warehouse App | 0.73 → 0.78 | 0.73 → 0.77 | 44,352 → 48,544 |

The largest sample pays for linking 30 groups and resolving imported schemas. The reader collects mount metadata while extracting endpoints and parses schema providers only on direct request references. This removed a redundant full parse of every consumer from the first implementation. Small differences on the other two samples are within run-to-run variation.
