# OWASP Noir - Attack Surface Detector

Crystal-based attack surface detector that identifies endpoints by static analysis of source code across multiple languages and frameworks.

**Reference these instructions first. Fallback to search or bash only when information here is outdated.**

## Build and Test

**NEVER CANCEL builds or tests. Always use appropriate timeouts.**

| Command | Alternative | Timeout |
|---------|-------------|---------|
| `ruto build` | `shards build` | 120s (~30s typical) |
| `ruto test` | `crystal spec` | 240s (~2 min typical) |
| `ruto check` | format check + lint | 60s |
| `ruto fix` | auto-format + fix lint | 60s |

The timeouts are for a warm compiler cache on a development machine. A cold build takes longer: on a 4-core, 16 GB Linux machine (GitHub Codespaces) the first `ruto build` took 135-198 s and the first spec build 245-337 s, so allow 600 s there.

On Linux the bare alternatives need `--link-flags=-Wl,--no-export-dynamic`, or the binary exits at start with `symbol lookup error`. The `ruto` tasks add it.

### Keep compiles cheap (parallel worktrees)

A compile is the expensive step, and it is memory-bound: the suite with YAML testers peaked at 10.6 GB RSS on macOS, compared with ~6 GB for `src/noir.cr`. Running the examples is cheap (~0.3GB).

- **Compile the spec binary once, then filter it.** Run `ruto spec-build` (or `ruto test`), then iterate with `./bin/noir_spec -e hono`, `--location spec/...:42` or `--tag functional`. The binary reads YAML testers at startup, so edits to their expectations take effect on the next run. Do not run `crystal spec <file>` per change: each invocation compiles `src/` and gets its own compiler cache.
- **Go through `ruto`.** Compilation tasks run under `scripts/compile_gate.sh`, which caps concurrent compiles across all worktrees (`NOIR_COMPILE_SLOTS`, default 1 on Linux below 30 GiB of RAM or cgroup v2 memory, otherwise 2, `0` disables). A bare `crystal build` bypasses the cap.
- **Lint with the built Ameba.** `ruto check` builds `bin/ameba` once per worktree. Don't add a rule-level `Excluded:` glob that walks `spec/functional_test/fixtures` in `.ameba.yml`: Ameba re-expands those per (rule, file), which once made a full lint take ~10 minutes. Fixtures are excluded at the top level instead.

### Run one thing, and read the result

Use `ruto` when it is installed; the Alternative column above is for when it is not. Either way, run the narrowest test that covers the change while working, and the whole suite once before opening a pull request. `.github/CONTRIBUTING.md` gives the same guidance to people.

`-e` matches example descriptions by substring. A filter that matches nothing prints `0 examples, 0 failures` and exits 0, which looks like a pass. Check the example count, not just the failures.

| What you changed | Command | Notes |
|---|---|---|
| A YAML functional tester or its fixture | `./bin/noir_spec -e "[fixtures/php/php/]"` | Runs that fixture's two count checks. No rebuild: YAML and fixtures are read at startup. |
| One endpoint of a fixture | `./bin/noir_spec -e "::/get.php"` | Endpoint checks are named `endpoint check [METHOD::/url]`, so filter on `::` plus the URL. The tester's file name (`php_spec`) matches nothing. |
| A unit spec | `./bin/noir_spec -e "PiiTagger"` | The `describe` text. |
| A tag rule (`src/tagger/rules/*.yml`) | `crystal run scripts/check_tag_rules.cr` | Seconds, no suite build. CI runs the same script. |
| A spec that requires only `spec` and the file under test (several under `spec/unit_test/utils/`) | `crystal spec spec/unit_test/utils/call_fold_spec.cr` | Compiles only that file, so the rule against `crystal spec <file>` below does not apply. |
| One tester without a built suite | `ruto test-func-one -- javascript/hono` | On Unix with Python 3, YAML testers share a runner. Handwritten testers and language groups (`ruto test-func-lang -- python`) cache the most recent selection. |

A functional tester names what is wrong: `MISSING PARAM [orderId] on [POST::/confirm.php] in tester: fixtures/php/php/`, `UNASSERTED PARAMS [coupon (form)] ...`, or a count mismatch (`counts` in the YAML must match the scan). After changing `src/`, rebuild with `ruto spec-build` before trusting any of these.

`bin/` is not tracked and `git pull` does not rebuild it. If `./bin/noir` predates your checkout, its scan output describes old code.

```bash
# Docker build (for CI or consistent environments)
docker run --rm -v $(pwd):/app -w /app crystallang/crystal:1.22.0-alpine sh -c "apk add --no-cache yaml-dev zstd-dev && shards install && shards build"

# Local install (Ubuntu/Debian)
curl -fsSL https://crystal-lang.org/install.sh | sudo bash
# Install Ruto for your architecture from https://ruto.hahwul.com/installation/
ruto --version
```

## Usage

```bash
./bin/noir -h                                             # Subcommands; `noir scan -h` lists every scan flag
./bin/noir list techs                                     # List all supported technologies
./bin/noir list taggers                                   # List available taggers
./bin/noir scan path/to/source                            # Basic analysis
./bin/noir scan . -f json --no-log                        # JSON only on stdout: {"endpoints": [...]}
./bin/noir scan . --include path                          # Add the source file behind each endpoint
./bin/noir scan . -T                                      # Run every tagger
./bin/noir scan . -P                                      # Passive security scan
./bin/noir scan . --probe-via http://127.0.0.1:8080       # Forward to proxy (Burp/ZAP)
./bin/noir scan . --ai-provider openai --ai-model <name>  # AI-powered analysis
```

The v0 form (`noir -b path`) is still routed to `scan`, but write the `scan` form in docs, tests and examples.

## Repository Structure

```
src/
├── analyzer/analyzers/     # Endpoint/parameter analyzers by language/framework
├── analyzer/engines/       # Shared per-language bases (see Analyzer Layering)
├── detector/detectors/     # Technology detection by language/framework
├── cli/                    # Subcommand router and commands (scan, list, config, …)
├── ext/                    # External C/C++ bindings (e.g., Tree-sitter integration)
├── output_builder/         # Output format generation (JSON, YAML, OAS, etc.)
├── models/                 # Base classes + data structures (includes minilexer/)
├── llm/                    # AI/LLM integration (general/, ollama/, acp/)
├── ai_context/             # AI review-context assembly
├── mobile/                 # Mobile deep-link linking (Android/iOS)
├── optimizer/              # Endpoint normalization/dedup and LLM optimizer
├── tagger/taggers/         # Endpoint tagging implementations
├── tagger/framework_taggers/ # Framework-specific auth taggers (by language)
├── deliver/                # Results delivery (proxy, elasticsearch)
├── minilexers/             # Custom lexers
├── miniparsers/            # Custom parsers
├── passive_scan/           # Passive security scanning
├── techs/catalog/          # Technology metadata, one YAML file per language
├── utils/                  # Utility functions
├── noir.cr                 # Main entry point
├── options.cr              # CLI options parser
├── config_initializer.cr   # Configuration initialization
├── completions.cr          # Shell completion generation
└── banner.cr               # Banner display

spec/
├── suite.cr                # Entry point: requires both suites into one binary
├── functional_test/
│   ├── fixtures/           # Sample code for testing (by language/framework)
│   └── testers/            # Functional test implementations
└── unit_test/              # Unit tests (mirrors src/ structure)
```

### Key Files
- `shard.yml` - Dependencies and project metadata
- `Rutofile` - Task definitions (`ruto --list` for all commands)
- `.ameba.yml` - Linting configuration
- `.github/workflows/ci.yml` - CI configuration
- `packaging/` - Distribution packaging: `docker/`, `aur/`, `nix/shards.nix`, `npm/` and the macOS tarball script. `snap/`, `flake.nix` and `action.yml` stay at the repository root because their tools only look there.

## Analyzer Layering

An analyzer is composed of three layers. Keep them separate — a framework adapter should not open files or re-implement parsing.

1. **Language Engine** — shared per-language base in `src/analyzer/engines/{lang}_engine.cr`. Owns file walking, concurrency, worker pool, file-content caching.
2. **Route Extractor** — shared per-language parser layer (`src/miniparsers/{lang}_route_extractor.cr`). Takes source content, yields route declarations (method, path, location). No file I/O, no framework-specific rules.
3. **Framework Adapter** — thin per-framework class (`src/analyzer/analyzers/{lang}/{framework}.cr`). Consumes routes from the extractor and applies framework-specific param mappings, filters, and special cases.

**Rule**: the framework adapter receives routes; it does not walk the filesystem or parse tokens itself.

`spec/unit_test/analyzer/layering_boundary_spec.cr` enforces the file-walking half of that rule: `Dir.glob` / `Dir.children` / `Dir.each_child` under `src/analyzer/analyzers/**` fails the suite. Get your file set from your language's engine (whichever walk helper it exposes — see **Engine walk vocabularies** below; they are not uniform) or from a detector-built index (`get_files_by_extension`, `CodeLocator#files_by_basename`) — walking a directory yourself bypasses subtree pruning, `--exclude-path`, the media filter and the content cache. The spec carries an allowlist of the adapters that still walk; it is a ratchet, so entries may be removed but never added. It also forbids shadowing `Analyzer#read_file_content` or hand-rolling its `content_for(path) || TextFile.read(path)` body.

**Scan file access**: Resolve source paths through `CodeLocator#source_path?`, `source_files_under`, or its directory, extension and basename indexes. Read them with `CodeLocator#read_source` (or `Analyzer#read_file_content`). For static URL enumeration, `static_files_under` can return media paths without reading their bytes. The analysis pipeline enforces registry membership even when the scan found zero files. `spec/unit_test/analyzer/scan_source_boundary_spec.cr` checks direct file reads and directory walks under `src/` against the existing call-site inventory.

**Reference implementation**: `src/analyzer/analyzers/javascript/hapi.cr` is the whole model. It inherits `JavascriptEngine`, gets its file set from `ordered_scan_files(get_files_by_extensions(...))` (worker pool, content cache, per-file error isolation, results in input order), and hands each file to `Noir::TreeSitterHapiExtractor.extract_routes`, doing nothing but map the result onto `Endpoint`s and `Param`s (plus the shared `RouterMountScanner` for mount prefixes). `src/analyzer/engines/file_scan_engine.cr` is the exemplary shared layer itself.

Counter-examples, so you don't copy the wrong half:

- `hono.cr` is right on L0 and **wrong on L2**. Only its `analyze` block delegates to the extractor; the rest is layers 2 and 3 fused — a regex line-walk fallback (`analyze_with_regex`), full inline route/param regex tables, and the HTTP verb list spelled twice in one file (`HTTP_METHODS` and the `app.all` expansion literal). The char-by-char `split_top_level_args` it used to carry now comes from `JavascriptEngine`; other adapters still have private copies (`grep -rn 'def \(self\.\)\?split_top_level_args' src/` lists them all — every hit outside `src/miniparsers/js_http_route_extractor.cr` and `src/analyzer/engines/javascript_engine.cr` is a framework adapter carrying its own). `app.on(...)` used to be a second regex walk there; it is now read by `JSParser` (`on_routes:`), so it takes mount prefixes and handlers like every other route.
- `javascript/adonisjs.cr` and `kotlin/http4k.cr` are right on L2 and **wrong on L0**: they extend `Analyzer` directly and re-walk `all_files()` themselves with a `File.exists?` guard that is redundant on detector-registered paths. They should ride their language engine the way `hapi.cr` now does.

**Current coverage**:
- Language engines (`src/analyzer/engines/`, **direct** subclass count in parentheses — re-derive any of them with `grep -rc "< {Engine}" src/`; transitive inheritors are deliberately *not* counted, so `Bandit < Plug < ElixirEngine` contributes only `Plug` to `ElixirEngine`'s count): `SpecificationEngine` (57), `JavascriptEngine` (36), `PythonEngine` (28), `PhpEngine` (22), `GoEngine` (20), `RustEngine` (11), `RubyEngine` (10), `CrystalEngine` (6), `ScalaEngine` (6), `CfmlEngine` (5), `SwiftEngine` (3), `PerlEngine` (3), `CEngine` (3), `ElixirEngine` (3), `TSContractEngine` (3). `TSContractEngine` is itself a `JavascriptEngine` subclass: the shared base of the contract-first TypeScript routers (ts-rest, oRPC, Effect HttpApi). `ServerlessFunctionSupport` is a mixin for the file-routed serverless adapters (Cloudflare Pages, Vercel, Netlify Functions). `java_engine.cr` and `kotlin_engine.cr` are **not** engines — nothing inherits from them. `KotlinEngine` only exposes a shared `self.test_path?`; `JavaEngine` is also a mixin the JVM adapters `include` for shared helpers (JAX-RS bean/sub-resource indexes, Spring/Micronaut/Quarkus config readers). `PlayRouteSupport` (`src/analyzer/engines/play_route_support.cr`) is the same kind of mixin for the Java and Scala Play routes-file parsers.
- `FileScanEngine` (`src/analyzer/engines/file_scan_engine.cr`) is the shared base *under* eight of those engines (C, Crystal, Elixir, Perl, Php, Rust, Scala, Swift). It owns the `analyze` + `parallel_file_scan` skeleton those engines used to each carry a copy of.
- `CliEndpointSupport` (`src/analyzer/engines/cli_endpoint_support.cr`) is a **mixin**, not a base: it holds the `fetch_endpoint` that all 21 `analyzers/{lang}/cli.cr` files carried an identical copy of. Those 21 have no common base below `Analyzer` — 17 extend `Analyzer` directly and Go/JavaScript/Python/Ruby extend their language engine — so shared CLI behaviour has to be `include`d. CLI analyzers that previously defined `cli_test_path?` now select their own `Noir::FileRole` conventions. Use `file_role(path, convention)` on an analyzer or framework tagger to match within the owning scan base. Detectors and parsers can pass their scan-base-relative path to `Noir::FileRole.classify`. The remaining predicate definitions are listed in `spec/unit_test/analyzer/file_role_predicates.txt`. Remove entries as gates migrate. Binary-name and evidence helpers still use language-specific constants.
- Languages with no engine — including CSharp, Java, Kotlin, Dart, Zig, C++, Clojure, Haskell, Lua and Groovy — extend the `Analyzer` base directly: their flows orchestrate multiple phases or carry self-contained extraction that doesn't share with other analyzers.
- Route extractors:
  - JavaScript/TypeScript: `js_route_extractor.cr`. Express, Fastify, Hono, Koa and Restify drive their routes through `JSRouteExtractor.extract_routes`; NestJS, Next.js, Nuxt, Fresh, Apollo, tRPC and TanStack Router pull only its helpers (`find_matching_paren`, `strip_js_comments`, `test_stub_only?`, …). AdonisJS, Elysia and Hapi do **not** get routes from it — they have their own AST extractors (see below); AdonisJS borrows just the `test_stub_only?` gate.
  - High-fidelity Tree-sitter-based extractors (`*_route_extractor_ts.cr` and `*_parameter_extractor_ts.cr`) utilising vendored libtree-sitter bindings. The Go and Kotlin ones are **directories** of part files behind an umbrella `require`, not single files:
    - Go: `go_route_extractor_ts.cr` + `go_route_extractor_ts/`
    - Java: `java_route_extractor_ts.cr`, `java_parameter_extractor_ts.cr` (used by Spring, JAX-RS, Micronaut, etc.)
    - Kotlin: `kotlin_route_extractor_ts.cr` + `kotlin_route_extractor_ts/`, `kotlin_ktor_route_extractor_ts.cr`, `kotlin_parameter_extractor_ts.cr` (used by Spring, Ktor, etc.)
    - Python: `python_route_extractor_ts.cr` (`Noir::TreeSitterPythonRouteExtractor`, used by aiohttp, Bottle, Flask, Quart, Robyn and Sanic — those six also require the line-level `python_route_extractor.cr` alongside it). FastAPI and Django use **neither** miniparser: both are self-contained `PythonEngine` subclasses that do their own decorator/URLconf walk.
    - Framework-specific AST extractors: `adonisjs_extractor_ts.cr`, `elysia_extractor_ts.cr`, `hapi_extractor_ts.cr`, `http4k_extractor_ts.cr`, `jaxrs_extractor_ts.cr`, `micronaut_extractor_ts.cr`, `jvm_lambda_dsl_extractor_ts.cr`
  - PHP: `php_block_parser.cr` (`Noir::PhpBlockParser`) reads the block tree off `Noir::PhpLexer`'s masked text: if/elseif/else, try/catch/finally, switch/case, match, loops, closures and arrow functions (with heads and `use` lists), class/trait/interface/enum members, `#[...]` attributes and array entries. `php_class_members.cr`, Laravel groups and middleware judging, and Symfony/Drupal route attributes consume it; extend it rather than counting braces in an adapter.
  - Traditional / Callee Extractors: Used as a fallback or framework-specific extraction across languages (e.g., `cpp_callee_extractor.cr`, `crystal_callee_extractor.cr`, `go_callee_extractor.cr`, `js_callee_extractor.cr`, `ruby_callee_extractor.cr`, etc.).

When adding a new framework in a language that already has an extractor, extend the extractor rather than re-parsing inline.

**Engine walk vocabularies** — there is no single walk API shared by all engines. `parallel_file_scan(&block)` is defined in exactly three files (`grep -rln "def parallel_file_scan" src/analyzer/engines/`): `file_scan_engine.cr`, `javascript_engine.cr` and `ruby_engine.cr`. Before writing an adapter, check which vocabulary *your* language's engine offers:

- **`FileScanEngine` shape** (`CEngine`, `ElixirEngine`, `CrystalEngine`, `PerlEngine`, `PhpEngine`, `RustEngine`, `ScalaEngine`, `SwiftEngine`): the engine supplies the candidate list via `scan_target_files` and an optional per-path veto via `scan_accepts?`; the adapter overrides `abstract def analyze_file(path) : Array(Endpoint)` and `FileScanEngine#analyze` drives the walk and concats the results. Adapters that need closure state, a pre-phase or post-processing (Amber/Kemal's public-dir pass) override `analyze` and call the inherited `parallel_file_scan` directly.
- **Own `parallel_file_scan`** (`JavascriptEngine`, `RubyEngine`): same helper name, but these engines define it themselves and have no `scan_target_files`. Adapters override `analyze` and call `parallel_file_scan` (or `ordered_scan_files` over `get_files_by_extensions(...)` to get per-file results back in input order), which is what lets Express run `scan_for_router_mounts` first and Hono run `process_js_static_dirs` after.
- **Language-specific iterators**: `PythonEngine` offers `python_source_files` / `each_python_source` / `parallel_python_sources`; `SpecificationEngine` offers `each_spec_file` / `each_spec_file_with_details`, driven by `CodeLocator` spec-path keys rather than a directory walk; `CfmlEngine` offers `cfml_components` / `cfml_pages`; `GoEngine` hands the adapter whole-package content via `read_package_file_contents` plus the `collect_*` helpers. None of these four define `parallel_file_scan` or `scan_target_files`.
- **No engine at all** (CSharp, Java, Kotlin, Dart, Zig, C++, Clojure, Haskell, Lua, Groovy): the adapter extends `Analyzer` and uses `scan_files(files, &block)` — the shared skeleton on the base that every one of the above ultimately funnels into.

## Adding New Components

**There are no registration lists to edit.** Analyzers, class-based detectors and output formats declare their names on the class. Declarative detectors register through their YAML rule files. Adding a name to a hand-maintained list used to be a second place to remember, where forgetting produced no error and no failing spec — just a component that never ran.

### Technology tiers

New catalog entries default to `extended` and are covered by fixtures. Every scoreboard run measures `core` technologies against real repositories at pinned commits. To promote a technology, set `tier: core` in its catalog entry and include its key in a pinned repository's `technologies` in `scripts/scoreboard/corpus.json`. Run `ruto docs-supported` to update the support pages.

### Analyzers
1. Create `src/analyzer/analyzers/{language}/{framework}.cr` — framework adapter only. Delegate parsing to the language's route extractor (see **Analyzer Layering** above).
2. Declare the tech inside the class: `analyzer_for "{language}_{framework}"`. This is the whole registration (`src/models/analyzer.cr`); `initialize_analyzers` reads it off `Analyzer.all_subclasses`. Omitting it is a compile error.
3. Add a YAML tester in `spec/functional_test/testers/{language}/{framework}_spec.yml`. Keep a `_spec.cr` tester for custom assertions, helpers, setup or multiple scans. Declare every param the fixture emits on each expected endpoint. `FunctionalTester` reports `UNASSERTED PARAMS` for an undeclared param. Entries in `spec/functional_test/unasserted_params_baseline.txt` may only be removed.
4. Add fixtures: `spec/functional_test/fixtures/{language}/{framework}/`
5. Add the analyzer’s technology key and metadata to `src/techs/catalog/{language}.yml`. The build reads files in filename order and preserves entry order within each file.

Each YAML file registers one `FunctionalTester`. Its `fixture` is relative to `spec/functional_test/`. Set the counts to check in `counts` (`techs`, `endpoints`, or both), and put scan option overrides in the optional `options` map. List expected endpoints in order, using `endpoints: []` for an empty list. The Pyramid callee tester demonstrates the format.

```yaml
fixture: fixtures/python/pyramid_callees/
counts: {techs: 1, endpoints: 1}
options:
  include_callee: true
endpoints:
  - url: "/users/{uid}"
    method: "GET"
    params:
      - {name: "uid", type: "path"}
    callees:
      - {name: "fetch_user", path: "./spec/functional_test/fixtures/python/pyramid_callees/db.py", line: 1}
```

The optional `protocol` defaults to `http`. Each param takes a name and type, plus an optional string `value` for an exact value check. Each callee takes a name and optional `path` and `line`. Callee paths are relative to the repository root.

### Detectors
Prefer a YAML rule for a detector expressed by a file gate, dependency helper, or content check. Add an entry to `src/detector/rules/{Language}.yml` with the technology key, file selector, match condition, and positive and negative examples. The file registers the detector and its examples serve as the unit spec. See `src/detector/rules/README.md` for the operators and `spec/unit_test/detector/rule_examples_spec.cr` for the runner. Add the same technology key and its metadata to `src/techs/catalog/{language}.yml`.

For detectors that register paths, parse structured files, or need procedural logic:

1. Create `src/detector/detectors/{language}/{framework}.cr`
2. Declare the tech and its file gate inside the class: `detector_for "go_hertz", extensions: %w[.go], path_segments: %w[go.mod]` (`src/models/detector.cr`). The gate keys are `extensions:`, `basenames:` and `path_segments:`; pass `idempotent: false` only if `detect` has side effects, such as registering paths in `CodeLocator`.
3. Add unit test: `spec/unit_test/detector/{language}/{framework}_spec.cr` — required; `spec/unit_test/techs/detector_coverage_spec.cr` fails without it
4. Add the detector’s technology key and metadata to `src/techs/catalog/{language}.yml`.

### Output Formats
1. Create `src/output_builder/{format}.cr` (no `_builder` suffix)
2. Annotate the class: `@[Noir::OutputFormat(name: "{format}", description: "…", order: 40)]`. `src/output_builder/formats.cr` derives the catalog, the `-f` help text and the render dispatch from the annotation — `src/options.cr` needs no edit.
3. Add unit test: `spec/unit_test/output_builder/{format}_spec.cr`

### Taggers
**Prefer a YAML rule** when the tagger is keyword matching on URL segments, param names/types/values, method or protocol: add `src/tagger/rules/{key}.yml` (format in `src/tagger/rules/README.md`). The file is the registration and its `examples` are its test (`spec/unit_test/tagger/rule_tagger_spec.cr`); there is no Crystal to write. Find the current built-in YAML rules in `src/tagger/rules/` and the full catalog with `noir list taggers`. The `login.yml`, `export.yml`, and `cron.yml` files show different ways to match endpoints. Write a class only when the rule vocabulary can't express it:

1. Create `src/tagger/taggers/{tagger_name}.cr`
2. Annotate the class: `@[Noir::TaggerFor(key: "{tagger_name}", name: "{Name} Tagger", desc: "…", order: 180)]`. This is the whole registration — `src/tagger/tagger.cr` derives the registry, the `-T` key, the `noir list taggers` entry and the run dispatch from the annotation. Unlike `analyzer_for`, omitting it is *not* a compile error; `spec/unit_test/techs/registry_integrity_spec.cr` fails and names the class.
3. `key` is also the tagger's runtime `name` — `Tagger#initialize` reads it back off the annotation, so do not assign `@name` yourself. `order` fixes the sequence plain taggers run in, which is user-visible: they run sequentially, `Endpoint#add_tag` appends, and nothing sorts tags before output. Values are spaced by 10, so append rather than renumber.
4. Add unit test: `spec/unit_test/tagger/{tagger_name}_spec.cr`

### Framework Taggers (Auth Taggers)
Framework taggers detect framework-specific patterns (e.g., auth decorators, middleware, guards) and tag endpoints accordingly. They extend `FrameworkTagger < Tagger` which provides file caching and `read_source_context()`.

1. Create `src/tagger/framework_taggers/{language}/{tagger_name}.cr`
   - Inherit from `FrameworkTagger`
   - Override `self.target_techs` to return matching technology strings (e.g., `["python_django"]`)
   - Override `perform(endpoints)` to check and tag endpoints
   - Use `read_file(path)` (cached) and `read_source_context(endpoint)` helpers
2. Annotate the class: `@[Noir::TaggerFor(key: "{tagger_name}", name: "{Framework} Auth Tagger", desc: "…", order: 270)]` — same annotation and same rules as plain taggers above. Framework taggers run sequentially after the plain ones, in `order`, so `order` also fixes the order their tags are appended.
3. Add unit test: `spec/unit_test/tagger/framework_taggers/{tagger_name}_spec.cr`
4. Add fixtures: `spec/functional_test/fixtures/{language}/{framework}_auth/`

Key design notes:
- `FrameworkTagger` inherits from `Tagger` — shares `@logger`, `@options`, `@name`, `perform()` interface
- `@file_cache` prevents redundant reads within a tagger run (pre-scan + per-endpoint checks)
- Framework taggers are dispatched only when endpoints matching their `target_techs` exist
- Scope tracking (Go groups, Ktor authenticate blocks, Express app.use) uses heuristic brace counting — not AST-level, so edge cases with braces in strings/comments may occur

**After any new component: run `ruto test` to validate.**

## Runtime route reference

`spec/runtime_reference/apps/*/src/` contains runnable applications. Only `src/` goes through the functional runner with default detection. Keep dump scripts, installed dependencies, route manifests, provenance and gap files outside that directory. The ordinary fixture corpus stays under `spec/functional_test/fixtures/`. With dependencies installed, start a reference server from its app directory with `npm start` (Express and Hono), `uvicorn --app-dir src app:app` (FastAPI) or `go run ./src/cmd/server` (Gin).

Run `ruto runtime-reference` with Docker and Python 3 to regenerate `routes.json` and `provenance.json`. Pass app names to regenerate only those apps. Image builds install pinned dependencies. Dumps run with networking disabled. Commit the two generated files together. A missing manifest makes that app's functional example pending. Never construct a manifest from source or from Noir's output.

Each `known-gaps.txt` line is a normalized `missed METHOD /path` or `extra METHOD /path`. Once established, entries may only be removed. Investigate new differences and delete entries flagged as stale. Run `./bin/noir_spec -e "runtime reference"` after refreshing the manifests.

The runtime comparison expands a manifest `ALL` or `ANY` into GET, HEAD, POST, PUT, PATCH, DELETE and OPTIONS. All seven must be reported. A manifest listing explicit verbs requires each listed verb, including Gin's CONNECT and TRACE. Rows with `resolution.registration = "unresolved"` provide no evidence of a served route and are excluded from this comparison. For Express, a flagless anchored regex literal compares with a Noir regex row after removing its delimiters and anchors and unescaping slash delimiters. An optional whole segment `{/:name}` compares as `/:name?`. FastAPI's `{name:path}` compares as `{*name}` so it stays distinct from a single-segment parameter.

## Before Committing

1. `ruto build` - Ensure compilation succeeds
2. `ruto test` - Ensure all tests pass
3. `ruto check` - Format check and lint (`ruto fix` applies what can be fixed automatically)
4. Verify basic functionality: `./bin/noir scan spec/functional_test/fixtures/crystal`

## Pull Requests and CI

- **Titles and commits** follow `type(scope): summary`, as in `fix(php): read JSON body keys from php://input`. Types in use: `fix`, `feat`, `refactor`, `test`, `perf`, `docs`, `ci`, `style`. Pull requests are usually squash-merged, so the title becomes the commit.
- **CI gates jobs on the changed paths** (`.github/workflows/ci.yml`, job `changes`). A job that shows as skipped did not apply to your change. `ci-ok` is the one check that summarises the rest.
- **A change set made only of `src/tagger/rules/*.yml`** takes a short path: `Tag rule examples` and one `tests` run. Adding any other file, a docs line included, puts the pull request back on the full path.
- **`typos` runs on every pull request** and reads real identifiers as misspellings, such as a cipher or field name one letter away from an English word. Add a genuine name to `[default.extend-words]` in `typos.toml` instead of renaming it.
- **`Generated docs are current` fails** when `src/techs/**` changed and the support pages were not regenerated. Run `ruto docs-supported` and commit the result.
- **Docs come in pairs.** Pages under `docs/content/` have an English `index.md` and a Korean `index.ko.md`; change both in the same pull request. `ruto docs-i18n-check` lists a page that has only one. CI does not run it.
- **Scratch files** go outside the repository or under `tmp/`, which is ignored. Do not commit `bin/` or `lib/`.

## Environment
- Crystal ~> 1.19 (CI: 1.21.0 and 1.22.0)
- Docker image: `crystallang/crystal:1.22.0-alpine`
- Dependencies: `libyaml-dev`, `libzstd-dev`, `zlib1g-dev`, `pkg-config`
