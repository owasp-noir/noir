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

- **Included in CI**: Yes (`just test` / `just test-unit`)
- **Structure**: `spec/unit_test/{component}/{test_file}_spec.cr`
- **Examples**: analyzer, detector, output_builder, tagger, etc.

### `functional_test/`
Contains functional (integration) tests that verify end-to-end endpoint detection and analysis for each supported language/framework.

- **Included in CI**: Yes (`just test` / `just test-func`)
- **Structure**:
  - Fixtures: `spec/functional_test/fixtures/{language}/{framework}/`
  - Testers: `spec/functional_test/testers/{language}/{framework}_spec.cr`

## How to Run Tests

```bash
just spec-build        # Build the whole suite as bin/noir_spec
just test              # spec-build, then run both halves in parallel
just test-random       # Re-run the built binary in randomized example order
just test-seed 12345   # Re-run it in one specific order
just test-unit         # Run the unit half of the shared suite
just test-func         # Run the functional half of the shared suite
```

`spec/suite.cr` compiles both directories into the single `bin/noir_spec`
binary CI uses for both test groups. The exact `--tag '~functional'` invocation
skips loading YAML testers unless a benchmark manifest was requested.

Two constraints come with the binary:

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
examples are the unit half. `just test` runs the two groups as parallel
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

Compiling `src/` is essentially the whole cost of a spec run, and it does not
grow when the suites are combined. Historical local measurements on a warm
compiler cache, when the suite contained 20,807 examples:

| Command | wall | running examples | peak RSS |
|---|---|---|---|
| `crystal spec spec/unit_test` | 28.7s | 9.1s | 6.1 GB |
| `crystal spec spec/functional_test` | 23.5s | 8.3s | 5.2 GB |
| both suites compiled together | 20.9s | - | 6.1 GB |
| `crystal build spec/suite.cr -o bin/noir_spec` | 20.0s | - | 6.6 GB |
| `./bin/noir_spec` (20,807 ex) | 17.5s | 17.4s | 0.3 GB |

The two `crystal spec` rows were timed before the tautological url/method/name
examples came out, when the same work registered 30,357 examples rather than
20,807. The wall times did not move: the fixture scans dominate, and dropping
9,550 examples took ~0.3s off the functional half.

So the compile is paid once and every re-run after that is 18s on 0.3GB. Runs
of the binary are single-threaded and cheap enough in memory to go in parallel:
two at once finish in 19s wall against 36s sequential. CI builds once and then
launches four (default order, randomized order, and each tag half on its own),
where it previously compiled the same program four times, for about 90s each,
to run unit, functional, and both again randomized.

### While working on one analyzer

Don't run the whole suite on every edit. Target the one tester:

```bash
just test-func-one javascript/hono    # crystal spec spec/functional_test/testers/javascript/hono_spec.cr
just test-func-lang python            # every tester under testers/python/
```

Measured on this repo: one tester **~8.5s**, one language directory ~10.5s.
Compiling one file is still ~10s cheaper than compiling the suite, so these
recipes stay on `crystal spec`. If `bin/noir_spec` is already built and your
change is in a spec rather than in `src/`, `./bin/noir_spec -e hono` beats both.

Two things worth knowing before you try to make that faster:

- **Compiling `src/` is essentially the whole cost.** The single-tester run
  above executes its 78 examples in ~0.06s; the other ~8.5s is the compiler.
  The number of spec files barely matters: 55 python testers compile in about
  the same time as all 576. So narrowing the target below one file, or sharding
  the suite across jobs, buys nothing.
- **`--example` works too, and is cheap.** `FunctionalTester` scans lazily: the
  first example to run triggers its tester's scan, so a filter only pays for the
  testers it selects. `--example hono` costs ~0.2s of run time against ~6.9s
  before the scans moved out of collection time. It still pays the ~8.5s
  compile, so a path and a filter cost about the same with `crystal spec`; use
  whichever names what you want.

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
