alias b := build
alias br := build-release
alias ds := docs-serve
alias dsup := docs-supported
alias vc := version-check
alias vu := version-update
alias bm := benchmark
alias bmf := benchmark-full

# List available tasks.
default:
    @just --list

# Every compiling recipe below runs through scripts/compile_gate.sh, which caps
# concurrent compiles across worktrees based on available memory. Set
# NOIR_COMPILE_SLOTS to change the cap, or 0 to turn it off.
#
# On Linux, Crystal links with `-rdynamic`, which exports every Crystal symbol
# into `.dynsym`. noir is past the size where that works: a plain build has
# about 205,000 dynamic symbols and the binary dies at exec with
#
#   symbol lookup error: undefined symbol: __libc_start_main, version Hash::Entry(K, V)...
#
# (measured on Ubuntu 26.04, glibc 2.43, Crystal 1.22.0; ci.yml carries the
# same flag for the same reason). `ld` takes the last of `--export-dynamic` /
# `--no-export-dynamic`, so appending this cancels the one Crystal adds and
# leaves about 300 symbols. Nothing dlopens these binaries.
#
# A debug build keeps its file:line backtraces, which come from DWARF. A
# `--no-debug` build loses function names in backtraces (`??`), which is still
# better than a binary that does not start. `--static` builds (Docker, Snap)
# never had the problem. A `@[Link(ldflags: ...)]` in the source does not
# work: Crystal puts lib flags before `-rdynamic`.
linux_link_flags := if os() == "linux" { "--link-flags=-Wl,--no-export-dynamic" } else { "" }

# Build noir binary (debug; fast incremental compile, slower runtime).
[group('build')]
build:
    scripts/compile_gate.sh shards build {{linux_link_flags}}

# Build the CLI without debug symbols using the cached test-compact compiler.
[group('build')]
build-compact:
    #!/usr/bin/env bash
    set -eu
    ulimit -s 65520 2>/dev/null || true
    shards check
    mkdir -p bin
    exec python3 scripts/low_memory_specs.py --app

# Build noir binary with --release (slower compile, 2–3x faster runtime; use for benchmarks).
# Uses the same flags as production release builds (Homebrew, GitHub releases, Docker, Snap)
# so that local benchmark comparisons against the global binary are fair.
[group('build')]
build-release:
    scripts/compile_gate.sh shards build --release --no-debug --production {{linux_link_flags}}

# Regenerate packaging/nix/shards.nix from shard.lock (run after changing dependencies).
# crystal2nix always writes ./shards.nix, so move it into place afterwards.
[group('build')]
nix-update:
    nix-shell -p crystal2nix --run crystal2nix
    mv shards.nix packaging/nix/shards.nix

# Verify packaging/nix/shards.nix still pins exactly what shard.lock resolves.
[group('build')]
nix-check:
    crystal run scripts/check_shards_nix.cr

# Build the Nix package the way `nix profile add github:owasp-noir/noir` does.
[group('build')]
nix-build:
    nix build .#default --print-build-logs

# Clean build artifacts (tree-sitter objects, bin/, lib/).
[group('build')]
clean:
    rm -f src/ext/tree_sitter/runtime/*.o
    rm -f src/ext/tree_sitter/grammars/*/*.o
    rm -rf bin/
    rm -rf lib/

# Serve docs site locally.
[group('documents')]
docs-serve:
    hwaro serve -i docs --base-url="http://localhost:3000"

# Generate supported technology docs and headline counts from the techs catalog.
[group('documents')]
docs-supported:
    crystal run scripts/generate_supported_docs.cr

# Generate supported docs and serve the site.
[group('documents')]
docs-serve-supported: docs-supported docs-serve

# Refresh the built-in Playground examples with the current CLI.
[group('documents')]
docs-playground: build
    python3 docs/tools/playground/generate.py

# Regenerate the CLI screenshots in the docs (needs a release binary).
[group('documents')]
docs-capture: build-release
    docs/tools/cli-capture/capture.sh

# Regenerate the README / overview hero image (needs Chrome + ImageMagick).
[group('documents')]
docs-hero: build-release
    docs/tools/readme-hero/build.sh

# Check for missing i18n documentation files.
[group('documents')]
docs-i18n-check:
    crystal run scripts/check_i18n_docs.cr

# Install docs dependencies (macOS).
[group('documents')]
docs-dependencies:
    brew install hahwul/hwaro/hwaro

# Build the same entry point for the pinned Ameba shard as CI. Only check
# opts into the clean-file cache locally.
#
# Build the pinned Ameba linter into bin/ameba.
[group('development')]
ameba-build:
    mkdir -p bin
    scripts/compile_gate.sh crystal build scripts/ameba_check.cr -o bin/ameba

_ensure-ameba:
    @if [ ! -x bin/ameba ] || [ scripts/ameba_check.cr -nt bin/ameba ] || [ shard.lock -nt bin/ameba ]; then \
        just ameba-build; \
    fi

# Auto-format code and fix lint issues.
[group('development')]
fix:
    #!/usr/bin/env bash
    set -euo pipefail
    crystal tool format
    just _ensure-ameba
    ./bin/ameba --fix

# Check formatting and lint (NOIR_LINT_CACHE=0 runs all rules on every file).
[group('development')]
check:
    #!/usr/bin/env bash
    set -euo pipefail
    crystal tool format --check
    just _ensure-ameba
    NOIR_LINT_CACHE="${NOIR_LINT_CACHE:-1}" ./bin/ameba

# Share one binary so switching between unit and functional tests does
# not recompile the application.
#
# Every spec file's top-level code lands in one `__crystal_main` frame, with a
# stack slot per by-value struct (each `Endpoint.new` literal in a tester is
# one). It reached the 8 MB default main-thread stack, and the binary then dies
# with SIGSEGV before printing anything. macOS reads the main stack size from
# the binary; on Linux it is `ulimit -s`, which `test` and CI raise.
spec_stack_flags := if os() == "macos" { "--link-flags=-Wl,-stack_size,0x2000000" } else { "" }

# The full test suite keeps assertion locations without DWARF. Leave
# explicit compiler options alone and allow symbolic exception backtraces.
spec_debug_flags := if env("NOIR_SPEC_DEBUG", "0") == "1" {
    ""
} else if env("CRYSTAL_OPTS", "") != "" {
    ""
} else {
    "--no-debug"
}

# One LLVM module lowers peak RSS for the Linux suite. A source edit
# rebuilds the whole object, so keep incremental codegen available.
spec_codegen := if os() != "linux" {
    ""
} else if env("NOIR_SPEC_LOW_MEMORY", "auto") == "0" {
    ""
} else if env("CRYSTAL_OPTS", "") != "" {
    ""
} else {
    "--single-module"
}

# Start the suite compiler with CI's initial heap. Bound heap expansion
# when the collector repeatedly rejects a large contiguous allocation.
# Keep explicit heap settings together so a custom limit can be below 2G.
# The cache uses POSIX file locking. Keep the plain build on other platforms.
#
# Build bin/noir_spec if needed (NOIR_REBUILD_SPECS=1 forces a rebuild).
[group('development')]
spec-build:
    mkdir -p bin
    @if [ -n "{{spec_codegen}}" ]; then \
        if [ -z "${GC_INITIAL_HEAP_SIZE:-}" ] && [ -z "${GC_MAXIMUM_HEAP_SIZE:-}" ]; then \
            export GC_INITIAL_HEAP_SIZE=2G GC_MAXIMUM_HEAP_SIZE=16G; \
        fi; \
        if [ "${NOIR_SPEC_LOW_MEMORY:-}" = 1 ]; then \
            export GC_FREE_SPACE_DIVISOR="${GC_FREE_SPACE_DIVISOR:-32}" GC_MARKERS="${GC_MARKERS:-2}"; \
        else \
            export GC_FREE_SPACE_DIVISOR="${GC_FREE_SPACE_DIVISOR:-8}"; \
        fi; \
    fi; \
    if [ "{{os_family()}}" = unix ] && command -v python3 >/dev/null; then \
        python3 scripts/build_specs.py {{spec_debug_flags}} {{spec_codegen}} {{spec_stack_flags}} {{linux_link_flags}}; \
    else \
        scripts/compile_gate.sh crystal build spec/suite.cr -o bin/noir_spec {{spec_debug_flags}} {{spec_codegen}} {{spec_stack_flags}} {{linux_link_flags}}; \
    fi

# Run both halves in parallel with the same grouping and logs as CI.
[group('development')]
test: spec-build
    #!/usr/bin/env bash
    # See spec_stack_flags. macOS caps the soft limit at 65520 KB.
    ulimit -s 65520 2>/dev/null || true
    exec bash scripts/ci_specs.sh ./bin/noir_spec split

# Run all specs in smaller binaries (Linux with Python 3.9+).
[group('development')]
test-low-memory:
    #!/usr/bin/env bash
    set -eu
    ulimit -s 65520 2>/dev/null || true
    mkdir -p bin
    exec python3 scripts/low_memory_specs.py

# Compile and run all specs in stages (Linux x86-64, Crystal 1.22, libLLVM-19).
[group('development')]
test-compact:
    #!/usr/bin/env bash
    set -eu
    ulimit -s 65520 2>/dev/null || true
    mkdir -p bin
    exec python3 scripts/low_memory_specs.py --staged

# A randomized example order is how an accidental order dependency between
# examples surfaces. Deliberately one process over the whole suite rather than
# the tagged halves, so it can also catch a unit example that depends on a
# functional one, or the reverse. The seed is printed at the end; reproduce it
# with `just test-seed <seed>`.
#
# Re-run the built suite in a randomized example order.
[group('development')]
test-random: spec-build
    ./bin/noir_spec --order random

# Re-run the suite in one specific order: `just test-seed 12345`.
[group('development')]
test-seed SEED: spec-build
    ./bin/noir_spec --order {{SEED}}

# Use the same binary and tag split as `test` so switching between halves
# does not recompile the suite. Keep the stack limit for the combined binary.
_test-group TAG: spec-build
    #!/usr/bin/env bash
    ulimit -s 65520 2>/dev/null || true
    exec ./bin/noir_spec --tag {{quote(TAG)}}

# Run the TypeScript parser suite without loading the application or CLI specs.
[group('development')]
test-typescript:
    scripts/compile_gate.sh crystal spec spec/unit_test/miniparser/ts_*_spec.cr spec/unit_test/miniparsers/ts_*_spec.cr {{linux_link_flags}}

# Run unit tests only.
[group('development')]
test-unit: (_test-group "~functional")

# Run functional tests only.
[group('development')]
test-func: (_test-group "functional")

# A focused run caches one Crystal scope plus a shared YAML runner.
_run-tester NAME MODE:
    #!/usr/bin/env bash
    set -eu
    target=spec/functional_test/testers/{{quote(NAME)}}
    if [[ {{quote(MODE)}} == one ]]; then
      if [[ -f "${target}_spec.yml" ]]; then
        target="${target}_spec.yml"
      else
        target="${target}_spec.cr"
      fi
    elif [[ ! -d "$target" ]]; then
      echo "Unknown tester directory: $target" >&2
      exit 1
    fi
    if [[ "{{os_family()}}" == unix ]] && command -v python3 >/dev/null; then
      mkdir -p bin
      exec python3 scripts/build_specs.py --run "$target" {{linux_link_flags}}
    fi
    if [[ -d "$target" ]]; then
      NOIR_SPEC_DATA_PATH="$target" scripts/compile_gate.sh crystal spec {{linux_link_flags}} spec/functional_test/data_testers_spec.cr "$target"
    elif [[ "$target" == *.yml ]]; then
      NOIR_SPEC_DATA_PATH="$target" scripts/compile_gate.sh crystal spec {{linux_link_flags}} spec/functional_test/data_testers_spec.cr
    else
      scripts/compile_gate.sh crystal spec {{linux_link_flags}} "$target"
    fi

# Run one functional tester, e.g. `just test-func-one javascript/hono`.
[group('development')]
test-func-one TESTER: (_run-tester TESTER "one")

# Run every functional tester for one language: `just test-func-lang python`.
[group('development')]
test-func-lang LANG: (_run-tester LANG "lang")

# Validate real `-f json` reports against docs/static/schemas/report-v1.schema.json
# (needs check-jsonschema: `pipx install check-jsonschema`).
[group('development')]
schema-check: build
    scripts/validate_report_schema.sh

# Check version consistency across all files.
[group('development')]
version-check:
    crystal run scripts/check_version_consistency.cr

# Update version across all files (uses shard.yml version, or specify new version).
[group('development')]
version-update VERSION="":
    @if [ -z "{{VERSION}}" ]; then crystal run scripts/version_update.cr; else crystal run scripts/version_update.cr -- {{VERSION}}; fi

# The release workflow does this automatically; run it by hand to backfill an
# older tag or retry a failed run. Extra flags are passed through, so
# `just www-release v1.3.1 --dry-run` previews the edit without pushing.
#
# Add a release to the OWASP project page version list (prints the PR link).
[group('development')]
www-release VERSION *ARGS:
    scripts/update_www_release.sh {{VERSION}} {{ARGS}}

# Run benchmarks to compare global and local noir binaries on a large mock codebase.
[group('development')]
benchmark: build-release
    crystal run scripts/benchmark.cr

# Score `noir trace` on access-log triage against pinned OSS apps (clones into tmp/agent_bench).
[group('development')]
agent-bench: build-release
    crystal run scripts/agent_bench.cr

# Run full benchmarks with multiple analysis flags (--include=path,techs,callee --ai-context -T).
[group('development')]
benchmark-full: build-release
    crystal run scripts/benchmark.cr -- --include=path,techs,callee --ai-context -T


# Compare code analyzers with pinned repositories' own OpenAPI specs (network; on demand).
[group('development')]
scoreboard: build-release
    scripts/compile_gate.sh crystal run scripts/scoreboard.cr -- --run-scoreboard

# Refresh registered HTTP route tables from the reference applications.
[group('development')]
runtime-reference *apps:
    python3 spec/runtime_reference/generate.py {{apps}}
