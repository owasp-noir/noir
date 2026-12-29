# Changelog

All notable changes to [Noir](https://github.com/owasp-noir/noir) will be documented in this file.

## Unreleased

### Security Hardening

- Noir now skips malformed XML files, lists them in `errors`, and continues scanning with XML recovery disabled. With `--strict`, these skips trigger exit code 2. Thanks to Prem Thangaraj ([@mrpremt](https://github.com/mrpremt)) for reporting the slowdown and testing multiple libxml2 versions.

## v1.6.0

Noir v1.6.0 adds endpoint access requirements, typed requests, and discovery of MCP capabilities and message consumers.

### Security

- Built-in ACP agents now launch from private directories to prevent the scanned repository from influencing package resolution. ([GHSA-cx55-m3g7-hjh8](https://github.com/owasp-noir/noir/security/advisories/GHSA-cx55-m3g7-hjh8))
- `--diff-ref` now reads Git objects directly to build the comparison snapshot without running repository-configured commands. ([GHSA-7w4p-q52q-q22f](https://github.com/owasp-noir/noir/security/advisories/GHSA-7w4p-q52q-q22f))
- On Windows, Noir keeps directory junctions within the scan root to prevent passive scan reports from exposing source from outside it. ([GHSA-gvqj-2xmf-q2c4](https://github.com/owasp-noir/noir/security/advisories/GHSA-gvqj-2xmf-q2c4))
- Noir checks AI-reported routes against source evidence and limits probes of AI-only endpoints to the configured target origin. ([GHSA-44w3-8xc2-vjv9](https://github.com/owasp-noir/noir/security/advisories/GHSA-44w3-8xc2-vjv9))
- Direct and proxied probes and status-code checks now match the scheme, host, and port configured by `--url`. Passive scan reports fully mask extracts that contain secrets. ([#4295](https://github.com/owasp-noir/noir/pull/4295))

### Added

- See which roles, permissions, and scopes an endpoint requires with `-f access-matrix`. Filter with `query --requires` or `--reachable-by`, and fail CI when a change widens access with `--fail-on access-widened` (#3815-#3817, #4240).
- Discover MCP tools, resources, and prompts, plus message consumers for Kafka, AMQP, SQS, NATS, Pub/Sub, Celery, Sidekiq, and BullMQ. Noir also finds HTTP routes in FastMCP and Connexion (#3543, #4048, #4116, #4242).
- Preserve request types, required fields, and enums from supported frameworks and OpenAPI definitions in reports, exports, and generated requests (#4186, #4244, #4265).
- Filter routes by evidence from code, specs, gateways, or traffic, check gateway coverage, and run queries against Git diffs with `--fail-on-match` for CI (#3569, #3573, #3592, #3683).
- See candidate links from outbound HTTP calls to routes in other projects in `trace`, structured reports, and Mermaid service graphs (#3637).
- Load custom YAML tagging rules with `--tagger-rules` and use new built-in tags for logins, payments, PII, exports, and more. The GitHub Action also exposes scan scope and custom tagging rules (#3537, #4099).

### Changed

- JSON reports show whether OpenAPI documents were available for comparison. The accuracy scoreboard tracks route, parameter, and guard agreement on pinned repositories, and the runtime suite checks registered routes in 10 frameworks (#3752, #3753, #3803, #3806, #4239).
- Updated AI context limits for OpenAI, Anthropic, Gemini, and Grok models, plus EXAONE, KANANA, and WON-Reasoning (#3892, #3984, #3989, #3993, #4045, #4051-#4054).

### Performance

- Reduced route discovery and parsing overhead in Express, FastAPI, Go, TypeScript, and other analyzers, and reused request model indexes in ASP.NET Core and Kotlin (#4218, #4227, #4229, #4234, #4248, #4292).

### Fixed

- Recovered missed routes, inputs, and guards across Django, Express, Laravel, Rails, Spring, and ASP.NET, and improved gateway matching in `query` and `trace` and source locations in `reach` (#3753, #4067-#4082, #4286, #4287).
- Preserved more imported request fields and spec references, added Dart Frog handler line numbers, and improved GitHub Action handling of workflow inputs and outputs (#4275, #4282, #4288, #4292).

### OWASP Korea Day 2026

The November 28 hands-on workshop and its follow-up work led to **77 merged PRs** by December 8. Congratulations to everyone who made their first open-source contribution, and thank you to all contributors and the OWASP Seoul Chapter. [Workshop recap](https://owasp-noir.github.io/noir/blog/owasp-korea-day-2026/)

## v1.5.0

Noir v1.5.0 adds query verbs for agents, native Windows and npm installs, and 69 new technologies. TypeScript and Ruby are now parsed with tree-sitter, and auth-guard accuracy was reworked against 36 real applications.

### Added
- **Query verbs**: `noir trace` matches a request to its route, `noir reach FILE[:LINE]` lists the routes that reach a file, and `noir query` filters by guard, sink, param, path or handler. They read a saved report (`--from`) or scan live. Ships with the noir agent skill and `just agent-bench` (#3136, #3138, #3182).
- **Windows**: native build, static `.exe` release, and Windows CI (#2829-#2840).
- **npm**: `@owasp-noir/noir` package (#2244, #3210).
- **AI**: native Anthropic provider, Gemini preset, `--ai-stream`, `--ai-key-file`, `--ai-temperature`, an `ai_context` JSON Schema, and explicit provider errors (#3019, #3022, #3026).
- **69 new technologies**, including:
  - JS/TS: React Router v7, SolidStart, Qwik City, Bun and Deno `serve`, Egg.js, Midway, Encore, Expo Router, HonoX, Convex, Moleculer, Medusa, Wasp, n8n
  - JS/TS contract and decorator routers: ts-rest, oRPC, Effect HttpApi, tsoa, routing-controllers, Ts.ED, inversify
  - Serverless: Cloudflare Pages, Vercel, Netlify and Firebase functions
  - Python: Odoo, Frappe, FastHTML, AWS Chalice, Lambda Powertools, Graphene and Strawberry
  - PHP: Laravel Livewire, Folio, API Platform, Nextcloud
  - .NET: Razor Pages and Blazor, WCF, Wolverine, ABP, HotChocolate, VB.NET MVC
  - JVM: Spring Data REST, Vaadin, Apache Camel, Finatra
  - Others: Revel, Leptos, Dioxus, ntex, Absinthe, Salesforce Apex, and C servers (Mongoose, CivetWeb, libmicrohttpd)
  - Specs: Apache Thrift, API gateways (Ocelot, YARP, Spring Cloud Gateway, KrakenD, Tyk, Apigee, HAProxy), and Hurl, Hoppscotch and Thunder Client collections

### Changed
- TypeScript, TSX and Ruby use their own tree-sitter grammars. NestJS-family decorators, file-routed handlers, Fastify, Feathers, tRPC, LoopBack, and Rails callbacks and callees now read the AST (#3457-#3463, #3468).
- New shared parsers: a C# declaration parser, a PHP block parser, and a Swift lexer; every Scala analyzer now uses the Scala lexer (#3464-#3467).

### Performance
- Large repositories scan faster. GitLab went from 13s to 4.3s, vikunja from 15.6s to 2.0s and qdrant from 4.2s to 1.8s. n8n peak memory went from 669MB to 410MB (#3124-#3134, #3413, #3439, #3447).

### Fixed
- Auth guards were checked against 36 OSS applications across Rails, Django, FastAPI, Flask, Laravel, Spring, ASP.NET, NestJS, Express, Next.js, Go and Rust. The work found missed guards, removed false ones, and marks guards a setting can open (#3373-#3456).
- Recovered route surfaces that were mostly missing, for example meilisearch, zammad, n8n, sonarr, readthedocs, taiga and flaskbb (#3404-#3456).
- Bug hunts fixed more than 300 verified defects across analyzers, output, CLI and AI, including a Windows sandbox escape through `File.realpath` (#2837, #2936-#2965, #3025, #3070, #3102-#3108).

## v1.4.0

Noir v1.4.0 adds a PR attack-surface diff mode for CI, and makes scans faster and deterministic.

### Added
- **Diff mode**: `--diff-ref` diffs the attack surface against a git revision, reports what changed on each endpoint, flags lost auth (`auth_removed`), and renders markdown/SARIF diff reports. `--fail-on` exits 3 on matching findings, and the GitHub Action exposes `diff_ref`/`fail_on` (#2775-#2778).
- Merged endpoints keep every contributing technology (`details.technologies`) (#2700).
- Express routes registered through a forwarding helper, and the field form of the gRPC `google.api.http` annotation (#2708, #2706).
- File upload params emit multipart (curl/httpie, PowerShell, OAS2/OAS3), and xml params emit `application/xml` bodies (OAS, Postman) (#2734-#2737, #2739).

### Performance
- Directory listing, file reads, passive-scan rules, and Go route parses run on worker threads, with results kept in walk order. Default scans ~1.4x, full scans ~1.75x faster (#2757-#2773).

### Fixed
- Cross-file analyzer state and passive-scan findings are merged in a stable order, so results no longer vary run to run (#2770, #2765).
- `TextFile.read` returns valid UTF-8 for every input (#2760).
- Analyzer accuracy: route line numbers, a dynamic root urlconf hiding other Django urlconfs, Flask-AppBuilder route bases, Lapis methods, gitea's chi routes, ASP.NET Core MVC controller discovery, and Python param names (#2698, #2704, #2707, #2705, #2701, #2744, #2695).
- Four detectors no longer fire on other libraries' markers, and Directus ignores test snapshots (#2697, #2703).
- File-hook analyzers report a technology and honour `--only-techs` (#2702).
- Params dedupe by canonical type, hostless spec/file URLs are rejected, and OAS/Postman path placeholders keep hyphens (#2751, #2750, #2748, #2733, #2742).

### Changed
- The spec suite compiles once and runs in parallel (#2699).
- Documentation and README hero refresh with the new Hak mascot set (#2693, #2694, #2752-#2756).

## v1.3.1

Noir v1.3.1 is a bug-fix release. It adds source line numbers to several analyzers, recovers whole route surfaces that detection or size limits were dropping, and fixes a class of scan-wide bugs where one application's endpoints overwrote another's.

### Added
- Route declaration lines for Rails `config/routes.rb`, OpenAPI/Swagger operations, Symfony (`#[Route]` and `routes.yaml`), Vert.x, and Spring reactive `RouterFunction` routes (#2686).
- Split OpenAPI/Swagger documents: `paths` entries that `$ref` another local file are now resolved, with containment, cycle, and network restrictions (#2673).
- The plain report now shows the protocol (`kafka`, `mqtt`, `amqp`, …) and an `[internal]` badge, matching the structured formats (#2683).

### Fixed
- macOS release tarballs are re-signed ad hoc after `install_name_tool` rewrites their dylib load paths. The bundled OpenSSL dylibs were left with a stale signature, and Apple Silicon SIGKILLs any process that maps one, so `noir-v1.3.0-osx-arm64.tar.gz` could not run at all on Apple Silicon (`zsh: killed noir`, exit 137). Packaging now verifies every signature and runs the extracted tarball before publishing it (#2691).
- Recovered route surfaces that were missing entirely: DRF-only Django projects (detection plus three urlconf resolution defects; NetBox 987 → 1150 endpoints), Rails apps scanned without a Gemfile, the `minio/mux` gorilla fork (MinIO's whole S3 data plane), and OpenAPI documents over 10MB, which now get their own 64MB budget (#2672, #2676, #2681, #2671).
- Fixed scan-wide endpoint tables that let one application overwrite another's routes under a shared scan base: Express, NestJS `setGlobalPrefix`, Nitro, C# `HttpListener`, and the Fastify/Hono/Koa/Oak auxiliary passes (#2684, #2685, #2678, #2689).
- JS verb calls now require a handler argument to count as a route, removing HTTP *client* calls in test trees (NodeBB 361 → 121 `js_express` endpoints, all 240 removals verified false positives) (#2688).
- Third-party and stdlib logging no longer lands in the middle of `-f json` / `-f sarif` / `-f yaml` output (#2687, #2677).
- Seven passive-scan defects: base64 padding read as an empty assignment, multi-document rule files silently truncated, duplicate rule ids double-reporting, uncompilable and empty patterns, and `--passive-scan-path` still downloading the bundled ruleset (#2677).
- CLI surface: global flags typed before the verb, broken pipes (`noir list techs | head`), the POSIX `--` marker, an unreadable `--config-file`, and a blank base path (#2679).
- Scope and filter flags: `--exclude-techs` matching by substring (`go_httprouter` also dropped `go_http`), unstripped comma-separated tech lists, empty tech values silently scanning everything, and `--exclude-path` globs validated by parsing rather than probing. `--exclude-path` now also applies to the AI agent's filesystem tools (#2680).
- Output fidelity: escape sequences from scanned source are neutralized before reaching the terminal, `-f toml` escapes every control character, and the plain report no longer drops form params, path param values, or a callee's file (#2683, #2682).
- `--probe` fills typed path placeholders (`<int:pk>`, `{sha:[a-f0-9]{7,64}}`, `{file_path:path}`, `{*slug}`), and a route `?` is no longer baked in as the query delimiter (#2681, #2689).
- Ktor placeholder and param-name extraction, fetch-mock recognized as a test stub, guarded prefixes with a trailing slash (`app.use('/admin/', …)`), and skipped paths reported in a stable order (#2681, #2667, #2690).

### Changed
- The Nix flake builds a release binary through `buildCrystalPackage` instead of overriding its phases, and `just nix-check` keeps `shards.nix` in sync with `shard.lock` (#2675).
- CI gates each job on the files it validates; worst-case Docker leg 58 min → ~8 min (#2665).
- Documentation CLI screenshots are generated from real runs with `just docs-capture` (#2664).

## v1.3.0

Noir v1.3.0 adds first-class support for the HTTP QUERY method (RFC 10008), 11 new framework analyzers, and scan-integrity reporting, on top of a large internal consolidation and bug sweep.

### Added
- **HTTP QUERY method (RFC 10008)**: end-to-end support from the core endpoint model through detection in ~24 frameworks (Express, Fastify, Hono, Node `http`/`https`, NestJS, Flask, aiohttp, Rails, Laravel, Phoenix/Plug, Echo, Fiber, Go `net/http`, axum, Ktor, http4k, Micronaut, Vert.x, JAX-RS/Quarkus/Dropwizard, ASP.NET Core, Kemal), plus OAS3 serialization and HTML report rendering.
- New framework analyzers: Oak (Deno), Feathers.js, Sails.js, LoopBack 4, CherryPy, Masonite, Padrino, Phalcon, Helidon, ServiceStack, and Kratos.
- Scan-integrity reporting: failed analyzers and skipped files are now reported instead of silently dropped, with `--strict` to exit non-zero when any occur.
- Recovered iOS deep-link routes that config-only scanning missed.

### Changed
- Consolidated 44 duplicated top-level splitters into a shared `Noir::TopLevelSplit`, derived the analyzer/detector/tagger/format/tech registries from their classes, and split the largest monolithic extractors by concern.

### Performance
- Detector and tagger sweeps now run one PCRE2 pass per marker instead of N substring walks, read through the content cache, and split each file into lines once.
- Go files are parsed once for their declaration tables; JS/TS route pre-filters collapse into precompiled unions; already-valid UTF-8 files skip the iconv decode; failed parses are memoized so N analyzers don't each pay the timeout.

### Fixed
- Multi-agent bug sweep across analyzer, detector, scan, output, and CLI layers: a single line of source (fat literals, unterminated strings, column-0 comments, escaped quotes) no longer erases a file's routes; scans no longer hang or lose coverage silently; OpenAPI documents are valid and stop dropping parameters; unprotected routes are no longer tagged authenticated.
- Security fixes: ACP tool-permission auto-approval, AI agent symlink escape from the scan base, `--probe-header` secret leakage to cross-host targets, and world-readable AI cache.
- Deliver/probe fixes for proxy bypass, credential forwarding, and missing timeouts.
- Bounded AST walk depth and parse time so one file can't kill a scan.

## v1.2.1

Noir v1.2.1 is a bug-fix release addressing determinism and cross-framework accuracy regressions introduced in v1.2.0's performance sweep.

### Fixed
- Fixed the shared JS route extractor (Express, Fastify, Koa, Hono, Restify) cross-tagging routes from sibling frameworks in multi-framework projects.
- Fixed non-deterministic technology attribution for deduped endpoints with no code path (e.g. static/public-dir serving) by adding technology as a final sort tiebreaker.
- Resolved Spring `application.properties` placeholders (`${...}`) in `@RequestMapping` paths.
- Reverted the detector content-channel buffer capacity from 64 back to 16 — re-measurement showed no throughput gain, only a doubled worst-case memory ceiling.

## v1.2.0

Noir v1.2.0 broadens attack-surface coverage beyond web frameworks — CLI applications, built-in HTTP servers, schema-generated platforms, and enterprise legacy stacks — and lands a codebase-wide performance sweep across every supported language.

### Added
- **CLI application endpoints**: detect command-line attack surface (argv, flags, environment variables) as endpoints across 17 languages and 40+ CLI libraries (Cobra, Click, clap, Commander, Thor, picocli, Spectre.Console, and more).
- **Built-in web server analyzers**: stdlib HTTP servers for Go (`net/http`), Python (`http.server`), Node (`node:http`), Java (`com.sun.net.httpserver`), C# (`HttpListener`), Ruby (WEBrick), Crystal (`HTTP::Server`), Dart (`dart:io`), and Zig (`std.http.Server`).
- **Schema-generated API analyzers**: Strapi, Directus, Payload CMS, Supabase/PostgREST, Hasura, and Appwrite — platforms that derive their HTTP surface from schema files rather than source-level routes, with attribute definitions expanded into params.
- **Enterprise legacy stacks**: CFML/ColdFusion, Classic ASP, and ASP.NET WebForms, plus the CFML frameworks Taffy, ColdBox, Wheels, and FW/1.
- **BEAM languages**: Erlang (Cowboy, Elli) and Gleam (Wisp).
- New PHP CMS/platform analyzers: WordPress (REST API, admin-ajax, admin-post), Drupal (`*.routing.yml`), and Magento (Web API + MVC controller routes).
- New framework analyzers: Django Ninja (Python) and Plumber (R).
- **Terraform / OpenTofu analyzer**: AWS API Gateway v1/v2 routes from `.tf` HCL and `.tf.json`, resolved module-wide.
- Realtime/event endpoint detection for SignalR, Socket.IO, Phoenix Channels, and Action Cable.
- New specification analyzers: OpenRPC service descriptions, and `.http` / `.rest` request files (VS Code REST Client, JetBrains HTTP Client).
- Machine-readable output for `noir list` and documented `noir cache purge`.
- Added Claude Sonnet 5, Grok 4.5, and GPT-5.6 to the AI provider token map.

### Changed
- Redesigned the HTML report (`-f html`) as a dark-tech theme with semantic method/severity colors, path grouping, table view, and copy URL/curl actions.
- Rebuilt the documentation site around the project's own film-noir artwork.

### Performance
- Codebase-wide analyzer and detector sweep across all 24 language groups: eliminated O(n²) non-ASCII character scans, collapsed chained `includes?` gates into precompiled `Regex.union`, memoized interpolated regexes, and routed file reads through the content cache. Large wins on real projects (e.g. F#/Giraffe 31.7s → 1.1s, Servant 101s → 4ms).
- Guarded specification detectors before YAML/JSON parsing and memoized `applicable?` by extension/basename.
- Memoized tree-sitter extraction results and consolidated multi-pass pre-scans into single-parse surfaces.

### Fixed
- Fixed a wide class of byte-vs-char offset bugs on non-ASCII sources, plus allocation-free line counting.
- Robustness and correctness fixes across the `noir config`, `rules`, `cache`, `list`, and completion subcommands.
- Fidelity and render fixes for the Mermaid mindmap output format.
- Made endpoint ordering deterministic across machines and ran the log spinner as a fiber instead of a bare thread.
- macOS release binaries now ship as portable `.tar.gz` archives with bundled OpenSSL, instead of a bare executable linked against Homebrew `openssl@1.1` that failed to launch on clean machines.
- GitHub Action entrypoint CI coverage, robust image-tag resolution, and injection-safe examples.
- Improved Java, Go, Python, Ruby, Kotlin, Rust (Axum), and tRPC v9 route accuracy.

## v1.1.0

Noir v1.1.0 is a large coverage and accuracy release. It introduces mobile deep-link analysis, Zig support, and a broad set of new framework, tagger, and specification analyzers, alongside a codebase-wide accuracy sweep and significant performance work.

### Added
- **Mobile analyzer**: Android (manifest) and iOS (Info.plist/entitlements) deep-link entry points, linked to handler code with callees, input params, and AI context. Includes universal links (assetlinks.json / AASA), Jetpack Navigation graphs, exported components (explicit-intent surfaces), and ContentProviders (`content://` IPC).
- **Zig support**: Jetzig, Zap, httpz, and Tokamak framework analyzers.
- New framework analyzers:
  - C++: oat++, cpp-httplib
  - Go: go-restful
  - Lua: lor (OpenResty)
  - Dart: GetServer, Alfred, Angel3
  - PHP: Mautic, Laminas, ThinkPHP
  - Perl: Catalyst, Dancer2
  - Clojure: Pedestal
  - Java: Apache Wicket, Apache Struts 2
  - C#: ASP.NET Core Minimal API
- New specification analyzers: Kamal (`deploy.yml`), Apache httpd, nginx, and Kubernetes Ingress.
- OAS2/OAS3 security-scheme parameter extraction (API key, OAuth2, and HTTP auth schemes emitted as endpoint parameters).
- New endpoint taggers: `pii`, `admin`, `payment`, `webhook`, `crypto`, `debug`, `api_docs`, and `account_recovery`.
- New framework security taggers for Rails, Spring, Go, and Rust (CSRF, CORS, rate-limit, security-headers, and more).
- `-f adb` and `-f simctl` output formats to launch Android and iOS mobile entry points directly.
- Structural miniparsers for PHP (`PhpLexer`), C# (`CSharpLexer`), and Scala (`ScalaLexer`) to cut false positives/negatives in code/string-aware scanning.
- Added `claude-opus-4-8`, `claude-fable-5`, `claude-mythos-5`, and `grok-build-0.1` to the AI provider token map.

### Changed
- Redesigned the HTML report (`-f html`) as a self-contained monochrome theme with light/dark toggle, collapsible cards, and search/method/severity filters.
- Refactored the AI-context augmentor monolith into focused modules.

### Performance
- Eliminated PCRE2/interpolated-regex recompilation across Python, JS/TS, JVM, Scala, C++, Ruby, Go, Elixir, and security-tagger analyzers, yielding large speedups on big projects (e.g. Elixir/Blockscout 32s → 1.7s).
- Improved monorepo multi-base-path scanning (path-boundary scoping and cache-first reads).
- Reduced per-file work in the PHP, Kotlin/Spring, and Python analyzers.
- Removed quadratic (O(n²)) scans in the GraphQL SDL detector and type-definition extractor.

### Analyzer Accuracy
- Codebase-wide FP/FN, parameter, and callee accuracy sweep validated against real OSS applications across nearly every supported language: Java/Kotlin (Spring, Armeria, Play, Spark, JSP, Struts), JavaScript/TypeScript (Express, Hono, NestJS, Next.js, Koa, tRPC, TanStack Router, SvelteKit, Remix, and more), Python (Flask, FastAPI, Django, Tornado, Pyramid, Starlette, Sanic, Litestar), Ruby (Rails, Sinatra, Grape, Hanami, Roda), PHP (Laravel, CakePHP, Symfony, Laminas), Go (Gin, Echo, Chi, mux, GoFrame, go-zero, PocketBase), Rust (Actix, Axum, Warp, Salvo, Poem, Rocket, Loco, RWF, Gotham, Tide), Swift (Vapor, Hummingbird, Kitura), Scala (Play, Akka, http4s, tapir, ZIO HTTP, Scalatra), Dart, Crystal, Clojure, Lua, Perl, Haskell, F#, C++, and C#.
- Standardized prefix composition (nested groups, scopes, mounts, and cross-file/cross-function route registration) across many frameworks.
- Improved tagger precision/recall, including `oauth`, `webhook`, `account_recovery`, `api_docs`, and `debug`.
- Improved specification-format coverage and precision across OAS/Swagger, GraphQL SDL (operation documents and `.gql`), RAML (`uses:` libraries, non-API fragment skipping, optional/pattern params, annotated `baseUri`), WSDL (`wsdl:import` split definitions, RPC scalar message parts), gRPC (cross-import and fully-qualified request messages, `additional_bindings` and custom-verb HTTP transcoding), and Postman/Insomnia (auth schemes and raw-string bodies).

### Fixed
- Hardened source scanning against a crash and several O(n²) DoS hangs on large or adversarial inputs.
- Fixed a wide class of byte-vs-char index bugs causing crashes, callee corruption, and wrong line numbers across the Rust, Java, Python, PHP, Go, C++, Dart, Clojure, Haskell, and Ruby analyzers.
- Fixed header truncation, `.http` rewrite, fiber leak, config probe coercion, OpenRouter limit, and TOML/diff/Postman output edge cases.
- Reduced passive-scan secret false positives — suppressed matches on variable names merely referenced in comments, prose, or dependency lists; env-helper reads (`env('X')`, `process.env`); CI and shell interpolation; empty values; and documentation placeholders (`your-access-key`, `<token>`).
- Hardened specification parsing against silently dropped documents — recover OAS specs that libyaml rejects over stray tabs, ignore commented-out gRPC declarations, and require a real `service` block in the gRPC detector to cut false-positive detections.

## v1.0.0

Noir v1.0.0 introduces a stable 1.x release line across all analyzers, taggers, and passive-scan features. The CLI transitions to a verb-centric command structure (`scan`, `list`, `cache`, `config`, `rules`, `completion`, `version`, `help`) while preserving complete backward compatibility with v0 flags and syntax (e.g., `noir -b ./app`). For details, see the [CLI commands reference](docs/content/usage/cli_commands/_index.md).

### Added
- Verb-based CLI structure:
  - `noir scan PATHS...` — Run endpoint scanning with positional paths.
  - `noir list techs|taggers|formats` — List built-in catalogs.
  - `noir cache info|clear|purge` — Manage on-disk LLM response cache.
  - `noir config show|edit|init|path` — Manage user-level YAML configuration.
  - `noir rules list|update|path` — Manage passive-scan rules.
  - `noir completion <shell>` — Generate shell completion script (Zsh, Bash, Fish, Elvish).
  - `noir version [--verbose]` — Show version and build details.
  - `noir help [command]` — Show command-specific help documentation.
- `--pvalue TYPE=VAL` (repeatable) flag to specify parameter values by type (`any`, `header`, `cookie`, `query`, `form`, `json`, `path`).
- `--include LIST` flag for comma-separated enrichment toggles (`path`, `techs`, `callee`).
- `--ai-context[=LIST]` flag to filter emitted AI-context categories (`guards`, `sinks`, `validators`, `signals`, `callee`).
- `--no-color` flag (and `NO_COLOR` env var) support across all subcommands.
- Elvish shell completion support.
- JSON output fields `callees` (1-hop call graph) and `ai_context` (per-endpoint AI context when enabled).
- Bundled `noir-passive-rules` snapshot in the Docker image at `/opt/noir/passive_rules/` for offline `-P` scanning out-of-the-box.

### Changed
- Bare-flag invocations are automatically routed to the `scan` subcommand, maintaining full compatibility with v0 scripts.
- Legacy flags are silently rewritten to their v1 equivalents (e.g., `--list-techs` → `noir list techs`, `--build-info` → `noir version --verbose`).
- Shell completions are now fully aware of subcommands and scan-specific flags.
- Default scanning concurrency now scales dynamically based on CPU core count (`System.cpu_count.clamp(4, 32)`).
- GitHub Action migrated to `composite` action using pre-built Docker images, significantly reducing execution startup time.
- Docker image is now fully self-contained, folding in the standalone GitHub Action Dockerfile and adding bundled passive rules.
- `noir rules update` now emits feedback messages when rules are already up to date.
- Refreshed AI provider metadata for newer models like `gemini-3.5-flash` with warnings for unknown models.
- Updated documentation across all guides to emphasize the new v1 command structure.
- Reorganized delivery and integration flags into **PROBE** (e.g., `--probe`, `--probe-via`) and **EXPORT** (e.g., `--export-es`, `--export-opensearch`, `--export-webhook`) families, preserving old v0 names as aliases.
- Supported custom webhook payload exports via `--export-webhook URL` and OpenSearch exports via `--export-opensearch URL`.
- Internal configuration keys aligned with v1 CLI surface, with automatic migration of legacy YAML config keys.

### Fixed
- Fixed Elasticsearch delivery (`--send-es`) sending empty POST bodies due to Crest body handling issues.
- Fixed false-positive log entries in passive scan AND-branch rules when whole-file gate passed but no line matched.
- Silenced noisy "Detected" logs in passive scan OR-branch rules by logging once per rule/file combination.
- Optimized passive scan regex matching by caching compilation failures instead of retrying regex compilation per line.
- Fixed passive scan rules with empty pattern arrays matching every file.
- Fixed header parsing logic (`--with-headers`) truncation on multi-colon values.
- Fixed various bugs across Deliver, OutputBuilder, Tagger, Passive Scan, and ConfigInitializer layers.
- Improved `noir cache clear` feedback to report the count of deletion failures.
- Made `LLM::Cache.store` writes atomic via a temp file swap to prevent cache corruption.
- Restructured `LLM::Cache` commands to filter strictly on `.json` files.
- Allowed leading/trailing whitespace in `NOIR_CACHE_DISABLE` env var.

### Analyzer Accuracy
- **String Interpolation in Route Paths**: Standardized path normalization across Python, Ruby, PHP, Crystal, Elixir, and Kotlin/Ktor to properly parse interpolated variables as `{name}` placeholders rather than leaking syntax or dropping segments.
- **`Any` / `All` Verb Fan-out**: Method-agnostic endpoints (e.g., Gin `r.Any`, Express `app.all`, Echo `e.Any`, Fiber `app.All`) are now expanded into seven canonical HTTP methods (GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS) to improve compatibility with downstream tooling.
- **False-Positive Prevention**: Avoided extracting routes from code comments and string literals in Ruby (Sinatra, Hanami) and PHP (Laravel) analyzers.
- **ASP.NET Multi-line Attribute Stitching**: Supported multi-line ASP.NET routing attributes by joining split lines before applying route patterns.
- **Monorepos Rails `public/*.html` Discovery**: Updated public directory resolution to locate static assets in Rails monorepos.

### Removed
- Removed deprecated `--ollama URL` and `--ollama-model NAME` flags (use `--ai-provider ollama` instead).
- Removed standalone `github-action/Dockerfile` (now unified in the repo-root `Dockerfile`).

### Compatibility
- Legacy `--include-*` and `--set-pvalue*` flags remain fully supported as silent aliases in v1.x.
- Executing `noir` with no arguments now displays the top-level CLI overview instead of raising an error.
- Endpoint JSON output is backward-compatible with v0 and contains only additive fields (`callees`, `ai_context`).
- Maintained existing Docker image tagging conventions and environmental variables (`NOIR_HOME`, `NOIR_AI_KEY`, `NO_COLOR`, etc.) as well as the config paths under `~/.config/noir/` (passive_rules, cache/ai, config.yaml).

## v0.30.0

### Added
- Tree-sitter foundation: vendored grammars for Java, Kotlin, JavaScript, and Python
- Tree-sitter Query API for declarative detectors
- ImportGraph module: unified Java/Kotlin cross-file resolution, relative-import support, Python half
- 30+ new framework analyzers:
  - Java/Kotlin: JAX-RS, Quarkus, Dropwizard, Micronaut, Javalin, Spark Java, http4k, Kotlin Gateway
  - Node.js/JS/TS: Next.js, Hapi, Astro, SvelteKit, Remix, Fresh, Elysia, AdonisJS
  - Python: Bottle, Falcon, Starlette, aiohttp, Pyramid, Litestar
  - Ruby: Roda, Grape
  - PHP: Slim, Yii2, CodeIgniter
  - Go: Iris, Hertz
  - Rust: Poem
  - C++: Crow, Drogon
  - Dart: Dart Frog
- MCP endpoint tagger
- `--exclude-path` flag to filter files by glob
- Crystal 1.20 support
- RPM, DEB, APK, and AUR package release workflows
- Shared engine base classes for PHP, Ruby, Rust, Elixir, Swift, Crystal, Scala, JavaScript, Python, and Go analyzers
- Analyzer architecture documentation

### Changed
- Migrated Spring, Armeria, Ktor, and Flask analyzers to tree-sitter; retired legacy Java/Kotlin miniparser/minilexer
- Migrated Python and Go route extraction to tree-sitter
- Switched builder to official `crystallang/crystal` (Alpine) image
- Consolidated duplicate `Endpoint` initializers
- AI provider docs and Ollama model token map updates (gemma3/4, llama4, phi4)
- **GHCR image tag convention** changed from `vX.Y.Z` to `X.Y.Z` to align with the OCI/Docker standard. `:latest`, `:0.30`, and `:0.30.0` are published; the historical `:v0.30.0` form is no longer produced. Update any pinned references accordingly.

### Performance
- Cached file contents in `CodeLocator` for analyzer reuse
- Parse-once Spring/Kotlin extractors with shared DTO sibling cache
- Skip already-matched detectors in the per-file detect loop
- Pruned ignored directories at walk time and deduped media stats
- Passive scan early-out per matcher
- Migrated unified_ai, example, fasthttp, phoenix, and Python analyzers to `file_map`
- Skip non-`.rb` files in Sinatra analyzer

### Fixed
- Bounded recursion depth in tree-walker extractors (security)
- Added boundary check to `ImportGraph.resolve_relative_import` (security)
- Express config-array mount pattern resolution
- JS miniparser: reject bare-identifier routes from `Promise.all`, accept wildcard/bare param routes
- Go miniparser: accept grouped routes without leading slash, guarantee separator on single-match group prefix
- OAS2 analyzer: merged duplicate form/formData branches and corrected `form` → `json` param-type mapping
- Non-deterministic endpoint dedup in Nitro and Nuxt.js analyzers
- Elevated regex compile failures from debug to warn in passive scan
- GraphQL analyzer now uses `Log.debug` instead of `STDERR.puts`
- Warn when falling back to default `max_tokens` for unknown models
- Corrected `SKIPPED_LEAVES` constant spelling in Fresh analyzer

## v0.29.1

### Added
- `getAttribute`, `getHeader`, `getCookies` extraction to JSP analyzer

### Changed
- Propagate import depth for `NOIR_PARSER_MAX_DEPTH` in Java/Kotlin Spring analyzers
- Move `parser.classes` merge outside loop in `process_package_classes`

### Fixed
- Fixed PHP superglobals incorrectly used in JSP analyzer patterns
- Fixed inaccurate line numbers in Express.js analyzer

## v0.29.0

### Added
- Salvo (Rust) framework support
- Hono (Node.js) framework support
- Nitro.js framework support
- httprouter (Go) framework support
- GoFrame (Go) framework support
- gRPC specification analyzer and detector
- Cross-file route analysis for Go analyzers
- Kemal namespace and mount routing support
- `NOIR_PARSER_MAX_DEPTH` environment variable to cap import-following depth
- Framework auth taggers
- Framework taggers

### Changed
- Improved scan performance with buffered channels, optimized file handling, and parallel taggers
- Refactored Go framework analyzers for clarity, consistency, and reduced duplication
- Improved detector coverage and reduced false positives
- Tightened Symfony detector heuristics
- Refined JSP XML detection
- Used `sarif.cr` library for SARIF output
- Upgraded snapcraft base to core24

### Fixed
- Fixed `--only-techs` to accept canonical tech keys
- Fixed floating point exception when `ai_max_token` is 0
- Fixed JS parser false-positive routes from HTTP client calls and nested expressions
- Fixed Kotlin Spring flaky test caused by non-deterministic `Dir.glob` ordering
- Fixed cross-file group resolution bugs in Go analyzers
- Fixed Chi mounted router parameter extraction

## v0.28.0

### Added
- AI Agent Mode for autonomous analysis
- ACP (Agent Communication Protocol) integration
- CakePHP framework support
- Goyave (Go) framework support
- Cross-file Express router analysis
- Enhanced Flask analyzer (Blueprint support)
- Enhanced Tornado analyzer improvements
- Enhanced Chi analyzer (mounted router parameter extraction)
- Enhanced Kotlin Spring analyzer improvements

### Changed
- Refactored AI integration architecture

## v0.27.1

### Fixed
- Bug fix for dot base path (`-b .`)
- CI pipeline updates

## v0.27.0

### Added
- NuxtJS framework support
- TanStack Router framework support
- Hummingbird (Swift) framework support
- Kitura (Swift) framework support
- TOML output format
- OpenRouter AI provider support
- `--include-techs` / `--only-techs` flags
- Custom HTML report templates

## v0.26.0

### Added
- Scalatra framework support
- Play Framework support
- Akka HTTP framework support
- Vapor (Swift) framework support
- TypeScript NestJS support
- Postman Collection output format
- HTML output format
- PowerShell output format
- GraphQL tagger
- JWT tagger
- File Upload tagger
- Nix packaging support

## v0.25.1

### Fixed
- ASP.NET MVC attribute routing improvements
- New AI model token limits support

## v0.25.0

### Added
- SARIF output format
- Postman Collection analyzer
- Expanded parameter type support for multiple frameworks
- Multiple `-b` (base path) flags support
- AI adapter pattern refactor

## v0.24.0

### Added
- 17 new framework support: Marten, Grip, Amber, Plug, go-zero, fasthttp, Vert.x, NestJS, Ktor, Symfony, Laravel, Tornado, Sanic, Gotham, Tide, Warp
- Passive scan severity filter
- AI response cache system
- GitHub Action support
- Korean documentation
- Project mascot "Hak"

## v0.23.1

### Added
- Method-based filtering for Deliver

## v0.23.0

### Added
- Loco (Rust) framework support
- RWF (Rust) framework support
- FeignClient support
- Mermaid diagram output format
- Express dynamic path support

### Changed
- Documentation migrated from Hugo to Zola

## v0.22.0

### Added
- GraphQL SDL analyzer
- Koa.js framework support
- HTTP method validation

### Changed
- Migrated from Rakefile to justfile

## v0.21.1

### Added
- `--ai-max-token` flag for AI integration

### Fixed
- Bug fixes for AI analyzer
- Documentation migrated from Jekyll to Hugo

## v0.21.0

### Added
- Fastify framework support
- Express/Restify router-based route detection

### Changed
- AI analyzer bundling (71% faster for large projects)

## v0.20.1

### Fixed
- JSON/YAML OutputBuilder bug fix
- Unit testing improvements

## v0.20.0

### Added
- Expanded AI support (OpenAI, xAI, GitHub Models, LM Studio)
- `.http` file analysis
- Chi (Go) framework support
- `--verbose` flag
- `--help-all` flag

## v0.19.1

### Changed
- Docker base image changed to Debian

### Fixed
- Ollama JSON format fixes
- `--exclude-techs` flag fix

## v0.19.0

### Added
- AI/LLM integration via Ollama
- ZAP Sites Tree analyzer
- Improved Express/Restify analyzers

### Changed
- Improved concurrency handling

## v0.18.3

### Fixed
- Django URL handling fixes
- Spring URL handling fixes
- Enhanced `--list-techs` output
- DAST pipeline documentation

## v0.18.2

### Fixed
- URL normalization fix
- Shell completion update
- `--no-log` improvement

## v0.18.1

### Changed
- Config/options parser refactor

### Fixed
- Bug fix (#440)

## v0.18.0

### Added
- Passive Scan feature
- Status codes flags (`--status-codes`)
- Actix Web (Rust) framework support
- Path parameter detection improvements
- Fish shell completion

### Changed
- Modularized codebase structure

## v0.17.0

### Added
- Documentation site
- `--only-tag` flag
- `application.properties` parsing for Spring

### Changed
- Improved output format

## v0.16.1

### Fixed
- Fixed diff endpoint comparison (#330)

### Changed
- OWASP project migration

## v0.16.0

### Added
- Config home directory support (`~/.config/noir`)
- Kotlin Spring parameter analysis
- Shell completions (Bash, Zsh)
- Diff mode for comparing endpoints
- `--build-info` flag

## v0.15.1

### Fixed
- Performance improvements
- Bug fixes (#293, #298)

## v0.15.0

### Added
- Restify (Node.js) framework support
- Beego (Go) framework support
- Rocket (Rust) framework support
- CORS tagger
- SOAP tagger
- WebSocket tagger
- ARM64 Docker image support

## v0.14.0

### Added
- Tagger system (hunt, oauth)
- HAR format analysis support

## v0.13.0

### Added
- MiniLexer for Java/Golang parsing
- Snapcraft packaging support

### Changed
- Improved Go Gin/Fiber/Echo group route handling

## v0.12.2

### Added
- `--config` flag for configuration file
- MiniLexer tokenizer

### Changed
- Improved OAS3 analyzer

## v0.12.1

### Added
- New output formats: `only-url`, `only-param`, `only-header`, `only-cookie`, `jsonl`

## v0.12.0

### Added
- FileAnalyzer with hooks (string/base64 detection)
- Go Fiber framework support
- `--include-path` flag

### Removed
- Removed `--scope` flag

## v0.11.0

### Added
- Ruby Hanami framework support
- Elixir Phoenix framework support
- Crystal Lucky framework support
- Cookie parameter type
- `--concurrency` flag for parallel processing

## v0.10.0

### Added
- Rust Axum framework support
- `--use-matchers` flag
- `--use-filters` flag

## v0.9.1

### Fixed
- OAS2/OAS3 analyzer bug fixes
- RAML analyzer bug fixes
- Express analyzer bug fixes

## v0.9.0

### Added
- FastAPI (Python) framework support
- ElasticSearch deliver
- YAML output format

## v0.8.0

### Added
- `--with-headers` flag
- OAS2/OAS3 output formats

### Changed
- Output builder refactor

## v0.7.3

### Added
- ZAP deliver support

### Fixed
- OAS2 bug fix (#102)

## v0.7.2

### Fixed
- Dir.glob exception fix (#95)

## v0.7.1

### Fixed
- OAS3 bug fix (#90)

## v0.7.0

### Added
- Kotlin Spring framework support
- Java Armeria framework support
- C# ASP.NET MVC framework support

### Changed
- Improved Django analyzer
- Improved Flask analyzer

## v0.6.0

### Added
- Go Gin framework support
- RAML specification support
- JSP analyzer
- Go Echo header support

## v0.5.4

### Changed
- Improved PHP analyzer (POST parameters, headers)

## v0.5.3

### Changed
- Improved PHP analyzer

## v0.5.2

### Changed
- Improved Django analyzer
- Improved Spring analyzer
- Improved Go Echo analyzer
- Improved Rails analyzer
- Testing refactor

## v0.5.1

### Fixed
- File access error exception handling

## v0.5.0

### Added
- OpenAPI Specification 3.0 support
- Header identification support

### Changed
- OAS 2.0 naming transition (from Swagger)

## v0.4.0

### Added
- Swagger (JSON/YAML) analysis support
- CodeLocator singleton pattern

## v0.3.0

### Added
- `--exclude-techs` flag
- Tech metadata management

## v0.2.4

### Fixed
- UTF-8 encoding bug fix
- Django prefix handling fix
- Spring scanning fix

## v0.2.3

### Changed
- Improved Spring analyzer
- Improved Go Echo analyzer

## v0.2.2

### Changed
- Improved Django analyzer

## v0.2.1

### Added
- Parameter support for Kemal/Sinatra
- Endpoint Reference type

## v0.2.0

### Added
- Crystal Kemal framework support
- WebSocket endpoint type

## v0.1.0

### Added
- Initial release
- Framework support: Django, Spring, Rails, Sinatra, Go Echo, Express, Flask, PHP
- CLI interface with `-b` (base path) and `-u` (base URL) flags
- JSON output format
- Multiple technology detection

