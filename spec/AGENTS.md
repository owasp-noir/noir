# AGENTS.md - Guide for Adding Tests

This document explains the test directory structure and how to add new test cases.

## Directory Structure

```
spec/
├── spec_helper.cr              # Shared test helpers
├── suite.cr                    # Entry point: both CI suites in one binary
├── support/                    # Shared spec helpers loaded by multiple spec files
├── unit_test/                  # Unit tests (included in CI)
├── functional_test/            # Functional/integration tests (included in CI)
│   ├── func_spec.cr            # FunctionalTester class
│   ├── fixtures/               # Sample source code for each language/framework
│   └── testers/                # Test specs that validate endpoint detection
```

## Directory Roles

### `unit_test/`
Contains unit tests that verify individual components in isolation. Mirrors the `src/` directory structure.

- **Included in CI**: Yes (`ruto test` / `ruto test-unit`)
- **Structure**: `spec/unit_test/{component}/{test_file}_spec.cr`
- **Examples**: analyzer, detector, output_builder, tagger, etc.

### `functional_test/`
Contains functional (integration) tests that verify end-to-end endpoint detection and analysis for each supported language/framework.

- **Included in CI**: Yes (`ruto test` / `ruto test-func`)
- **Structure**:
  - Fixtures: `spec/functional_test/fixtures/{language}/{framework}/`
  - Testers: `spec/functional_test/testers/{language}/{framework}_spec.cr`

## How to Run Tests

```bash
ruto spec-build        # Build the whole suite as bin/noir_spec
ruto test              # spec-build, then run both halves in parallel
ruto test-low-memory   # all examples in smaller binaries (Linux, Python 3.9+)
ruto test-compact      # staged build (Linux x86-64, Crystal 1.22, libLLVM-19, Python 3.9+)
ruto test-random       # Re-run the built binary in randomized example order
ruto test-seed -- 12345   # Re-run it in one specific order
ruto test-unit         # Run the unit half of the shared suite
ruto test-func         # Run the functional half of the shared suite
```

`spec/suite.cr` compiles both directories into the single `bin/noir_spec`
binary CI uses for both test groups. The exact `--tag '~functional'` invocation
skips loading YAML testers unless a benchmark manifest was requested.
The shared binary omits debug symbols by default. Use `NOIR_SPEC_DEBUG=1 ruto test`
when you need source locations in exception backtraces. Assertion failures
still report spec file names and line numbers in both modes.

Linux builds the shared suite as one LLVM module to reduce peak compiler
memory. Use `NOIR_SPEC_LOW_MEMORY=1 ruto test` for more frequent garbage
collection during compilation, or `NOIR_SPEC_LOW_MEMORY=0 ruto test` for
incremental builds. For lower memory during test execution, use
`NOIR_SPEC_JOBS=1 ruto test` to run the two groups sequentially.

`ruto test-low-memory` uses separate binaries for CLI, runner and core
examples. It compiles one at a time and overlaps completed suites with the
next build. `NOIR_SPEC_JOBS=1` serializes both compilation and execution.
Use the shared suite for cross-group order checks and location filters.

`ruto test-compact` groups independent analyzer tests with CLI and
reporting tests in the components binary. It compiles runner, components
and core in turn. Up to four workers compile bitcode batches after the
compiler releases the typed program. `NOIR_SPEC_JOBS=1` keeps groups from
overlapping and still allows parallel code generation within a build.
Both memory-saving test recipes expect a current `bin/noir` for CLI coverage.
After `shards install`, use `ruto build-compact` to build it without debug
symbols. The two compact recipes share a cached helper built from Crystal
compiler sources. Allow extra time and temporary disk space on first use.
See `.github/CONTRIBUTING.md` for prerequisites.

Two constraints come with the shared binary:

- **Run it from the repository root.** `FunctionalTester` resolves fixtures
  through a relative `./spec/functional_test/...` path.
- **It takes no positional paths.** `bin/noir_spec spec/unit_test` fails with
  `unknown argument`. Narrow a run with a filter instead:

```bash
./bin/noir_spec -e hono                                    # ~49 examples
./bin/noir_spec --location spec/unit_test/foo_spec.cr:42    # one example
./bin/noir_spec --tag functional                            # functional half only
./bin/noir_spec --tag '~functional'                         # unit half only
./bin/noir_spec --dry-run                                   # list without running
```

### Tags

`functional` marks every example that drives a real scan over a fixture: the
examples registered under `spec/functional_test/testers/`. The remaining
examples are the unit half. `ruto test` runs the two groups as parallel
processes.

`FunctionalTester` tags what it registers. **A hand-written `describe`,
`context` or `it` in a tester file has to spell the tag itself:**

```crystal
describe "TanStack Router source attribution", tags: "functional" do
```

Only top-level blocks need it, because Crystal merges a parent's tags into its
children (`Spec::Item#all_tags`).
`spec/unit_test/functional_tag_coverage_spec.cr` fails, naming the file and
line, if one is missed. That guard exists because a missing tag breaks nothing
visibly: the example simply joins the unit half and drags a full fixture scan
into it, so the split quietly stops being a split.

### Why one binary

Both groups compile most of the same application code. Separate binaries
duplicate that work and prevent randomized runs from checking shared state
across groups. CI builds one suite per Crystal version. A full run executes
the default and randomized orders first, then the two tagged halves. At most
two suite processes run at once.

### While working on one analyzer

Don't run the whole suite on every edit. Target the one tester:

```bash
ruto test-func-one -- javascript/hono    # runs hono_spec.yml
ruto test-func-lang -- python            # every tester under testers/python/
```

On Unix with Python 3, the two recipes reuse `bin/noir_data_spec` for
YAML testers and languages with only YAML testers. They keep the last
handwritten tester or mixed language group in `bin/noir_focused_spec`.
Changing a fixture or YAML expectation reruns the selected tests without
recompiling. Use `NOIR_REBUILD_SPECS=1` to force a rebuild.
If the full suite is already built, `./bin/noir_spec -e hono` also works
and matches all examples whose description contains `hono`.

`FunctionalTester` runs each fixture on its first selected example. A
filter on the built suite therefore skips unrelated scans. With
`crystal spec`, filtering still pays for compilation.

### Assertions go inside the example

`FunctionalTester` scans on first use from *inside* an example. So when you
reach past `perform_tests` for a one-off assertion, do the lookup in the `it`
block:

```crystal
it "keeps a single path param", tags: "functional" do
  endpoint = tester.endpoints.find { |ep| ep.url == "/users/:id" }   # scans here
  ...
end
```

Not in the `describe` body, which runs at collection time. Crystal installs its
spec runner with `at_exit` and skips it entirely when the process is already
exiting on an error, so anything that raises during collection takes the whole
run down and reports `0 examples` — no failure, no name, nothing to grep. That
is what moving the scan into the examples fixed; putting it back reintroduces
it. `tester.url = ...` is the one pre-scan setter, and it raises if the scan has
already run.

## How to Add a Functional Test

### 1. Add Fixture Code

Create sample source code under `fixtures/` that represents the endpoints to be detected.

```
spec/functional_test/fixtures/{language}/{framework}/
```

For example, to add a Python Django fixture:
```
spec/functional_test/fixtures/python/django/urls.py
spec/functional_test/fixtures/python/django/views.py
```

### 2. Add a Test Spec

Create a test spec under `testers/` that defines expected endpoints and runs the `FunctionalTester`.

```
spec/functional_test/testers/{language}/{framework}_spec.cr
```

Example test spec:
```crystal
require "../../func_spec.cr"

expected_endpoints = [
  Endpoint.new("/users", "GET"),
  Endpoint.new("/users", "POST", [
    Param.new("name", "", "json"),
    Param.new("email", "", "json"),
  ]),
]

FunctionalTester.new("fixtures/{language}/{framework}/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints).perform_tests
```

### 3. Run and Verify

```bash
crystal spec spec/functional_test/testers/{language}/{framework}_spec.cr
```
