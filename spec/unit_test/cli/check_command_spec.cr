require "../../spec_helper"
require "../../../src/cli/commands/check"
require "../../../src/completions"

describe Noir::CLI::CheckCommand do
  it "tests the published policy against each example even without a built CLI" do
    root = "spec/functional_test/fixtures/policy"
    source = File.read("#{root}/policy.yml")
    %w[index.md index.ko.md].each do |page|
      File.read("docs/content/usage/policies/#{page}").should contain("```yaml\n#{source}```")
    end
    rules = Noir::Policy::Document.parse(source)
    {"clean" => [] of String, "warning" => ["warning"], "error" => %w[error warning]}.each do |name, expected|
      options = create_test_options
      options["base"] = YAML::Any.new([YAML::Any.new("#{root}/#{name}")])
      app, old = Noir::CLI::ScanCommand.collect(options)
      old.should be_nil
      result = Noir::Policy::Evaluator.evaluate(rules, app.endpoints, app.openapi_coverage, app.analyzer_failures)
      result.violations.map(&.severity).should eq(expected)
      result.incomplete?.should be_false
      CodeLocator.instance.clear_all
    end
  ensure
    CodeLocator.instance.clear_all
    Noir::SkippedFiles.clear
  end

  it "keeps error precedence over missing evidence and escapes terminal controls" do
    item = Noir::Policy::Finding.new("docs", "error", "GET", "/x\n", "file\e", nil, "reason")
    report = Noir::Policy::Report.new([item], [item], [] of AnalyzerFailure)
    io = IO::Memory.new
    Noir::CLI::CheckCommand.emit(report, "text", io).should eq(3)
    io.to_s.should contain("/x\\x0a (file\\x1b)")
    io.to_s.lines.size.should eq(3)
  end

  it "completes the policy flag in all four shells" do
    Noir::Completions::Bash.script.should contain("--policy")
    Noir::Completions::Fish.script.should contain("__fish_noir_command check' -l policy")
    Noir::Completions::Zsh.script.should contain("--policy=")
    Noir::Completions::Elvish.script.should contain("--policy")
  end
end
