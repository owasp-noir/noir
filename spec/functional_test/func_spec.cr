require "spec" # Make spec DSL available
require "../../src/models/noir.cr"
require "../../src/models/endpoint.cr"
require "../../src/config_initializer.cr" # Added to define ConfigInitializer

module Noir
  {% unless Noir.has_constant?("VERSION") %}
    VERSION = "SPEC"
  {% end %}
end

# Drives one fixture through a real scan and asserts the endpoints it produced.
#
# ## Registration is side-effect free
#
# `test_detect` / `test_analyze` used to call `@app.detect` / `@app.analyze` in
# the method body — at spec *collection* time — and register `it` blocks that
# only asserted over the already-computed result. Two consequences, both
# measured:
#
#   * `--dry-run`, which executes no example bodies, still cost ~6.9s, and
#     `--example zzz_no_match` reported `0 examples` and still cost ~6.8s. No
#     filter could skip the scans, so there was no way to run one analyzer's
#     tester without running all 576.
#   * far worse: Crystal's runner is installed via `at_exit` and skips itself
#     when the process is already exiting on an error (`spec/dsl.cr:186`). A
#     single analyzer raising during collection therefore reported
#     `0 examples, 0 failures` and named nothing — 22k examples silently
#     replaced by a blank screen, which is exactly the failure a contributor
#     (or an agent) hits on a branch that broke one analyzer.
#
# The scan is now lazy: examples are registered from `@expected_endpoints`,
# which is known at collection time, and the first example to run triggers the
# scan. A raise surfaces as a normal failing example and every other tester
# still reports.
#
# ## The exception is memoized too
#
# `@scan_error` matters as much as `@scanned`. Marking the scan "done" and
# leaving a half-populated `@app` behind would turn one real error into one real
# error plus ~40 "expected endpoint not found" red herrings. Re-raising the
# stored exception makes every example in the tester name the actual cause.
class FunctionalTester
  # expected_count's symbols are:
  # :techs
  # :endpoints
  @expected_count : Hash(Symbol, Int32)
  @expected_endpoints : Array(Endpoint)
  @app : NoirRunner
  @path : String
  @scanned = false
  @scan_error : Exception? = nil

  def initialize(@path, expected_count, expected_endpoints, option_overrides : Hash(String, YAML::Any)? = nil)
    config_init = ConfigInitializer.new
    noir_options = config_init.default_options
    noir_options["base"] = YAML::Any.new([YAML::Any.new("./spec/functional_test/#{@path}")])
    noir_options["nolog"] = YAML::Any.new(true)
    option_overrides.try &.each { |k, v| noir_options[k] = v }

    if !expected_count.nil?
      @expected_count = expected_count
    else
      @expected_count = Hash(Symbol, Int32).new
    end

    if !expected_endpoints.nil?
      @expected_endpoints = expected_endpoints
    else
      @expected_endpoints = Array(Endpoint).new
    end

    @app = NoirRunner.new noir_options
  end

  # Runs the scan once, on first use from inside an example.
  #
  # `CodeLocator` is a process-wide singleton, so it is reset here rather than
  # at registration: whichever tester runs first must not inherit the previous
  # one's file map. Crystal's spec runner is single-threaded, so no two
  # `ensure_scanned` calls interleave.
  private def ensure_scanned
    if error = @scan_error
      raise error
    end
    return if @scanned

    begin
      CodeLocator.instance.clear_all
      @app.detect
      @app.analyze
    rescue e
      @scan_error = e
      raise e
    ensure
      @scanned = true
    end
  end

  # The scanned runner. Reading it runs the scan; see `url=` for the pre-scan
  # configuration path, which must not.
  def app
    ensure_scanned
    @app
  end

  def endpoints : Array(Endpoint)
    app.endpoints
  end

  # Pre-scan configuration. Writes straight to `@app.options` — going through
  # `app` would run the scan and *then* change an option it had already read.
  #
  # The guard is the point: silently configuring a scan that already happened is
  # how a tester ends up asserting against a stale result.
  def url=(url)
    raise "FunctionalTester[#{@path}]: options changed after the scan already ran" if @scanned
    @app.options["url"] = YAML::Any.new(url)
  end

  # An expected endpoint's actual counterpart. "Not found" is an assertion
  # failure inside the example rather than a branch taken while registering
  # examples.
  #
  # Every example in the endpoint's group calls through here, so one absent
  # endpoint still fails once per detail the tester declared, all of them with
  # the same greppable `MISSING ENDPOINT [...]` line naming the tester and the
  # endpoint. Registering examples for details that are not asserted anywhere
  # else is what this trades away: the group carries one presence example plus
  # the examples for the protocol, params, values and callees the tester
  # actually declared, and nothing that only restates the lookup key.
  private def actual_endpoint(expected : Endpoint) : Endpoint
    key = "#{expected.method}::#{expected.url}"
    endpoints.find { |e| e.method == expected.method && e.url == expected.url } ||
      fail("MISSING ENDPOINT [#{key}] in tester: #{@path}")
  end

  private def actual_params(expected : Endpoint, name : String) : Array(Param)
    found = actual_endpoint(expected).params.select { |param| param.name == name }
    if found.empty?
      key = "#{expected.method}::#{expected.url}"
      fail("MISSING PARAM [#{name}] on [#{key}] in tester: #{@path}")
    end
    found
  end

  private def actual_callee(expected : Endpoint, name : String) : Callee
    key = "#{expected.method}::#{expected.url}"
    actual_endpoint(expected).callees.find { |callee| callee.name == name } ||
      fail("MISSING CALLEE [#{name}] on [#{key}] in tester: #{@path}")
  end

  # Params the scan emitted for `expected`'s address that no expected endpoint
  # at that address declares, as sorted "name (param_type)" labels.
  #
  # The examples in "check - params" only walk the *expected* list, so they
  # prove every declared param is present and say nothing about the rest: an
  # analyzer could attach ten invented params to an endpoint the tester
  # declared with none and stay green. This is the other direction.
  #
  # Both sides are unioned over every endpoint sharing the method and url. A
  # scan may emit the address more than once and a tester may declare it more
  # than once, and `actual_endpoint` only ever looks at the first match.
  private def unasserted_params(expected : Endpoint) : Array(String)
    declared = @expected_endpoints
      .select { |e| e.method == expected.method && e.url == expected.url }
      .flat_map(&.params)
      .map { |param| {param.name, param.param_type} }
      .to_set
    endpoints
      .select { |e| e.method == expected.method && e.url == expected.url }
      .flat_map(&.params)
      .map { |param| {param.name, param.param_type} }
      .reject { |pair| declared.includes?(pair) }
      .uniq!
      .map { |name, type| "#{name} (#{type})" }
      .sort!
  end

  # Addresses that predate the exactness check and still emit params their
  # tester never declared, one `<fixture path>\t<METHOD>::<url>` per line.
  # See the header of the file itself for how it shrinks.
  UNASSERTED_PARAMS_BASELINE = "spec/functional_test/unasserted_params_baseline.txt"

  # Set to a file path to append every address with unasserted params to it
  # instead of failing. This is how the baseline was produced.
  UNASSERTED_PARAMS_RECORD_ENV = "NOIR_RECORD_UNASSERTED_PARAMS"

  @@unasserted_params_baseline : Set(String)? = nil

  # How many testers scan each fixture path. Counted while examples are being
  # registered, so it is complete before the first example body runs.
  @@testers_per_path = Hash(String, Int32).new(0)

  def self.unasserted_params_baseline : Set(String)
    @@unasserted_params_baseline ||= File.read_lines(UNASSERTED_PARAMS_BASELINE)
      .reject { |line| line.empty? || line.starts_with?('#') }
      .to_set
  end

  private def check_unasserted_params(expected : Endpoint, key : String)
    unasserted = unasserted_params(expected)
    entry = "#{@path}\t#{key}"

    if record = ENV[UNASSERTED_PARAMS_RECORD_ENV]?
      File.open(record, "a", &.puts(entry)) unless unasserted.empty?
    elsif FunctionalTester.unasserted_params_baseline.includes?(entry)
      # Two testers can scan one fixture with different options and disagree
      # about the same address, so an entry is only provably stale when this
      # tester is the path's only one.
      if unasserted.empty? && @@testers_per_path[@path] == 1
        fail("STALE BASELINE ENTRY [#{key}] in tester: #{@path}\n" \
             "Every emitted param is declared now. Delete the line from #{UNASSERTED_PARAMS_BASELINE}.")
      end
    elsif !unasserted.empty?
      fail("UNASSERTED PARAMS [#{unasserted.join(", ")}] on [#{key}] in tester: #{@path}\n" \
           "The scan emitted params the tester does not declare. Declare each one that the fixture " \
           "really accepts; one it does not accept is an analyzer false positive.")
    end
  end

  def find_endpoint(key)
    @expected_endpoints.each do |endpoint|
      expected_key = endpoint.method.to_s + "::" + endpoint.url.to_s
      if expected_key.to_s == key.to_s
        return endpoint
      end
    end
    nil
  end

  # Everything this class registers carries the `functional` tag, and so does
  # every hand-written `describe` in a tester file (see
  # `spec/unit_test/functional_tag_coverage_spec.cr`, which fails if one does
  # not). The whole suite lives in one binary now, so the tag is what lets
  # `bin/noir_spec --tag functional` and `bin/noir_spec --tag '~functional'`
  # split it into two processes that run in parallel. Crystal merges a parent's
  # tags into its children (`Spec::Item#all_tags`), so tagging the `describe`
  # below covers the examples inside it.
  def test_detect
    return unless @expected_count.has_key?(:techs)

    it "test detect using count check [#{@path}]", tags: "functional" do
      app.techs.size.should eq @expected_count[:techs]
    end
  end

  def test_analyze
    @@testers_per_path[@path] += 1

    if @expected_count.has_key?(:endpoints)
      it "test analyze using count check [#{@path}]", tags: "functional" do
        endpoints.size.should eq @expected_count[:endpoints]
      end
    end

    @expected_endpoints.each do |expected|
      key = expected.method.to_s + "::" + expected.url.to_s

      describe "endpoint check [#{key}]", tags: "functional" do
        # `actual_endpoint` looks the endpoint up *by* method and url, so
        # asserting those two back is a tautology: the only way either could
        # fail was the `MISSING ENDPOINT` path, which every other example in
        # this group takes as well. Two examples per endpoint said nothing that
        # this one does not.
        it "is detected [K: #{key}]" do
          actual_endpoint(expected)
        end

        it "check - no unasserted params [K: #{key}]" do
          actual_endpoint(expected)
          check_unasserted_params(expected, key)
        end

        if expected.protocol != "http"
          it "check - protocol [K: #{key}]" do
            actual_endpoint(expected).protocol.should eq expected.protocol
          end
        end

        if expected.params.size > 0
          describe "check - params" do
            expected.params.each do |param|
              # No separate name check, for the same reason: `actual_params`
              # selects by name and fails with `MISSING PARAM` when nothing
              # matches, so the param_type example below already forces the
              # param to be present under the expected name.
              it "check '#{param.name}' param_type '#{param.param_type}'" do
                actual_params(expected, param.name)
                  .any? { |found| found.param_type == param.param_type }
                  .should be_true
              end

              # `value` was never asserted at all, which is how a tester could
              # declare `Param.new("version", "null", "query")` and go green
              # while the emitted request really was `?version=null`. `value`
              # is what the curl / httpie / PowerShell builders put on the
              # wire and what the OAS builders publish as an `enum`, so a
              # wrong one is a wrong request, not cosmetics.
              #
              # Only a declared (non-empty) value is checked, because `""` is
              # this harness's established "not asserted" placeholder — most
              # testers spell it for params whose value is derived and long
              # (a GraphQL operation document, a JSON-RPC envelope). The other
              # half of the hole — an analyzer leaking source text into a
              # param the tester left blank — is covered precisely, and much
              # faster, by the unit specs for `PythonEngine#return_literal_value`
              # and `Noir::JvmLiteral.value_of`.
              if !param.value.empty?
                it "check '#{param.name}' value '#{param.value}'" do
                  actual_params(expected, param.name)
                    .select { |found| found.param_type == param.param_type }
                    .map(&.value)
                    .should contain param.value
                end
              end
            end
          end
        end

        if expected.callees.size > 0
          describe "check - callees" do
            expected.callees.each do |callee|
              it "check '#{callee.name}' name" do
                actual_callee(expected, callee.name).name.should eq callee.name
              end

              # Only compare the line when the spec author set one; most specs
              # only care about names, but Pyramid-style cases need to verify
              # def-line threading.
              if expected_line = callee.line
                it "check '#{callee.name}' line #{expected_line}" do
                  actual_callee(expected, callee.name).line.should eq expected_line
                end
              end

              if expected_path = callee.path
                it "check '#{callee.name}' path #{expected_path}" do
                  actual_path = actual_callee(expected, callee.name).path
                  actual_path.should_not be_nil
                  if actual_path
                    File.expand_path(actual_path).should eq File.expand_path(expected_path)
                  end
                end
              end
            end
          end
        end
      end
    end
  end

  def perform_tests
    if output = ENV["NOIR_ANALYZER_BENCHMARK_MANIFEST"]?
      record_benchmark_case(output)
    end
    test_detect
    test_analyze
  end

  # The benchmark reads the same expectations as these specs, including
  # handwritten cases registered alongside the YAML fixtures.
  private def record_benchmark_case(output : String)
    defaults = ConfigInitializer.new.default_options
    options = @app.options.reject { |name, value| name == "nolog" || defaults[name]? == value }
    endpoints = @expected_endpoints.map do |endpoint|
      {url: endpoint.url, method: endpoint.method, protocol: endpoint.protocol,
       params: endpoint.params.map { |param| {name: param.name, type: param.param_type} }}
    end
    File.open(output, "a") do |io|
      io.puts({fixture: @path, options: options, counts: @expected_count, endpoints: endpoints}.to_json)
    end
  end
end
