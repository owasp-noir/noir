require "../../spec_helper"
require "file_utils"
require "json"
require "http/server"
require "../../../src/cli/catalog"
require "../../../src/diff_gate"
require "../../../src/models/endpoint"

# End-to-end specs for the CLI front door, driven through the *built
# binary*.
#
# Everything else in this directory tests a pure parser helper, and
# `spec/functional_test`'s `FunctionalTester` drives `detect`/`analyze`
# directly without ever going through the CLI — which is exactly the gap
# the router/subcommand bugs fixed here lived in. Argv handling, exit
# codes, and the stdout/stderr split can only be pinned by running the
# real program, so these examples assert all three separately.
private REPO_ROOT = File.expand_path(File.join(__DIR__, "..", "..", ".."))
private BINARY    = File.join(REPO_ROOT, "bin", {% if flag?(:windows) %} "noir.exe" {% else %} "noir" {% end %})
private FIXTURE   = File.join(REPO_ROOT, "spec", "functional_test", "fixtures", "ruby", "sinatra")
# A second, deliberately different codebase, so `--diff-path` has something
# to report as added/removed rather than an empty diff.
private DIFF_FIXTURE = File.join(REPO_ROOT, "spec", "functional_test", "fixtures", "ruby", "rails")

private record CliRun, stdout : String, stderr : String, exit_code : Int32

# A HAR whose `startedDateTime` and cookie `expires` are not ISO-8601.
# Browsers and capture proxies do emit such files, and the `har` shard reports
# each one through Crystal's *global* `Log` — whose default backend writes to
# STDOUT. So `noir scan ./captures -f json` printed a WARN line *and a full
# Crystal backtrace* ahead of the JSON document, and `| jq .` died with
# `Invalid numeric literal at line 1, column 14`.
#
# Neither the warning nor the shard is Noir's to change, which is the point:
# the fix is the process-entry redirect in `Router.prepare`
# (`Noir::CLI.route_library_logs_to_stderr!`), so third-party logging cannot
# reach the report stream no matter who does it. Driven through the built
# binary because that redirect is a real-stream property — the spec runner's
# own `Log` is set to `:none`, so nothing in-process can observe it.
private BAD_TIMESTAMP_HAR = <<-HAR
  {
    "log": {
      "version": "1.2",
      "creator": { "name": "spec", "version": "1" },
      "entries": [
        {
          "startedDateTime": "not-a-timestamp",
          "request": {
            "bodySize": 0, "method": "GET",
            "url": "https://www.example.com/api/users",
            "httpVersion": "HTTP/1.1",
            "headers": [{ "name": "Host", "value": "www.example.com" }],
            "cookies": [{ "name": "sid", "value": "abc",
                          "expires": "Wed, 21 Oct 2015 07:28:00 GMT" }],
            "queryString": [{ "name": "page", "value": "1" }],
            "headersSize": -1
          },
          "response": {
            "status": 200, "statusText": "OK", "httpVersion": "HTTP/1.1",
            "headers": [], "cookies": [],
            "content": { "size": 0, "mimeType": "application/json" },
            "redirectURL": "", "headersSize": -1, "bodySize": 0
          },
          "cache": {}, "timings": { "send": 0, "wait": 0, "receive": 0 },
          "time": 0
        }
      ]
    }
  }
  HAR

private def run_noir(args : Array(String), env : Hash(String, String)? = nil) : CliRun
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(BINARY, args: args, env: env, output: stdout, error: stderr)
  CliRun.new(stdout: stdout.to_s, stderr: stderr.to_s, exit_code: status.exit_code)
end

# `bin/noir` is produced by a separate CI job from the one that runs the
# specs, so it is routinely absent here — and a stale binary would fail
# these examples for a reason that has nothing to do with the code under
# test. Both cases skip instead; `shards build` makes them run.
private def binary_ready? : Bool
  return false unless File.exists?(BINARY)
  built_at = File.info(BINARY).modification_time
  Dir.glob(File.join(REPO_ROOT, "src", "**", "*.cr")).none? do |source|
    File.info(source).modification_time > built_at
  end
end

describe "noir CLI surface (built binary)" do
  unless binary_ready?
    pending "needs an up-to-date bin/noir — run `shards build` to exercise these"
    next
  end

  describe "noir tui" do
    it "validates the saved report before checking for an interactive terminal" do
      report = File.tempfile("noir-tui", ".json") { |file| file << %({"endpoints":false}) }
      begin
        result = run_noir(["--no-spinner", "tui", "--from", report.path, "--no-color"])
        result.exit_code.should eq(2)
        result.stdout.should be_empty
        result.stderr.should contain("expected `endpoints` to be an array")
      ensure
        report.delete
      end
    end

    it "rejects a missing, unreadable or malformed report" do
      broken = File.tempfile("noir-tui", ".json") { |file| file << "{not json" }
      begin
        [["tui"], ["tui", "--from"], ["tui", "--from", "/nonexistent.json"],
         ["tui", "--from", broken.path]].each do |args|
          result = run_noir(args)
          result.exit_code.should eq(2)
          result.stdout.should be_empty
          result.stderr.should_not be_empty
        end
      ensure
        broken.delete
      end
    end

    it "refuses redirected input without writing to stdout" do
      scan = run_noir(["scan", FIXTURE, "-f", "json", "--no-log"])
      report = File.tempfile("noir-tui", ".json") { |file| file << scan.stdout }
      begin
        result = run_noir(["tui", "--from", report.path])
        result.exit_code.should eq(2)
        result.stdout.should be_empty
        result.stderr.should contain("interactive terminal")
        result.stderr.should_not contain("\e")
      ensure
        report.delete
      end
    end
  end

  describe "noir compare" do
    root = File.join(REPO_ROOT, "spec/functional_test/fixtures/compare")

    it "emits just one JSON report with a selected document and supports help" do
      result = run_noir(["compare", root, "--spec=#{root}/selected.yaml", "-f", "json"])
      result.exit_code.should eq(0)
      JSON.parse(result.stdout)["summary"]["mismatched"].should eq(1)
      run_noir(%w[help compare]).stdout.should contain("noir compare ./src --spec openapi.yaml")
    end

    it "rejects missing and malformed documents without reporting undocumented routes" do
      ["missing.yaml", "app.py"].each do |filename|
        result = run_noir(["compare", root, "--spec", File.join(root, filename), "-f", "json"])
        result.exit_code.should eq(2)
        result.stderr.should contain(filename)
        result.stdout.should be_empty
      end
    end
  end

  describe "noir check" do
    root = File.join(REPO_ROOT, "spec/functional_test/fixtures/policy")
    command = ["check", "--policy", File.join(root, "policy.yml")]

    it "passes clean and warning-only runs and prints every finding before failing" do
      {"clean" => {0, [] of String}, "warning" => {0, ["warning"]}, "error" => {3, %w[error warning]}}.each do |name, expected|
        args = command + [File.join(root, name)]
        result = run_noir(args + %w[-f json])
        result.exit_code.should eq(expected[0])
        report = JSON.parse(result.stdout)
        report["unevaluated"].as_a.should be_empty
        report["scan_errors"].as_a.should be_empty
        violations = report["violations"].as_a
        violations.map(&.["severity"].as_s).should eq(expected[1])
        text = run_noir(args)
        text.exit_code.should eq(expected[0])
        text.stdout.should contain("violations=#{violations.size}")
        violations.each do |violation|
          violation["method"].should eq("GET")
          violation["url"].should eq("/public/books")
          violation["path"].as_s.should end_with("app.py")
          violation["line"].should eq(6)
          text.stdout.should contain("[#{violation["severity"]}] #{violation["rule_id"]} GET /public/books")
          text.stdout.should contain("app.py:6")
        end
      end
    end

    it "reports rules that selected no routes and accepts query's short inline format" do
      args = command + [File.join(root, "error"), "--only-techs", "oas3"]
      json = run_noir(args + ["-f=json"])
      json.exit_code.should eq(0)
      report = JSON.parse(json.stdout)
      report["violations"].as_a.should be_empty
      report["unmatched_rules"].as_a.map(&.as_s).should eq(%w[public-api-documented public-api-versioned])
      text = run_noir(args)
      text.stdout.should contain("unmatched public-api-documented - no routes selected")
      text.exit_code.should eq(0)
    end

    it "rejects an entirely excluded scope after resolving technology aliases" do
      args = command + [File.join(root, "error"), "--only-techs", "flask", "--exclude-techs", "python_flask"]
      invalid = run_noir(args)
      invalid.exit_code.should eq(2)
      invalid.stderr.should contain("--exclude-techs excludes every technology")
      invalid.stdout.should be_empty
      partial = run_noir(args + ["--only-techs", "oas3"])
      partial.exit_code.should eq(0)
    end

    it "works on CI runners without a user configuration directory" do
      result = run_noir(command + [File.join(root, "clean")], env: {"NOIR_HOME" => "", "HOME" => "", "APPDATA" => ""})
      result.exit_code.should eq(0)
      result.stdout.should contain("violations=0 unevaluated=0 scan_errors=0")
    end

    it "distinguishes unavailable documentation from error-level violations" do
      args = command + [File.join(root, "error"), "--exclude-techs=oas2,oas3"]
      result = run_noir(args + ["--format=json"])
      result.exit_code.should eq(2)
      report = JSON.parse(result.stdout)
      report["violations"].as_a.map(&.["severity"]).should eq(["warning"])
      report["unevaluated"].as_a.map(&.["reason"]).should eq(["OpenAPI analysis disabled"])
      text = run_noir(args)
      text.exit_code.should eq(2)
      text.stdout.should contain("unevaluated [error] public-api-documented")
      text.stdout.should contain("OpenAPI analysis disabled")
    end

    it "reports malformed documentation and preserves scan failures in JSON" do
      dir = File.tempname("noir-check-docs-")
      Dir.mkdir(dir)
      begin
        File.write(File.join(dir, "openapi.yaml"), "openapi: 3.0.3\npaths: [\n")
        result = run_noir(command + [dir, File.join(root, "error"), "-f", "json"])
        result.exit_code.should eq(2)
        report = JSON.parse(result.stdout)
        report["scan_errors"].as_a.should_not be_empty
        report["unevaluated"].as_a.map(&.["reason"]).should eq(["OpenAPI analysis incomplete"])
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rejects invalid input before scanning and never implicitly discovers a policy" do
      File.tempfile("noir-invalid", ".yml") do |file|
        file.puts "version: 777"
        file.flush
        result = run_noir(["check", "--policy=#{file.path}", "-f", "json", "/nonexistent/app"])
        result.exit_code.should eq(2)
        result.stdout.should be_empty
        result.stderr.should contain("version")
        result.stderr.should_not contain("/nonexistent/app")
      end
      [%w[check .], command + %w[--format yaml .], command + %w[--policy other .],
       command + %w[--typo .], %w[check --policy /nonexistent/policy .]].each do |args|
        result = run_noir(args)
        result.exit_code.should eq(2)
        result.stdout.should be_empty
        result.stderr.should_not contain("Unhandled exception")
      end
      run_noir(command + ["/nonexistent/app"]).exit_code.should eq(1)
    end
  end

  it "reports an invalid reach line before loading the report" do
    %w[0 2147483648 999999999999999999999].each do |line|
      result = run_noir(["reach", "src/a.go:#{line}", "--from", "/nonexistent/report.json", "--no-color"])
      result.exit_code.should eq(2)
      result.stdout.should be_empty
      result.stderr.should contain("line must be between 1 and #{Int32::MAX}")
      result.stderr.should_not contain("Unhandled exception")
      result.stderr.should_not contain("report.json")
    end
  end

  it "keeps the reach target after --ai-context with or without a feature list" do
    fixture = File.join(REPO_ROOT, "spec", "functional_test", "fixtures", "javascript", "fastify_route_handler_ref")
    [[] of String, ["guards,", "sinks"]].each do |features|
      result = run_noir(["reach", "--ai-context"] + features + ["controllers/orders.js", fixture, "--no-log", "--count"])
      result.exit_code.should eq(0)
      result.stdout.strip.should eq("2")
    end
  end

  it "reaches Rails guards from a scan report without AI context" do
    fixture = File.join(REPO_ROOT, "spec", "functional_test", "fixtures", "ruby", "rails_auth")
    scan = run_noir(["scan", fixture, "-T", "-f", "json", "--no-log"])
    scan.exit_code.should eq(0)

    report = File.tempfile("noir-reach-guards", ".json")
    report.print(scan.stdout)
    report.close

    result = run_noir(["reach", "application_controller.rb:20", "--from", report.path])
    result.exit_code.should eq(0)
    result.stderr.should be_empty
    rows = result.stdout.lines.map { |row| JSON.parse(row) }
    rows.map { |row| "#{row["method"].as_s} #{row["url"].as_s}" }.sort!.should eq(
      ["DELETE /posts/:id", "GET /articles/feed", "GET /posts/:id", "POST /posts"]
    )
    rows.each do |row|
      evidence = row["via"].as_a
      evidence.map { |entry| {entry["kind"].as_s, entry["line"].as_i} }.should eq([{"guard", 20}])
      row["nearest_line"].as_i.should eq(20)
    end
  ensure
    report.try &.delete
  end

  describe "terminal-flag rewriting" do
    it "prints the same completion script through both startup paths" do
      canonical = run_noir(%w[--no-spinner completion bash --no-color])
      canonical.exit_code.should eq(0)
      canonical.stdout.should contain("--format")
      canonical.stderr.should be_empty
      run_noir(%w[--generate-completion bash --no-color]).should eq(canonical)
    end

    it "loads each built-in catalog on demand with leading global flags" do
      %w[formats techs taggers].each do |subject|
        result = run_noir(["--no-color", "list", "-f", "json", subject, "--no-spinner"])
        result.exit_code.should eq(0)
        result.stderr.should be_empty
        doc = JSON.parse(result.stdout)
        if subject == "techs"
          doc.as_h.should_not be_empty
        else
          doc[subject].as_a.should_not be_empty
        end
      end
    end

    it "forwards command help after stripping global flags" do
      result = run_noir(%w[--no-color help --no-spinner scan])
      result.exit_code.should eq(0)
      result.stdout.should contain("--passive-scan-severity")
      result.stdout.should_not contain("\e[")
    end

    it "leaves a subcommand's own -v alone" do
      # `noir rules update -v` used to print the version and exit 0 —
      # `-v` was rewritten to the `version` subcommand before the router
      # ever saw the verb, so the rules were never updated while the
      # documented `noir rules update && noir scan . -P` precondition
      # reported success. `rules path` is the network-free stand-in for
      # the same argv shape.
      result = run_noir(["rules", "path", "-v"])
      result.stdout.should contain("passive_rules")
      result.stdout.strip.should_not match(/\A\d+\.\d+\.\d+\z/)
      result.exit_code.should eq(0)
    end

    it "still routes the v0 (verb-less) global flags to `version`" do
      %w[-v -V --version].each do |flag|
        result = run_noir([flag])
        result.stdout.strip.should match(/\A\d+\.\d+\.\d+/)
        result.stderr.should be_empty
        result.exit_code.should eq(0)
      end
    end

    it "preserves the version option between repeated global flags" do
      result = run_noir(%w[--no-color --no-spinner version --no-spinner --verbose --no-color])
      result.exit_code.should eq(0)
      result.stdout.should contain("Crystal:")
      result.stderr.should be_empty
    end

    it "keeps `noir version -v` working" do
      result = run_noir(["version", "-v"])
      result.stdout.strip.should match(/\A\d+\.\d+\.\d+/)
      result.exit_code.should eq(0)
    end

    it "keeps the v0 terminal flags working after other v0 flags" do
      result = run_noir(["-b", FIXTURE, "--build-info"])
      result.stdout.should contain("Crystal:")
      result.exit_code.should eq(0)
    end
  end

  it "rejects a non-array endpoints field in saved reports without a backtrace" do
    report = File.tempfile("noir-report-shape", ".json")
    report.close
    ["null", "false", "42", %q("wrong"), "{}"].each do |value|
      File.write(report.path, %({"endpoints":#{value}}))
      [["query"], ["trace", "GET /x"], ["reach", "a.go"]].each do |command|
        result = run_noir(command + ["--from", report.path, "--no-color"])
        result.exit_code.should eq(2)
        result.stdout.should be_empty
        result.stderr.should contain("expected `endpoints` to be an array")
        result.stderr.should_not contain("Unhandled exception")
      end
    end
  ensure
    report.try &.delete
  end

  it "rejects malformed saved-report endpoint rows and empty access clauses" do
    report = File.tempfile("noir-report-endpoint-shape", ".json")
    report.close
    invalid_rows = [
      %({"endpoints":[#{Endpoint.new("/ok", "GET").to_json},{"url":"/missing-method"}]}),
    ]
    guarded = JSON.parse(Endpoint.new("/guarded", "GET").to_json)
    guarded.as_h["tags"] = JSON.parse(%([{"name":"auth","description":"guard","tagger":"test","requires":[{"any_of":[],"source":"malformed"}]}]))
    invalid_rows << {"endpoints" => [guarded]}.to_json
    invalid_rows.each do |body|
      File.write(report.path, body)
      [["query"], ["trace", "GET /x"], ["reach", "a.go"]].each do |command|
        result = run_noir(command + ["--from", report.path, "--no-color"])
        result.exit_code.should eq(2)
        result.stdout.should be_empty
        result.stderr.should contain("--from #{report.path}:")
        result.stderr.should contain("at least one atom") if body.includes?("any_of")
        result.stderr.should_not contain("Unhandled exception")
      end
    end
    File.write(report.path, %({"endpoints":[#{Endpoint.new("/ok", "GET").to_json},{}]}))
    result = run_noir(["query", "--from", report.path, "--no-color"])
    result.stderr.should contain("endpoints[1]")

    File.write(report.path, %({"added":[{"url":"/broken"}],"changed":[],"removed":[],"changes":[],"errors":[]}))
    result = run_noir(["query", "--change", "added", "--from", report.path, "--no-color"])
    result.exit_code.should eq(2)
    result.stderr.should contain("added[0]")

    File.write(report.path, %({"added":[{"url":"/broken"}],"changed":[],"removed":[#{Endpoint.new("/gone", "GET").to_json}],"changes":[],"errors":[]}))
    result = run_noir(["query", "--change", "removed", "--from", report.path, "--no-color"])
    result.exit_code.should eq(0)
    result.stdout.should contain("/gone")
    result.stderr.should be_empty
  ensure
    report.try &.delete
  end

  it "accepts an empty endpoints array in a saved report" do
    report = File.tempfile("noir-report-empty", ".json")
    report.close
    File.write(report.path, %({"endpoints":[]}))
    result = run_noir(["query", "--from", report.path, "--no-color"])
    result.exit_code.should eq(1)
    result.stdout.should be_empty
    result.stderr.should be_empty
  ensure
    report.try &.delete
  end

  it "names a mistyped query filter as a query filter, not a scan flag" do
    report = File.tempfile("noir-report-typo", ".json")
    report.close
    File.write(report.path, %({"endpoints":[]}))
    scanning = run_noir(["query", "--no-gaurd", "/nonexistent/app", "--no-color"])
    scanning.exit_code.should eq(2)
    scanning.stderr.should contain("--no-gaurd is not a query filter or a scan flag (did you mean --no-guard?)")
    scanning.stderr.should contain("`noir query --help`")

    from = run_noir(["query", "--methods", "GET", "--from", report.path, "--no-color"])
    from.exit_code.should eq(2)
    from.stderr.should contain("--methods is not a query filter (did you mean --method?). Run `noir query --help`.")
    from.stderr.should_not contain("scans nothing")
    from.stderr.should_not contain("noir scan --help")
  ensure
    report.try &.delete
  end

  describe "noir explain" do
    it "treats --format as a topic and accepts global flags" do
      result = run_noir(%w[--no-color explain --format --no-spinner])
      result.exit_code.should eq(0)
      result.stdout.should contain("noir list formats")
      result.stderr.should be_empty
    end

    it "lists topics without an argument and rejects unknown or extra topics" do
      run_noir(["explain"]).stdout.should contain("exit-codes")
      [%w[explain bogus], %w[explain config extra]].each do |args|
        result = run_noir(args)
        result.exit_code.should eq(1)
        result.stdout.should be_empty
        result.stderr.should contain("topic")
      end
    end
  end

  describe "terminal usability" do
    # spellchecker:off
    it "offers corrections on stderr without running the suggested command" do
      {
        %w[--no-color vesrion] => "version",
        %w[help lsit]          => "list",
        %w[config shwo]        => "show",
        %w[explain confgi]     => "config",
        %w[completion bahs]    => "bash",
        %w[list formtas]       => "formats",
      }.each do |args, expected|
        result = run_noir(args)
        result.exit_code.should eq(1)
        result.stdout.should be_empty
        result.stderr.should contain("Did you mean '#{expected}'?")
      end
    end

    it "keeps path-like input and distant words out of typo suggestions" do
      %w[./vesrion unrelated].each do |arg|
        result = run_noir([arg])
        result.exit_code.should_not eq(0)
        result.stderr.should_not contain("Did you mean")
      end
    end

    # spellchecker:on
    it "fits the banner and every help page to COLUMNS without losing text" do
      Noir::CLI::Catalog::NAMES.each do |command|
        args = ["help", command, "--no-color"]
        narrow = run_noir(args, env: {"COLUMNS" => "40"})
        wide = run_noir(args, env: {"COLUMNS" => "invalid"})
        narrow.exit_code.should eq(0)
        narrow.stdout.gsub(/\s/, "").should eq(wide.stdout.gsub(/\s/, ""))
        [narrow.stdout, narrow.stderr].each do |stream|
          stream.should_not contain("\e[")
          stream.each_line(&.size.should(be <= 40))
        end
      end
    end
  end

  describe "noir help <command>" do
    it "routes every catalog command to a help page" do
      Noir::CLI::Catalog::NAMES.each do |name|
        result = run_noir(["help", name])
        result.stdout.should_not be_empty
        result.exit_code.should eq(0)
      end
    end

    it "matches each command's standalone help with leading global flags" do
      Noir::CLI::Catalog::NAMES.each do |name|
        page = run_noir(["--no-color", "help", name])
        page.exit_code.should eq(0)
        run_noir(["--no-color", "--no-spinner", name, "-h"]).should eq(page)
      end
    end

    it "leaves a help-shaped path after the option terminator to scan" do
      result = run_noir(%w[scan -- --help])
      result.exit_code.should eq(1)
      result.stdout.should be_empty
      result.stderr.should contain("Base path does not exist: --help")
    end

    it "leaves a help-shaped format value to the list parser" do
      result = run_noir(%w[list techs --format --help])
      result.exit_code.should eq(1)
      result.stdout.should be_empty
      result.stderr.should contain(%(unknown format "--help"))
    end

    it "dies on an unknown command" do
      result = run_noir(["help", "bogus"])
      result.stderr.should contain("Unknown command: bogus")
      result.exit_code.should eq(1)
    end
  end

  describe "global flags before the verb" do
    it "lists only installed YAML files in order through the local rules command" do
      home = File.tempname("noir-local-rules")
      path = File.join(home, "passive_rules")
      Dir.mkdir_p(path)
      begin
        %w[z.yml a.yaml notes.txt].each { |name| File.write(File.join(path, name), "") }
        env = {"NOIR_HOME" => home}
        result = run_noir(%w[--no-spinner rules -v list --no-color], env: env)
        result.exit_code.should eq(0)
        result.stderr.should be_empty
        result.stdout.lines.last(2).should eq(["  a.yaml", "  z.yml"])

        invalid = run_noir(%w[rules list extra], env: env)
        invalid.exit_code.should eq(1)
        invalid.stderr.should contain("Unexpected argument")
      ensure
        FileUtils.rm_rf(home)
      end
    end

    # `noir help` documents `--no-color` / `--no-spinner` as working on
    # "every command's output", but the router only ever tested `argv[0]`
    # for a verb — so a global flag typed first pushed the whole invocation
    # down the v0 bare-flag path and every one of these died with
    # `Base path does not exist: <verb>`.
    it "dispatches a verb that follows a leading global flag" do
      result = run_noir(["--no-color", "version"])
      result.stdout.strip.should match(/\A\d+\.\d+\.\d+/)
      result.exit_code.should eq(0)
    end

    it "accepts several leading global flags at once" do
      result = run_noir(["--no-color", "--no-spinner", "list", "formats"])
      result.stdout.should contain("json")
      result.exit_code.should eq(0)
    end

    it "still reaches scan, with the flag applied" do
      result = run_noir(["--no-color", "scan", FIXTURE, "-f", "json", "--no-log"])
      result.exit_code.should eq(0)
      result.stdout.should_not contain("\e[")
      JSON.parse(result.stdout)["endpoints"].as_a.empty?.should be_false
    end

    it "shows the top-level overview for `--no-color -h`, not scan's flag dump" do
      result = run_noir(["--no-color", "-h"])
      result.stdout.should contain("COMMANDS:")
      result.stdout.should_not contain("--passive-scan-severity")
      result.exit_code.should eq(0)
    end

    it "does not let the v0 rewrite hijack a subcommand's own -v" do
      # Same exposure as `noir rules path -v` above, reached through the
      # leading-global-flag path: `subcommand_invocation?` looked at
      # `argv[0]`, saw `--no-color`, and let `-v => version` win.
      result = run_noir(["--no-color", "rules", "path", "-v"])
      result.stdout.should contain("passive_rules")
      result.stdout.strip.should_not match(/\A\d+\.\d+\.\d+\z/)
      result.exit_code.should eq(0)
    end

    it "keeps a globals-only argv on the v0 scan path" do
      result = run_noir(["--no-color"])
      result.stderr.should contain("No path to scan was given")
      result.exit_code.should eq(1)
    end
  end

  describe "noir doctor" do
    it "reports a fresh installation without creating a home" do
      home = File.join(Dir.tempdir, "noir-doctor-#{Random.new.hex(8)}")
      result = run_noir(%w[--no-color doctor], env: {"NOIR_HOME" => home})
      result.exit_code.should eq(0)
      result.stdout.should contain("[OK] Noir")
      result.stdout.should contain("Crystal")
      result.stdout.should contain("not created yet")
      File.exists?(home).should be_false
    end

    {% unless flag?(:windows) %}
      it "reports unreadable cache entries but ignores unrelated files" do
        home = File.tempname("noir-doctor")
        cache = File.join(home, "cache", "ai")
        Dir.mkdir_p(cache)
        begin
          env = {"NOIR_HOME" => home, "NOIR_CACHE_DISABLE" => "0"}
          file = File.join(cache, "unrelated.txt")
          File.write(file, "private-example")
          File.chmod(file, 0o000)
          next if File::Info.readable?(file)
          run_noir(["doctor"], env: env).exit_code.should eq(0)

          entry = File.join(cache, "entry.json")
          File.rename(file, entry)
          result = run_noir(["doctor"], env: env)
          result.exit_code.should eq(1)
          result.stdout.should contain("[FAIL] Cache")
          result.stdout.should contain("read permissions")
          result.stdout.should_not contain("entry.json")

          File.chmod(entry, 0o600)
          run_noir(["doctor"], env: env).exit_code.should eq(0)
        ensure
          FileUtils.rm_rf(home)
        end
      end
    {% end %}

    it "reports independent failures and skips a disabled cache" do
      home = File.join(Dir.tempdir, "noir-doctor-#{Random.new.hex(8)}")
      cache = File.join(home, "cache", "ai")
      Dir.mkdir_p(cache)
      begin
        config = File.join(home, "config.yaml")
        File.write(config, "value: [private-example")
        File.write(File.join(cache, "example.json.tmp-1"), "unfinished")
        env = {"NOIR_HOME" => home, "NOIR_CACHE_DISABLE" => "0"}
        result = run_noir(["doctor"], env: env)
        result.exit_code.should eq(1)
        result.stdout.should contain("[FAIL] Config")
        result.stdout.should contain("noir cache info")
        (result.stdout + result.stderr).should_not contain("private-example")
        File.read(config).should eq("value: [private-example")

        File.write(config, "{}")
        env["NOIR_CACHE_DISABLE"] = "1"
        skipped = run_noir(["doctor"], env: env)
        skipped.exit_code.should eq(0)
        skipped.stdout.should contain("[SKIP] Cache")
      ensure
        FileUtils.rm_rf(home)
      end
    end

    it "rejects unexpected arguments before running checks" do
      result = run_noir(%w[doctor extra])
      result.exit_code.should eq(1)
      result.stdout.should be_empty
      result.stderr.should contain("Unexpected argument")
    end
  end

  describe "rules update failure" do
    it "suggests --debug unless --debug already printed the cause" do
      home = File.join(Dir.tempdir, "noir-rules-#{Random.new.hex(8)}")
      rules = File.join(home, "passive_rules")
      Dir.mkdir_p(rules)
      begin
        # Nonempty, so the initial clone is skipped, but with no `.git` or
        # `.revision`, so the update check fails without the network.
        File.write(File.join(rules, "README"), "")
        env = {"NOIR_HOME" => home}

        [[] of String, ["-v"], ["--verbose"]].each do |flags|
          result = run_noir(["--no-color", "rules", "update"] + flags, env: env)
          result.exit_code.should eq(1)
          result.stdout.should be_empty
          result.stderr.should contain("Re-run `noir rules update --debug` for details.")
          result.stderr.should_not contain("See the diagnostics above.")
          result.stderr.should_not contain("No revision file found")
        end

        result = run_noir(["--no-color", "rules", "update", "--debug"], env: env)
        result.exit_code.should eq(1)
        result.stderr.should contain("No revision file found")
        result.stderr.should contain("See the diagnostics above.")
        result.stderr.should_not contain("Re-run `noir rules update --debug`")
      ensure
        FileUtils.rm_rf(home)
      end
    end
  end

  describe "config" do
    it "rejects --config-file with no value instead of using the default file" do
      result = run_noir(["config", "path", "--config-file"])
      result.stdout.should be_empty
      result.stderr.should contain("--config-file requires an argument.")
      result.exit_code.should eq(1)
    end

    it "expands a leading ~ in --config-file" do
      result = run_noir(["config", "path", "--config-file=~/noir-spec-nope.yaml"])
      result.stdout.strip.should eq(File.join(Path.home.to_s, "noir-spec-nope.yaml"))
      result.exit_code.should eq(0)
    end

    it "rejects a surplus positional instead of running a different action" do
      result = run_noir(["config", "path", "init"])
      result.stdout.should be_empty
      result.stderr.should contain("Unexpected argument: init")
      result.exit_code.should eq(1)
    end

    it "rejects an unknown flag" do
      result = run_noir(["config", "show", "--bogus-flag"])
      result.stdout.should be_empty
      result.stderr.should contain("Unknown option: --bogus-flag")
      result.exit_code.should eq(1)
    end

    it "names the missing terminal first when not on a TTY, whatever the editor" do
      home = File.join(Dir.tempdir, "noir-cfg-editor-#{Random.new.hex(4)}")
      Dir.mkdir_p(home)
      begin
        ["/no/such/ed", %(vi ")].each do |editor|
          result = run_noir(["config", "edit"], env: {"NOIR_HOME" => home, "VISUAL" => editor})
          result.stderr.should contain("needs an interactive terminal")
          result.exit_code.should eq(1)
        end
      ensure
        FileUtils.rm_rf(home)
      end
    end

    it "shows a config file holding invalid UTF-8 instead of crashing" do
      home = File.join(Dir.tempdir, "noir-cfg-utf8-#{Random.new.hex(4)}")
      Dir.mkdir_p(home)
      File.write(File.join(home, "config.yaml"), Bytes[0x62, 0x3a, 0x20, 0xff, 0xfe, 0x0a])
      begin
        result = run_noir(["config", "show"], env: {"NOIR_HOME" => home})
        result.stderr.should_not contain("Unhandled exception")
        result.stdout.should start_with("b: ")
        result.exit_code.should eq(0)
      ensure
        FileUtils.rm_rf(home)
      end
    end

    it "rejects a directory at the default config path for show and init" do
      home = File.join(Dir.tempdir, "noir-cfg-dir-#{Random.new.hex(4)}")
      Dir.mkdir_p(File.join(home, "config.yaml"))
      begin
        %w[show init].each do |action|
          result = run_noir(["config", action], env: {"NOIR_HOME" => home})
          result.stdout.should be_empty
          result.stderr.should_not contain("Unhandled exception")
          result.stderr.should contain("is a directory, not a file")
          result.exit_code.should eq(1)
        end
      ensure
        FileUtils.rm_rf(home)
      end
    end

    {% unless flag?(:windows) %}
      it "reports an unreadable config file instead of crashing" do
        home = File.join(Dir.tempdir, "noir-cfg-unreadable-#{Random.new.hex(4)}")
        path = File.join(home, "config.yaml")
        Dir.mkdir_p(home)
        File.write(path, "base: .\n")
        File.chmod(path, 0o000)
        begin
          # root reads through mode 000; nothing to assert there.
          next if File::Info.readable?(path)
          result = run_noir(["config", "show"], env: {"NOIR_HOME" => home})
          result.stderr.should_not contain("Unhandled exception")
          result.stderr.should contain("Cannot read config file")
          result.exit_code.should eq(1)
        ensure
          File.chmod(path, 0o600)
          FileUtils.rm_rf(home)
        end
      end
    {% end %}
  end

  describe "completion" do
    it "rejects a second shell instead of emitting only the first" do
      result = run_noir(["completion", "zsh", "bash"])
      result.stdout.should be_empty
      result.stderr.should contain("Unexpected argument: bash")
      result.exit_code.should eq(1)
    end

    it "still emits a single requested script on stdout" do
      result = run_noir(["completion", "zsh"])
      result.stdout.should contain("#compdef noir")
      result.stderr.should be_empty
      result.exit_code.should eq(0)
    end
  end

  describe "scan" do
    it "reports an XML skip in both modes and exits 2 only with --strict" do
      dir = File.tempname("noir-xml-skip")
      Dir.mkdir(dir)
      begin
        File.write(File.join(dir, "AndroidManifest.xml"), %(<manifest package="a" package="b"/>))
        args = ["scan", dir, "-f", "json", "--no-log"]
        [{args, 0}, {args + ["--strict"], 2}].each do |command, expected|
          result = run_noir(command)
          result.exit_code.should eq(expected)
          errors = JSON.parse(result.stdout)["errors"].as_a
          errors.map(&.["tech"].as_s).should eq(["android"])
          errors.first["message"].as_s.should contain("AndroidManifest.xml")
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    # Windows hands argv over as UTF-16, so invalid bytes arrive as U+FFFD
    # and a non-UTF-8 argument can't reach noir there.
    {% unless flag?(:win32) %}
      it "rejects a non-UTF-8 argument instead of crashing in a regex" do
        bad = String.new(Bytes[0xff, 0xfe])
        [["--pvalue", bad], ["-u", "http://#{bad}"]].each do |flag|
          result = run_noir(["scan", FIXTURE, "-f", "json", "--no-log"] + flag)
          result.stdout.should be_empty
          result.stderr.should_not contain("Unhandled exception")
          result.stderr.should contain("not valid UTF-8")
          result.exit_code.should eq(1)
        end
      end
    {% end %}

    it "rejects a -u/--url with no host" do
      result = run_noir(["scan", FIXTURE, "-u", "http://", "-f", "json", "--no-log"])
      result.stdout.should be_empty
      result.stderr.should contain("has no host")
      result.exit_code.should eq(1)
    end

    it "rejects a -u/--url whose authority holds whitespace" do
      result = run_noir(["scan", FIXTURE, "-u", "not a url", "-f", "json", "--no-log"])
      result.stdout.should be_empty
      result.stderr.should contain("whitespace or control characters")
      result.exit_code.should eq(1)
    end

    it "rejects an --exclude-path glob that would silently match nothing" do
      # `z[b` and `a[b` are the same malformation. The validator used to
      # probe them with `File.match?(pattern, "noir")`, and Crystal's
      # matcher stops at the first literal that does not match its subject:
      # `a[b` reached the unterminated `[` and raised, `z[b` did not and
      # sailed through to exclude nothing at all. Which one a user got
      # depended on the first character of their pattern.
      {"*.{rb", "{", "", "  ", "a[b", "z[b", "[", "src/[a-z"}.each do |pattern|
        result = run_noir(["scan", FIXTURE, "--exclude-path", pattern, "-f", "json", "--no-log"])
        result.stdout.should be_empty
        result.stderr.should contain("--exclude-path")
        result.exit_code.should eq(1)
      end
    end

    # A brace group with a comma in it (`*.{rb,py}`) is not expressible
    # here — the flag splits its value on `,` before a pattern is parsed —
    # so the single-branch form is what these assert.
    it "still accepts the character classes and brace groups that are valid" do
      {"[]]", "[^a-z]*.rb", "src/[a-z]*.go", "*.{rb}", "**/vendor/**"}.each do |pattern|
        result = run_noir(["scan", FIXTURE, "--exclude-path", pattern, "-f", "json", "--no-log"])
        result.stderr.should_not contain("invalid glob pattern")
        result.exit_code.should eq(0)
      end
    end

    # A tech flag given nothing is stored as `""` — indistinguishable, in
    # the options hash, from the flag never being typed. `--only-techs ""`
    # therefore asked to restrict the scan and silently widened it back to
    # every technology, which is what a CI job passing `--only-techs
    # "$TECHS"` gets when `$TECHS` is unset. `--only-techs ,` went the other
    # way: no detector ran, zero endpoints, exit 0, no word about why.
    it "rejects a tech flag that names no technology" do
      {
        {"--only-techs", ""}, {"--only-techs", "  "}, {"--only-techs", ","},
        {"--exclude-techs", ""}, {"--exclude-techs", ",,"},
        {"-t", ""}, {"--techs", " "},
      }.each do |(flag, value)|
        result = run_noir(["scan", FIXTURE, flag, value, "-f", "json", "--no-log"])
        result.stdout.should be_empty
        result.stderr.should contain(flag == "-t" ? "--techs" : flag)
        result.exit_code.should eq(1)
      end

      result = run_noir(["scan", FIXTURE, "--only-techs=", "-f", "json", "--no-log"])
      result.stdout.should be_empty
      result.stderr.should contain("--only-techs")
      result.exit_code.should eq(1)
    end

    it "still fails a CLI-typed --status-codes without a URL" do
      result = run_noir(["scan", FIXTURE, "--status-codes", "-f", "json", "--no-log"])
      result.stdout.should be_empty
      result.stderr.should contain("--status-codes needs a target URL")
      result.exit_code.should eq(1)
    end

    it "hides proxy credentials in --probe-via errors" do
      # CI logs keep stderr. The proxy may carry credentials in its authority
      # or query, so use a fixed example in validation errors.
      {
        {"http://proxy:proxy-leak-check@127.0.0.1:8080", "--probe-via needs a target URL"},
        {"http://proxy:proxy-leak-check@burp.local", "--probe-via needs an explicit proxy port"},
        {"http://[::1]:8080?token=proxy-leak-check", "--probe-via needs a target URL"},
        {"http://[::1]?token=proxy-leak-check", "--probe-via needs an explicit proxy port"},
      }.each do |(proxy, message)|
        result = run_noir(["scan", FIXTURE, "--probe-via", proxy, "-f", "json", "--no-log"])
        result.stdout.should be_empty
        result.stderr.should contain(message)
        result.stderr.should_not contain("proxy-leak-check")
        result.stderr.should contain("--probe-via http://127.0.0.1:8080")
        result.exit_code.should eq(1)
      end
    end

    it "warns and carries on when the URL-dependent value came from a config file" do
      # `status_codes:` is a documented config key, so enforcing the URL
      # dependency after the merge made a plain `noir scan ./app` die,
      # blaming a flag the user never typed.
      config = File.tempfile("noir-cli-spec", ".yaml") do |file|
        file.puts "status_codes: true"
      end

      begin
        result = run_noir(["scan", FIXTURE, "--config-file", config.path, "-f", "json", "--no-log"])
        result.stderr.should contain("config key `status_codes`")
        result.exit_code.should eq(0)
        # The warning belongs on stderr — stdout must stay byte-parseable.
        JSON.parse(result.stdout)["endpoints"].as_a.empty?.should be_false
      ensure
        config.delete
      end
    end

    it "treats everything after `--` as a path, flag-shaped or not" do
      # Crystal's OptionParser drops the `--` and leaves the tail in place,
      # which erased the boundary: the positional loop skipped every
      # leftover starting with `-`, so a flag typed after `--` vanished and
      # its value was promoted to a base path.
      result = run_noir(["scan", "--", FIXTURE, "-f", "json"])
      result.stdout.should be_empty
      result.stderr.should contain("Base path does not exist: -f")
      result.exit_code.should eq(1)
    end

    it "scans a directory whose name starts with a dash when given after `--`" do
      dir = File.join(Dir.tempdir, "-noir-dash-#{Random.rand(100_000)}")
      Dir.mkdir_p(dir)
      begin
        result = run_noir(["scan", "-f", "json", "--no-log", "--", dir])
        result.exit_code.should eq(0)
        JSON.parse(result.stdout)["endpoints"].as_a.empty?.should be_true
      ensure
        Dir.delete(dir) if Dir.exists?(dir)
      end
    end

    it "names an empty base path instead of reporting a blank one as missing" do
      result = run_noir(["scan", ""])
      result.stderr.should contain("Base path is empty")
      result.exit_code.should eq(1)
    end

    it "reports a --config-file that is a directory instead of crashing" do
      # `File.exists?` is true for a directory and the `File.read` that
      # followed it sat outside ConfigInitializer's YAML rescue, so this
      # printed a raw Crystal backtrace before CliValidation's one-liner.
      result = run_noir(["scan", FIXTURE, "--config-file", Dir.tempdir, "-f", "json", "--no-log"])
      result.stdout.should be_empty
      result.stderr.should_not contain("Unhandled exception")
      result.stderr.should contain("--config-file is not a file")
      result.exit_code.should eq(1)
    end

    it "leaves a well-formed scan untouched" do
      result = run_noir(["scan", FIXTURE, "-u", "http://localhost:3000", "-f", "json", "--no-log"])
      result.stderr.should be_empty
      result.exit_code.should eq(0)
      urls = JSON.parse(result.stdout)["endpoints"].as_a.map(&.["url"].as_s)
      urls.empty?.should be_false
      urls.all?(&.starts_with?("http://localhost:3000/")).should be_true
    end

    it "strips a -u/--url suffix from the earlier of `?` and `#`" do
      # A `||` short-circuit skipped the `#` lookup whenever a `?` was
      # present, so `/#frag?x=1` was cut at the `?` and kept `#frag`.
      {"http://localhost:3000/#frag?x=1", "http://localhost:3000/?x=1#frag"}.each do |url|
        result = run_noir(["scan", FIXTURE, "-u", url, "-f", "json", "--no-log"])
        result.exit_code.should eq(0)
        urls = JSON.parse(result.stdout)["endpoints"].as_a.map(&.["url"].as_s)
        urls.empty?.should be_false
        urls.none?(&.includes?("#")).should be_true
        urls.all?(&.starts_with?("http://localhost:3000/")).should be_true
      end
    end
  end

  describe "stdout purity" do
    it "keeps a third-party warning out of the report stream" do
      dir = File.join(Dir.tempdir, "noir-stdout-purity-#{Random.rand(100_000)}")
      Dir.mkdir_p(dir)
      begin
        File.write(File.join(dir, "capture.har"), BAD_TIMESTAMP_HAR)
        result = run_noir(["scan", dir, "-f", "json", "--no-log"])

        result.exit_code.should eq(0)
        # The whole point: stdout parses, and it is the report.
        JSON.parse(result.stdout)["endpoints"].as_a
          .map(&.["url"].as_s)
          .should contain("https://www.example.com/api/users")
        # ...and the diagnostic is not lost, it moved to the other stream.
        result.stderr.should contain("Unable to parse timestamp")
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "diff mode with a format it cannot render" do
    # Diff mode only implements plain/json/yaml/toml. Any other `-f` falls
    # back to the decorated text diff, and the notice saying so used to go
    # through the progress logger — which `--no-log` silences wholesale.
    # That is exactly backwards: `--no-log -f sarif -o report.sarif` in CI
    # is the run that most needs to hear it, and it was the one run that
    # could not. The warning now takes the same always-visible STDERR path
    # as the other "your flag was ignored" notices.
    it "warns on stderr even under --no-log" do
      result = run_noir(["scan", FIXTURE, "--diff-path", DIFF_FIXTURE,
                         "--no-color", "--no-log", "-f", "oas3"])
      result.stderr.should contain("diff mode does not support -f oas3")
      result.stdout.should_not contain("\"openapi\"")
    end

    it "stays quiet for a format diff mode does implement" do
      result = run_noir(["scan", FIXTURE, "--diff-path", DIFF_FIXTURE,
                         "--no-color", "--no-log", "-f", "json"])
      result.stderr.should_not contain("does not support")
      JSON.parse(result.stdout)["added"].as_a.should_not be_nil
    end
  end

  describe "diff mode against a git revision" do
    # `--diff-ref` checks REF out into a scratch directory and scans it as the
    # old side. The route is added in the second commit, so diffing the
    # working tree against HEAD~1 names it as added and nothing else.
    it "reports what changed since REF and cleans up its checkout" do
      repo = File.tempname("noir-diff-ref-spec-")
      git = ->(args : Array(String)) do
        Process.run("git", args: ["-C", repo, "-c", "user.email=spec@noir", "-c", "user.name=spec",
                                  "-c", "commit.gpgsign=false"] + args).success?.should be_true
      end
      begin
        Dir.mkdir(repo)
        FileUtils.cp_r(FIXTURE, File.join(repo, "app"))
        git.call(["init", "-q"])
        git.call(["add", "-A"])
        git.call(["commit", "-q", "-m", "base"])
        routes = File.join(repo, "app", "app.rb")
        File.write(routes, File.read(routes) + "\npost '/diff-ref-added' do\nend\n")
        git.call(["commit", "-q", "-am", "add route"])

        # A private TMPDIR, so "nothing left behind" is not a count over a
        # directory other runs (and other specs) write to as well.
        tmp = File.join(repo, ".tmp")
        Dir.mkdir(tmp)
        result = run_noir(["scan", File.join(repo, "app"), "--diff-ref", "HEAD~1",
                           "--no-color", "--no-log", "-f", "json"], env: {"TMPDIR" => tmp})
        result.exit_code.should eq(0)
        diff = JSON.parse(result.stdout)
        diff["added"].as_a.map(&.["url"].as_s).should eq(["/diff-ref-added"])
        diff["removed"].as_a.should be_empty
        Dir.children(tmp).should be_empty
      ensure
        FileUtils.rm_rf(repo)
      end
    end

    it "reports candidate callers from the baseline without changing the diff gate" do
      root = File.join(REPO_ROOT, "spec/functional_test/fixtures/consumer_impact")
      args = ["scan", File.join(root, "after"), "--diff-path", File.join(root, "before"), "--no-log", "-f", "json"]
      plain = run_noir(args)
      plain.exit_code.should eq(0)
      result = run_noir(args + ["--diff-impact"])
      result.exit_code.should eq(0)
      report = JSON.parse(result.stdout)
      report["changes"].should eq(JSON.parse(plain.stdout)["changes"])
      rows = report["consumer_impact"].as_a
      rows.map(&.["change"].as_s).sort!.should eq(["breaking", "removed"])
      rows.each do |row|
        row["candidate_callers"]["web"][0]["path"].as_s.should end_with("/before/web/app.js")
      end
      report["removed"][0]["ai_context"]?.should be_nil
      gated = run_noir(args + %w[--diff-impact --fail-on breaking])
      gated.exit_code.should eq(3)
      JSON.parse(gated.stdout)["consumer_impact"].should eq(report["consumer_impact"])

      filtered = run_noir(args + %w[--diff-impact --ai-context=guards])
      filtered.exit_code.should eq(0)
      JSON.parse(filtered.stdout)["consumer_impact"].as_a.each do |row|
        row["evidence"].should eq("unavailable")
      end
    end

    it "resolves CODEOWNERS opt-in across scan, nested --diff-ref, and saved noir diff reports" do
      repo = File.tempname("noir-codeowners-cli-")
      git = ->(args : Array(String)) do
        Process.run("git", args: ["-C", repo, "-c", "user.email=spec@noir", "-c", "user.name=spec",
                                  "-c", "commit.gpgsign=false"] + args).success?.should be_true
      end
      begin
        Dir.mkdir_p(File.join(repo, ".github"))
        Dir.mkdir_p(File.join(repo, "services", "billing", "unowned"))
        File.write(File.join(repo, ".github", "CODEOWNERS"), <<-CODEOWNERS)
          * @org/default
          /services/billing/ @org/billing-v1 @alice
          /services/billing/legacy.rb @org/legacy-team
          /services/billing/unowned/
          CODEOWNERS
        File.write(File.join(repo, "services", "billing", "Gemfile"), "source 'https://rubygems.org'\ngem 'sinatra'\n")
        File.write(File.join(repo, "services", "billing", "app.rb"), <<-RUBY)
          require 'sinatra'
          get '/invoices' do
            'ok'
          end
          RUBY
        File.write(File.join(repo, "services", "billing", "legacy.rb"), <<-RUBY)
          require 'sinatra'
          delete '/legacy' do
            'old'
          end
          RUBY
        File.write(File.join(repo, "services", "billing", "unowned", "auto.rb"), <<-RUBY)
          require 'sinatra'
          get '/unowned' do
            'auto'
          end
          RUBY

        git.call(["init", "-q"])
        git.call(["add", "-A"])
        git.call(["commit", "-q", "-m", "baseline"])

        nested = File.join(repo, "services", "billing")
        before_json = File.join(repo, "before.json")
        after_json = File.join(repo, "after.json")

        # Save baseline scan report for `noir diff` check later.
        saved_before = run_noir(["scan", nested, "--codeowners", "--no-log", "-f", "json", "-o", before_json])
        saved_before.exit_code.should eq(0)

        # Update CODEOWNERS, remove legacy route, and add a new route.
        File.write(File.join(repo, ".github", "CODEOWNERS"), <<-CODEOWNERS)
          * @org/default
          /services/billing/ @org/billing-v2 @bob
          /services/billing/unowned/
          CODEOWNERS
        File.delete(File.join(repo, "services", "billing", "legacy.rb"))
        File.write(File.join(repo, "services", "billing", "app.rb"), <<-RUBY)
          require 'sinatra'
          get '/invoices' do
            'ok'
          end
          post '/refunds' do
            'new'
          end
          RUBY

        # Opt-in: without --codeowners, no ownership field is emitted.
        opt_out = run_noir(["scan", nested, "--no-log", "-f", "json"])
        opt_out.exit_code.should eq(0)
        JSON.parse(opt_out.stdout)["endpoints"].as_a.each do |ep|
          ep.as_h.has_key?("ownership").should be_false
        end

        # With --codeowners on nested scan root: overlapping patterns, multiple owners, cleared rule.
        scan_result = run_noir(["scan", nested, "--codeowners", "--no-log", "-f", "json", "-o", after_json])
        scan_result.exit_code.should eq(0)
        scan_endpoints = JSON.parse(scan_result.stdout)["endpoints"].as_a
        invoices = scan_endpoints.find! { |ep| ep["url"].as_s == "/invoices" }
        invoices["ownership"][0]["path"].should eq("services/billing/app.rb")
        invoices["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/billing-v2", "@bob"])
        invoices["ownership"][0]["source"].should eq(".github/CODEOWNERS")
        unowned = scan_endpoints.find! { |ep| ep["url"].as_s == "/unowned" }
        unowned.as_h.has_key?("ownership").should be_false

        # --diff-ref HEAD on nested scan root: removed route uses baseline CODEOWNERS.
        diff_json = run_noir(["scan", nested, "--diff-ref", "HEAD", "--codeowners", "--no-log", "-f", "json"])
        diff_json.exit_code.should eq(0)
        diff_doc = JSON.parse(diff_json.stdout)
        added = diff_doc["added"].as_a.find! { |ep| ep["url"].as_s == "/refunds" }
        added["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/billing-v2", "@bob"])
        added["ownership"][0]["path"].should eq("services/billing/app.rb")
        removed = diff_doc["removed"].as_a.find! { |ep| ep["url"].as_s == "/legacy" }
        removed["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/legacy-team"])
        removed["ownership"][0]["path"].should eq("services/billing/legacy.rb")

        diff_md = run_noir(["scan", nested, "--diff-ref", "HEAD", "--codeowners", "--no-log", "-f", "markdown-table"])
        diff_md.exit_code.should eq(0)
        diff_md.stdout.should contain("| Endpoint | Location | Owners |")
        diff_md.stdout.should contain("`@org/billing-v2`, `@bob` (`services/billing/app.rb`)")
        diff_md.stdout.should contain("`@org/legacy-team` (`services/billing/legacy.rb`)")

        # --fail-on exit code is unaffected by --codeowners.
        gated = run_noir(["scan", nested, "--diff-ref", "HEAD", "--codeowners", "--fail-on", "removed", "--no-log", "-f", "json"])
        gated.exit_code.should eq(3)
        JSON.parse(gated.stdout)["removed"][0]["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/legacy-team"])

        # `noir diff` over saved JSON reports preserves baseline ownership too.
        saved_diff = run_noir(["diff", before_json, after_json, "-f", "markdown-table"])
        saved_diff.exit_code.should eq(0)
        saved_diff.stdout.should contain("`@org/billing-v2`, `@bob` (`services/billing/app.rb`)")
        saved_diff.stdout.should contain("`@org/legacy-team` (`services/billing/legacy.rb`)")

        # --diff-path across non-git directories uses each side's own CODEOWNERS.
        old_dir = File.tempname("noir-codeowners-old-")
        new_dir = File.tempname("noir-codeowners-new-")
        begin
          Dir.mkdir_p(old_dir)
          Dir.mkdir_p(new_dir)
          File.write(File.join(old_dir, "CODEOWNERS"), "* @org/old-dir\n")
          File.write(File.join(old_dir, "Gemfile"), "source 'https://rubygems.org'\ngem 'sinatra'\n")
          File.write(File.join(old_dir, "app.rb"), "require 'sinatra'\nget '/v1' do\nend\n")
          File.write(File.join(new_dir, "CODEOWNERS"), "* @org/new-dir\n")
          File.write(File.join(new_dir, "Gemfile"), "source 'https://rubygems.org'\ngem 'sinatra'\n")
          File.write(File.join(new_dir, "app.rb"), "require 'sinatra'\nget '/v2' do\nend\n")

          dir_diff = run_noir(["scan", new_dir, "--diff-path", old_dir, "--codeowners", "--no-log", "-f", "json"])
          dir_diff.exit_code.should eq(0)
          dir_doc = JSON.parse(dir_diff.stdout)
          dir_doc["added"][0]["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/new-dir"])
          dir_doc["removed"][0]["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/old-dir"])
        ensure
          FileUtils.rm_rf(old_dir)
          FileUtils.rm_rf(new_dir)
        end

        # Repository without CODEOWNERS leaves ownership unassigned cleanly even under --strict.
        File.delete(File.join(repo, ".github", "CODEOWNERS"))
        no_owners = run_noir(["scan", nested, "--codeowners", "--strict", "--no-log", "-f", "json"])
        no_owners.exit_code.should eq(0)
        JSON.parse(no_owners.stdout)["endpoints"].as_a.each do |ep|
          ep.as_h.has_key?("ownership").should be_false
        end
      ensure
        FileUtils.rm_rf(repo)
      end
    end

    it "keeps identical CODEOWNERS ownership on added and removed rows when renaming a route in place under --diff-ref HEAD" do
      repo = File.tempname("noir-codeowners-rename-")
      Dir.mkdir_p(repo)
      git = ->(args : Array(String)) do
        Process.run("git", args: ["-C", repo, "-c", "user.name=Noir", "-c", "user.email=noir@example.com",
                                  "-c", "commit.gpgsign=false"] + args).success?.should be_true
      end
      begin
        Dir.mkdir_p(File.join(repo, ".github"))
        Dir.mkdir_p(File.join(repo, "services", "billing"))
        File.write(File.join(repo, ".github", "CODEOWNERS"), <<-CODEOWNERS)
          * @org/default
          /services/billing/ @org/billing @alice
          CODEOWNERS
        File.write(File.join(repo, "services", "billing", "Gemfile"), "source 'https://rubygems.org'\ngem 'sinatra'\n")
        File.write(File.join(repo, "services", "billing", "app.rb"), <<-RUBY)
          require 'sinatra'
          get '/invoices-v1' do
            'ok'
          end
          RUBY

        git.call(["init", "-q"])
        git.call(["add", "-A"])
        git.call(["commit", "-q", "-m", "baseline"])

        # Rename the route in place without touching CODEOWNERS.
        File.write(File.join(repo, "services", "billing", "app.rb"), <<-RUBY)
          require 'sinatra'
          get '/invoices-v2' do
            'ok'
          end
          RUBY

        nested = File.join(repo, "services", "billing")
        diff_json = run_noir(["scan", nested, "--diff-ref", "HEAD", "--codeowners", "--no-log", "-f", "json"])
        diff_json.exit_code.should eq(0)
        doc = JSON.parse(diff_json.stdout)
        added = doc["added"].as_a.find! { |ep| ep["url"].as_s == "/invoices-v2" }
        removed = doc["removed"].as_a.find! { |ep| ep["url"].as_s == "/invoices-v1" }
        added["ownership"].should eq(removed["ownership"])
        added["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/billing", "@alice"])
        added["ownership"][0]["path"].should eq("services/billing/app.rb")

        diff_md = run_noir(["scan", nested, "--diff-ref", "HEAD", "--codeowners", "--no-log", "-f", "markdown-table"])
        diff_md.exit_code.should eq(0)
        expected_cell = "`@org/billing`, `@alice` (`services/billing/app.rb`)"
        diff_md.stdout.scan(expected_cell).size.should eq(2)

        # Wrong-case `.github/codeowners` must not override root `CODEOWNERS` on either side.
        File.delete(File.join(repo, ".github", "CODEOWNERS"))
        File.write(File.join(repo, ".github", "codeowners"), "* @org/wrong-case\n")
        File.write(File.join(repo, "CODEOWNERS"), "/services/billing/ @org/root-billing\n")
        git.call(["add", "-A"])
        git.call(["commit", "-q", "-m", "lowercase github codeowners"])
        File.write(File.join(repo, "services", "billing", "app.rb"), <<-RUBY)
          require 'sinatra'
          get '/invoices-v3' do
            'ok'
          end
          RUBY

        case_diff = run_noir(["scan", nested, "--diff-ref", "HEAD", "--codeowners", "--no-log", "-f", "json"])
        case_diff.exit_code.should eq(0)
        case_doc = JSON.parse(case_diff.stdout)
        case_added = case_doc["added"].as_a.find! { |ep| ep["url"].as_s == "/invoices-v3" }
        case_removed = case_doc["removed"].as_a.find! { |ep| ep["url"].as_s == "/invoices-v2" }
        case_added["ownership"].should eq(case_removed["ownership"])
        case_added["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/root-billing"])
        case_added["ownership"][0]["source"].should eq("CODEOWNERS")
      ensure
        FileUtils.rm_rf(repo)
      end
    end

    {% unless flag?(:windows) %}
      it "keeps --diff-ref HEAD ownership consistent across symlinked scan bases, parent dirs, and CODEOWNERS files" do
        repo = File.tempname("noir-codeowners-symlinks-")
        Dir.mkdir_p(repo)
        git = ->(args : Array(String)) do
          Process.run("git", args: ["-C", repo, "-c", "user.name=Noir", "-c", "user.email=noir@example.com",
                                    "-c", "commit.gpgsign=false"] + args).success?.should be_true
        end
        begin
          Dir.mkdir_p(File.join(repo, ".github"))
          Dir.mkdir_p(File.join(repo, "services", "billing"))
          File.write(File.join(repo, ".github", "CODEOWNERS"), "* @org/default\n/services/billing/ @org/billing\n")
          File.write(File.join(repo, "services", "billing", "Gemfile"), "source 'https://rubygems.org'\ngem 'sinatra'\n")
          File.write(File.join(repo, "services", "billing", "app.rb"), "require 'sinatra'\nget '/v1' do\nend\n")
          File.symlink("services/billing", File.join(repo, "billing"))

          git.call(["init", "-q"])
          git.call(["add", "-A"])
          git.call(["commit", "-q", "-m", "inside-repo symlink base"])

          # 1. Inside-repo symlinked scan base `billing -> services/billing`.
          File.write(File.join(repo, "services", "billing", "app.rb"), "require 'sinatra'\nget '/v2' do\nend\n")
          sym_base = File.join(repo, "billing")
          base_diff = run_noir(["scan", sym_base, "--diff-ref", "HEAD", "--codeowners", "--no-log", "-f", "json"])
          base_diff.exit_code.should eq(0)
          base_doc = JSON.parse(base_diff.stdout)
          base_added = base_doc["added"].as_a.find! { |ep| ep["url"].as_s == "/v2" }
          base_removed = base_doc["removed"].as_a.find! { |ep| ep["url"].as_s == "/v1" }
          base_added["ownership"].should eq(base_removed["ownership"])
          base_added["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/billing"])
          base_added["ownership"][0]["path"].should eq("services/billing/app.rb")

          # 2. Symlinked `.github -> config` parent dir falls through to root `CODEOWNERS` on both sides.
          FileUtils.rm_rf(File.join(repo, ".github"))
          Dir.mkdir_p(File.join(repo, "config"))
          File.write(File.join(repo, "config", "CODEOWNERS"), "* @org/from-config\n")
          File.symlink("config", File.join(repo, ".github"))
          File.write(File.join(repo, "CODEOWNERS"), "/services/billing/ @org/root-billing\n")
          git.call(["add", "-A"])
          git.call(["commit", "-q", "-m", "symlinked github dir"])

          File.write(File.join(repo, "services", "billing", "app.rb"), "require 'sinatra'\nget '/v3' do\nend\n")
          nested = File.join(repo, "services", "billing")
          dir_diff = run_noir(["scan", nested, "--diff-ref", "HEAD", "--codeowners", "--no-log", "-f", "json"])
          dir_diff.exit_code.should eq(0)
          dir_doc = JSON.parse(dir_diff.stdout)
          dir_added = dir_doc["added"].as_a.find! { |ep| ep["url"].as_s == "/v3" }
          dir_removed = dir_doc["removed"].as_a.find! { |ep| ep["url"].as_s == "/v2" }
          dir_added["ownership"].should eq(dir_removed["ownership"])
          dir_added["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/root-billing"])
          dir_added["ownership"][0]["source"].should eq("CODEOWNERS")

          # 3. Tracked `.github/CODEOWNERS` symlink stops lookup on both sides without inheriting root `CODEOWNERS`.
          File.delete(File.join(repo, ".github"))
          Dir.mkdir_p(File.join(repo, ".github"))
          File.symlink("../config/CODEOWNERS", File.join(repo, ".github", "CODEOWNERS"))
          git.call(["add", "-A"])
          git.call(["commit", "-q", "-m", "symlinked github codeowners file"])

          File.write(File.join(repo, "services", "billing", "app.rb"), "require 'sinatra'\nget '/v4' do\nend\n")
          file_diff = run_noir(["scan", nested, "--diff-ref", "HEAD", "--codeowners", "--no-log", "-f", "json"])
          file_diff.exit_code.should eq(0)
          file_doc = JSON.parse(file_diff.stdout)
          file_added = file_doc["added"].as_a.find! { |ep| ep["url"].as_s == "/v4" }
          file_removed = file_doc["removed"].as_a.find! { |ep| ep["url"].as_s == "/v3" }
          file_added.as_h.has_key?("ownership").should be_false
          file_removed.as_h.has_key?("ownership").should be_false
        ensure
          FileUtils.rm_rf(repo)
        end
      end
    {% end %}

    it "writes the schema diff before --fail-on breaking exits 3 for --diff-path" do
      root = File.join(REPO_ROOT, "spec/functional_test/fixtures/specification/oas3_request_diff")
      old = File.join(root, "before")
      new = File.join(root, "after")
      flags = %w[--fail-on breaking --no-color --no-log -f json]
      result = run_noir(["scan", new, "--diff-path", old] + flags)
      result.exit_code.should eq(3)
      result.stderr.should contain("--fail-on matched: 1 breaking")
      JSON.parse(result.stdout)["changes"][0]["schema_changes"][0]["classification"].should eq("breaking")

      compatible = run_noir(["scan", old, "--diff-path", new] + flags)
      compatible.exit_code.should eq(0)
      JSON.parse(compatible.stdout)["changes"][0]["schema_changes"][0]["classification"].should eq("compatible")
    end

    it "gates source-only FastAPI changes with --diff-ref and combined categories" do
      repo = File.tempname("noir-breaking-diff-")
      fixture = File.join(REPO_ROOT, "spec/functional_test/fixtures/python/fastapi_request_diff")
      begin
        Dir.mkdir(repo)
        path = File.join(repo, "main.py")
        FileUtils.cp(File.join(fixture, "before/main.py"), path)
        git = ->(args : Array(String)) do
          Process.run("git", args: ["-C", repo, "-c", "user.email=spec@noir", "-c", "user.name=spec",
                                    "-c", "commit.gpgsign=false"] + args).success?.should be_true
        end
        git.call(["init", "-q"])
        git.call(["add", "main.py"])
        git.call(["commit", "-q", "-m", "base"])
        FileUtils.cp(File.join(fixture, "after/main.py"), path)
        result = run_noir(["scan", repo, "--diff-ref", "HEAD", "--fail-on", "breaking,changed",
                           "--no-color", "--no-log", "-f", "markdown-table"])
        result.exit_code.should eq(3)
        result.stderr.should contain("--fail-on matched: 1 breaking, 1 changed")
        result.stdout.should contain("**breaking** `json: locale (string, optional → string, required)`")
      ensure
        FileUtils.rm_rf(repo)
      end
    end

    it "gives --strict precedence over --fail-on breaking after writing the report" do
      root = File.join(REPO_ROOT, "spec/functional_test/fixtures/python/fastapi_request_diff")
      dir = File.tempname("noir-breaking-empty-rules-")
      begin
        Dir.mkdir(dir)
        File.write(File.join(dir, "README.md"), "No rules")
        result = run_noir(["scan", File.join(root, "after"), "--diff-path", File.join(root, "before"),
                           "--strict", "-P", "--passive-scan-path", dir, "--passive-scan-no-update-check",
                           "--fail-on", "breaking", "--no-log", "-f", "json"])
        result.exit_code.should eq(2)
        report = JSON.parse(result.stdout)
        report["errors"].as_a.should_not be_empty
        report["changes"][0]["schema_changes"][0]["classification"].should eq("breaking")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "keeps unverified changes out of --fail-on breaking" do
      root = File.join(REPO_ROOT, "spec/functional_test/fixtures/specification/oas3_request_diff")
      dir = File.tempname("noir-unverified-diff-")
      begin
        Dir.mkdir(dir)
        spec = File.read(File.join(root, "before/openapi.yaml")).sub("type: string", "description: Language")
        File.write(File.join(dir, "openapi.yaml"), spec)
        result = run_noir(["scan", File.join(root, "before"), "--diff-path", dir, "--fail-on", "breaking",
                           "--no-color", "--no-log", "-f", "json"])
        result.exit_code.should eq(0)
        JSON.parse(result.stdout)["changes"][0]["schema_changes"][0]["classification"].should eq("unverified")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "exits 3 and says why when --fail-on matches" do
      result = run_noir(["scan", FIXTURE, "--diff-path", DIFF_FIXTURE,
                         "--fail-on", "added", "--no-color", "--no-log", "-f", "json"])
      result.exit_code.should eq(3)
      result.stderr.should contain("--fail-on matched:")
      # The report is written before the gate fires.
      JSON.parse(result.stdout)["added"].as_a.should_not be_empty
    end

    it "exits 0 when --fail-on names only categories the diff does not have" do
      result = run_noir(["scan", FIXTURE, "--diff-path", FIXTURE,
                         "--fail-on", "added,removed", "--no-color", "--no-log", "-f", "json"])
      result.exit_code.should eq(0)
      result.stderr.should_not contain("--fail-on matched")
    end

    it "refuses --fail-on without a diff" do
      result = run_noir(["scan", FIXTURE, "--fail-on", "added", "--no-color", "--no-log"])
      result.exit_code.should eq(1)
      result.stderr.should contain("--fail-on needs a diff")
    end

    it "still diffs when the change removed every route" do
      # Nothing left on the new side means no framework to detect, and the
      # no-technologies path used to exit before the diff ran: the removed
      # routes went unreported and `--fail-on removed` passed.
      empty = File.tempname("noir-diff-empty-")
      Dir.mkdir(empty)
      begin
        result = run_noir(["scan", empty, "--diff-path", FIXTURE, "--fail-on", "removed",
                           "--no-color", "--no-log", "-f", "json"])
        result.exit_code.should eq(3)
        JSON.parse(result.stdout)["removed"].as_a.should_not be_empty
      ensure
        FileUtils.rm_rf(empty)
      end
    end

    # The old side is detection-only. Its endpoints were status-probed too,
    # and every removed route answers 404 on the live target, so
    # `--exclude-codes 404` hid the whole removed list.
    it "does not status-probe or --exclude-codes the old side" do
      server = HTTP::Server.new(&.response.status_code=(404))
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      Fiber.yield
      begin
        result = run_noir(["scan", FIXTURE, "--diff-path", DIFF_FIXTURE, "--exclude-codes", "404",
                           "-u", "http://127.0.0.1:#{address.port}", "--no-color", "--no-log", "-f", "json"])
        JSON.parse(result.stdout)["removed"].as_a.should_not be_empty
      ensure
        server.close
      end
    end

    # The new side still drops 404s; a route present on both sides that
    # 404s live was then reported as removed although the code keeps it.
    it "does not report a route still in the code as removed when it is excluded by status" do
      server = HTTP::Server.new(&.response.status_code=(404))
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      Fiber.yield
      begin
        result = run_noir(["scan", FIXTURE, "--diff-path", FIXTURE, "--exclude-codes", "404",
                           "-u", "http://127.0.0.1:#{address.port}", "--no-color", "--no-log", "-f", "json"])
        JSON.parse(result.stdout)["removed"].as_a.should be_empty
      ensure
        server.close
      end
    end

    it "refuses --diff-ref together with --diff-path" do
      result = run_noir(["scan", FIXTURE, "--diff-ref", "HEAD", "--diff-path", DIFF_FIXTURE,
                         "--no-color", "--no-log"])
      result.exit_code.should eq(1)
      result.stderr.should contain("pass one")
    end
  end

  describe "noir diff over saved reports" do
    quiet = %w[--no-color --no-log]
    fastapi = File.join(REPO_ROOT, "spec/functional_test/fixtures/python/fastapi_request_diff")
    oas3 = File.join(REPO_ROOT, "spec/functional_test/fixtures/specification/oas3_request_diff")
    pairs = [
      {DIFF_FIXTURE, FIXTURE},
      {File.join(fastapi, "before"), File.join(fastapi, "after")},
      {File.join(oas3, "before"), File.join(oas3, "after")},
    ]

    # Two complete snapshots, one per side, as a CI job would archive them.
    saved_pair = ->(old : String, new : String, dir : String) do
      {old, new}.map_with_index do |base, index|
        path = File.join(dir, "#{index}.json")
        run_noir(["scan", base, "-T", "-f", "json", "-o", path] + quiet).exit_code.should eq(0)
        path
      end
    end

    it "reports what a direct diff of the same fixture directories reports" do
      dir = File.tempname("noir-diff-saved-")
      Dir.mkdir(dir)
      begin
        pairs.each do |(old, new)|
          before, after = saved_pair.call(old, new, dir)
          %w[json markdown-table].each do |format|
            direct = run_noir(["scan", new, "--diff-path", old, "-T", "-f", format] + quiet)
            saved = run_noir(["diff", before, after, "-f", format] + quiet)
            saved.exit_code.should eq(0)
            saved.stderr.should be_empty
            saved.stdout.should eq(direct.stdout)
          end
          direct = run_noir(["scan", new, "--diff-path", old, "-T", "--fail-on", "breaking,removed,added", "-f", "json"] + quiet)
          saved = run_noir(["diff", before, after, "--fail-on", "breaking,removed,added", "-f", "json"] + quiet)
          {saved.exit_code, saved.stderr}.should eq({direct.exit_code, direct.stderr})
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "finds nothing between a report and itself" do
      dir = File.tempname("noir-diff-self-")
      Dir.mkdir(dir)
      begin
        # Several handlers share GET /gate/reset and differ by request conditions.
        spring = File.join(REPO_ROOT, "spec/functional_test/fixtures/java/spring_dedup_attribution")
        report = File.join(dir, "spring.json")
        run_noir(["scan", spring, "-T", "-f", "json", "-o", report] + quiet).exit_code.should eq(0)
        JSON.parse(File.read(report))["endpoints"].as_a.count { |e| e["url"] == "/gate/reset" }.should be > 1
        result = run_noir(["diff", report, report, "--fail-on", Noir::DiffGate::CATEGORIES.join(",")] + quiet)
        result.exit_code.should eq(0)
        result.stdout.should eq("No endpoint was added, removed or changed.\n")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "names the incomplete input and lets --strict win over --fail-on" do
      dir = File.tempname("noir-diff-errors-")
      Dir.mkdir(dir)
      begin
        before = File.join(dir, "before.json")
        after = File.join(dir, "after.json")
        File.write(before, %({"schema_version": 1, "endpoints": [], "errors": [{"tech": "go_gin", "message": "analyzer raised"}]}))
        File.write(after, {schema_version: 1, endpoints: [Endpoint.new("/new", "GET")], errors: [] of String}.to_json)
        result = run_noir(["diff", before, after, "-f", "json", "--fail-on", "added"] + quiet)
        result.exit_code.should eq(3)
        result.stderr.should contain("WARNING: #{before} records 1 analyzer error")
        JSON.parse(result.stdout)["errors"].should eq(JSON.parse(%([{"tech": "go_gin", "message": "#{before}: analyzer raised"}])))

        strict = run_noir(["diff", before, after, "-f", "json", "--fail-on", "added", "--strict"] + quiet)
        strict.exit_code.should eq(2)
        JSON.parse(strict.stdout)["added"].as_a.size.should eq(1)

        # Releases that predate `errors` cannot vouch for their scan either.
        File.write(before, %({"endpoints": []}))
        unknown = run_noir(["diff", before, before, "--strict"] + quiet)
        unknown.exit_code.should eq(2)
        unknown.stderr.should contain("does not record analyzer errors")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "refuses input it cannot compare, and says why" do
      dir = File.tempname("noir-diff-refuse-")
      Dir.mkdir(dir)
      begin
        good = File.join(dir, "good.json")
        File.write(good, %({"schema_version": 1, "endpoints": [], "errors": []}))
        {
          %({"schema_version": 99, "endpoints": []})                    => "uses report schema version 99, and this noir reads version 1",
          %({"added": [], "removed": [], "changed": [], "changes": []}) => "is a diff report",
          %({"url": "/a", "method": "GET"})                             => "has no `endpoints` field",
        }.each do |text, message|
          bad = File.join(dir, "bad.json")
          File.write(bad, text)
          result = run_noir(["diff", good, bad] + quiet)
          result.exit_code.should eq(1)
          result.stdout.should be_empty
          result.stderr.should contain(message)
        end
        run_noir(["diff", good] + quiet).stderr.should contain("noir diff takes two reports")
        run_noir(["diff", good, good, "-f", "oas3"] + quiet).stderr.should contain("unknown format \"oas3\"")
        run_noir(["diff", good, good, "--fail-on", "nope"] + quiet).stderr.should contain("unknown --fail-on nope")
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  # `query` used to hand the diff flags to the scan and drop them, so the
  # whole surface came back as if it were the diff.
  describe "query over a diff" do
    it "uses each revision's gateway rules for live and saved diff queries" do
      base = File.tempname("noir-query-gateway-diff-")
      old = File.join(base, "old")
      current = File.join(base, "current")
      begin
        {old => {"/retired", "/current"}, current => {"/current", "/retired"}}.each do |side, (prefix, other)|
          Dir.mkdir_p(side)
          File.write(File.join(side, "Gemfile"), "source 'https://rubygems.org'\ngem 'sinatra'\n")
          File.write(File.join(side, "app.rb"), <<-RUBY)
            require 'sinatra'
            get '#{prefix}/covered' do
            end
            get '#{other}/uncovered' do
            end
            get '/stable/unchanged-gateway-#{File.basename(side)}' do
            end
            get '/current/changed' do
              #{side == current ? "params[:page]" : ":ok"}
            end
            RUBY
          File.write(File.join(side, "nginx.conf"), <<-NGINX)
            server {
              listen 80;
              location #{prefix}/ {
                proxy_pass http://app;
              }
              location /stable/ {
                proxy_pass http://app;
              }
            }
            NGINX
        end
        live = [current, "--diff-path", old, "--no-color", "--no-log"]
        filters = ["--seen-in", "code", "--change", "added,removed", "-f", "json"]
        query = ->(source : Array(String), filter : String) do
          result = run_noir(["query", filter] + filters + source)
          result.exit_code.should eq(0), result.stderr
          JSON.parse(result.stdout).as_a.map(&.["url"].as_s).sort!
        end
        query.call(live, "--behind-gateway").should eq(%w[/current/covered /retired/covered /stable/unchanged-gateway-current /stable/unchanged-gateway-old])
        query.call(live, "--not-behind-gateway").should eq(%w[/current/uncovered /retired/uncovered])

        diff = run_noir(["scan", "-f", "json"] + live)
        diff.exit_code.should eq(0), diff.stderr
        report = File.join(base, "diff.json")
        File.write(report, diff.stdout)
        query.call(["--from", report], "--behind-gateway").should eq(%w[/current/covered /retired/covered])
        saved = run_noir(["query", "--behind-gateway", "--from", report] + filters)
        saved.stderr.should contain("gateway coverage in a saved diff uses only the rules recorded on each side")
        changed = run_noir(%w[query --behind-gateway --seen-in code --change changed -f json --from] + [report])
        changed.exit_code.should eq(0), changed.stderr
        JSON.parse(changed.stdout).as_a.map(&.["url"].as_s).should eq(["/current/changed"])
      ensure
        FileUtils.rm_rf(base)
      end
    end

    it "queries only what the diff names and gates with --fail-on-match" do
      removed = run_noir(["query", FIXTURE, "--diff-path", DIFF_FIXTURE, "--change", "removed",
                          "--count", "--fail-on-match", "--no-color", "--no-log"])
      removed.exit_code.should eq(3)
      removed.stdout.strip.to_i.should be > 0
      removed.stderr.should contain("--fail-on-match matched")

      unchanged = run_noir(["query", FIXTURE, "--diff-path", FIXTURE, "--fail-on-match", "--no-color", "--no-log"])
      unchanged.exit_code.should eq(0)
      unchanged.stdout.should be_empty
    end

    it "is a usage error for --change without a diff, and for a diff flag on trace" do
      run_noir(["query", FIXTURE, "--change", "added", "--no-color", "--no-log"]).exit_code.should eq(2)
      trace = run_noir(["trace", "/", FIXTURE, "--diff-path", DIFF_FIXTURE, "--no-color", "--no-log"])
      trace.exit_code.should eq(2)
      trace.stderr.should contain("supported by `noir query`")
      # Scan's gate, ignored here, would pass every match.
      fail_on = run_noir(["query", FIXTURE, "--diff-path", DIFF_FIXTURE, "--fail-on", "added", "--no-color", "--no-log"])
      fail_on.exit_code.should eq(2)
      fail_on.stderr.should contain("--fail-on-match")
    end
  end

  it "uses a Traefik PathPrefix for gateway coverage and keeps Path exact" do
    base = File.tempname("noir-query-traefik-")
    begin
      Dir.mkdir(base)
      File.write(File.join(base, "Gemfile"), "source 'https://rubygems.org'\ngem 'sinatra'\n")
      paths = %w[/v1 /v1/users /v1beta /admin /admin/users /book/featured /book/other /excluded/users /literal/child]
      File.write(File.join(base, "app.rb"), "require 'sinatra'\n" + paths.join { |path| "get '#{path}' do\nend\n" })
      File.write(File.join(base, "dynamic.yml"), <<-TRAEFIK)
        http:
          routers:
            exact-first:
              rule: "Path(`/v1`)"
            api:
              rule: "Host(`api.example.com`) && PathPrefix(`/v1`)"
            admin:
              rule: "Path(`/admin`) && Method(`GET`)"
            narrow:
              rule: "PathPrefix(`/book`) && Path(`/book/featured`)"
            negated:
              rule: "!PathPrefix(`/excluded/`)"
            literal-star:
              rule: "Path(`/literal*`)"
        TRAEFIK
      flags = %w[query --seen-in code --behind-gateway -f json --no-color]
      scan_flags = [base, "--no-color", "--no-log"]
      scan = run_noir(%w[scan -f json] + scan_flags)
      scan.exit_code.should eq(0), scan.stderr
      report = File.join(base, "report.json")
      File.write(report, scan.stdout)
      [scan_flags, ["--from", report]].each do |source|
        result = run_noir(flags + source)
        result.exit_code.should eq(0), result.stderr
        rows = JSON.parse(result.stdout).as_a
        rows.map(&.["url"].as_s).sort!.should eq(%w[/admin /book/featured /v1 /v1/users /v1beta])
        rows.find!(&.["url"].as_s.==("/v1beta"))["via"][0]["kind"].as_s.should eq("gateway_prefix")
      end
    ensure
      FileUtils.rm_rf(base)
    end
  end

  it "uses Envoy forwarding evidence for gateway coverage in live and saved scans" do
    base = File.tempname("noir-query-envoy-")
    begin
      Dir.mkdir(base)
      FileUtils.cp_r(File.join(REPO_ROOT, "spec", "functional_test", "fixtures", "specification", "envoy"), File.join(base, "existing"))
      File.write(File.join(base, "Gemfile"), "source 'https://rubygems.org'\ngem 'sinatra'\n")
      covered = %w[/v1/users-v2 /separated/list /admin /status /api-v2 /folded /mixed /mixed/child].map { |path| {"GET", path} }
      covered << {"POST", "/folded/child"}
      uncovered = %w[/separated-other /status/child / /legacy /local /conditional /conditional/child].map { |path| {"GET", path} }
      uncovered.concat([{"POST", "/admin"}, {"POST", "/mixed/child"}])
      routes = (covered + uncovered).join { |(method, path)| "#{method.downcase} '#{path}' do\nend\n" }
      File.write(File.join(base, "app.rb"), "require 'sinatra'\n" + routes)
      File.write(File.join(base, "regression.yaml"), <<-ENVOY)
        virtual_hosts:
          - name: regression
            domains: ["*"]
            routes:
              - match: {prefix: /folded}
                route: {cluster: app}
              - match:
                  prefix: /mixed
                  headers: [{name: ":method", string_match: {exact: GET}}]
                route: {cluster: app}
              - match: {path: /mixed}
                route: {cluster: app}
              - match: {path: /legacy}
                redirect: {path_redirect: /v1/users}
              - match: {path: /local}
                direct_response: {status: 200}
              - match:
                  prefix: /conditional
                  query_parameters: [{name: enabled, present_match: true}]
                route: {cluster: app}
        ENVOY
      live = [base, "--no-log"]
      scan = run_noir(%w[scan --no-color -f json] + live)
      scan.exit_code.should eq(0), scan.stderr
      report = File.join(base, "scan.json")
      File.write(report, scan.stdout)
      flags = %w[query --seen-in code --no-color -f json]
      [live, ["--from", report]].each do |source|
        {"--behind-gateway" => covered, "--not-behind-gateway" => uncovered}.each do |flag, expected|
          result = run_noir(flags + [flag] + source)
          result.exit_code.should eq(0), result.stderr
          rows = JSON.parse(result.stdout).as_a
          rows.map { |row| {row["method"].as_s, row["url"].as_s} }.sort!.should eq(expected.sort)
          if flag == "--behind-gateway"
            via = rows.find!(&.["url"].as_s.==("/mixed/child"))["via"][0]
            via["kind"].as_s.should eq("gateway_prefix")
            via["name"].as_s.should eq("/mixed")
            File.basename(via["path"].as_s).should eq("regression.yaml")
          end
        end
      end
    ensure
      FileUtils.rm_rf(base)
    end
  end

  it "uses Caddy's case-insensitive string prefixes for gateway coverage" do
    base = File.tempname("noir-query-caddy-")
    begin
      Dir.mkdir(base)
      File.write(File.join(base, "Gemfile"), "source 'https://rubygems.org'\ngem 'sinatra'\n")
      covered = %w[/v1/users /admin/child /api/things /assets /assets/logo /assets-v2 /case/item /status].map { |path| {"GET", path} }
      covered << {"POST", "/api/things"}
      uncovered = %w[/api /v1 /admin /old /case /Casefold /status/child /glob/other].map { |path| {"GET", path} }
      uncovered << {"DELETE", "/api/things"}
      routes = (covered + uncovered).join { |(method, path)| "#{method.downcase} '#{path}' do\nend\n" }
      File.write(File.join(base, "app.rb"), "require 'sinatra'\n" + routes)
      fixture = File.read(File.join(REPO_ROOT, "spec", "functional_test", "fixtures", "specification", "caddy", "Caddyfile"))
      File.write(File.join(base, "Caddyfile"), fixture.rstrip.rchop('}') + <<-CADDY)
            reverse_proxy /assets* localhost:8080
            reverse_proxy /Case/* localhost:8080
            reverse_proxy /Status localhost:8080
            reverse_proxy /glob/*/info localhost:8080
        }
        CADDY
      live = [base, "--no-log"]
      scan = run_noir(%w[scan --no-color -f json] + live)
      scan.exit_code.should eq(0), scan.stderr
      report = File.join(base, "scan.json")
      File.write(report, scan.stdout)
      flags = %w[query --seen-in code --no-color -f json]
      [live, ["--from", report]].each do |source|
        {"--behind-gateway" => covered, "--not-behind-gateway" => uncovered}.each do |flag, expected|
          result = run_noir(flags + [flag] + source)
          result.exit_code.should eq(0), result.stderr
          rows = JSON.parse(result.stdout).as_a
          rows.map { |row| {row["method"].as_s, row["url"].as_s} }.sort!.should eq(expected.sort)
        end
      end
    ensure
      FileUtils.rm_rf(base)
    end
  end

  it "uses declared OpenAPI guard evidence in a report without AI context" do
    fixture = File.join(REPO_ROOT, "spec", "functional_test", "fixtures", "specification", "oas3", "security_schemes")
    report = File.tempname("noir-query-guard-")
    begin
      scan = run_noir(["scan", fixture, "--no-color", "--no-log", "-f", "json"])
      scan.exit_code.should eq(0), scan.stderr
      JSON.parse(scan.stdout)["endpoints"].as_a.none? { |row| row["ai_context"]? }.should be_true
      File.write(report, scan.stdout)
      source = ["--from", report, "--no-color", "-f", "json"]
      guarded = run_noir(["query", "--guard"] + source)
      guarded.exit_code.should eq(0), guarded.stderr
      guarded.stderr.should be_empty
      rows = JSON.parse(guarded.stdout).as_a
      rows.map { |row| {row["method"].as_s, row["url"].as_s} }.sort!.should eq([{"GET", "/items"}, {"GET", "/search"}, {"POST", "/items"}])
      rows.find!(&.["method"].as_s.==("POST"))["guards"][0].as_s.should eq("OAS security BearerAuth")
      open_routes = run_noir(["query", "--no-guard"] + source)
      open_routes.exit_code.should eq(0), open_routes.stderr
      open_routes.stderr.should be_empty
      JSON.parse(open_routes.stdout).as_a.map(&.["url"].as_s).should eq(["/public"])
      gate = run_noir(%w[query --no-guard --url /items --fail-on-match] + source)
      gate.exit_code.should eq(0), gate.stderr
      JSON.parse(gate.stdout).as_a.should be_empty
    ensure
      File.delete?(report)
    end
  end

  describe "broken pipe" do
    # `noir list techs` writes far more than a pipe buffer holds, so a
    # reader that stops early (`| head`) closes the pipe mid-write. Scan's
    # own stdout writes have been guarded for a while, but the thin
    # subcommands write straight to STDOUT — this painted a full Crystal
    # backtrace over the terminal and exited non-zero.
    it "exits quietly when the reader closes the pipe" do
      log = File.tempname("noir-epipe-", ".log")
      begin
        # The brace group sends both noir's stderr and its exit status to
        # `log`, because `$?` after a pipeline in `sh` belongs to `head`.
        # `sh` by name, not `/bin/sh`: on Windows that path is drive-rooted
        # and missing, while Git for Windows puts `sh` on PATH.
        Process.run("sh", args: [
          "-c", "{ \"$0\" list techs; echo \"rc=$?\" >&2; } 2>\"$1\" | head -1 >/dev/null",
          BINARY, log,
        ])
        captured = File.read(log)
        captured.should_not contain("Unhandled exception")
        captured.should contain("rc=0")
      ensure
        File.delete?(log)
      end
    end
  end
end
