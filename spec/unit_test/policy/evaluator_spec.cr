require "../../spec_helper"
require "../../../src/policy/evaluator"

private def policy_route(url : String, techs = %w[python_flask]) : Endpoint
  details = Details.new(PathInfo.new("app.py", 7))
  details.technology = techs.first?
  details.technologies = techs
  Endpoint.new(url, "GET", details)
end

private record PolicyDetector, name : String

private def policy_coverage(document = true)
  coverage = Noir::OpenAPICoverage.new
  coverage.select_analyzers([PolicyDetector.new("oas3")], [] of String)
  coverage.record_document("openapi.yml") if document
  coverage
end

describe Noir::Policy::Evaluator do
  rules = Noir::Policy::Document.parse(<<-YAML)
    version: 1
    rules:
      - id: docs
        match: {url: "/public/**"}
        require: {seen_in: openapi}
        severity: error
      - id: version
        match: {url: "/public/**"}
        require: {url: "/public/v[0123456789]/*"}
        severity: warning
    YAML

  it "reports every rule on a route, ignores other routes and orders findings independently of scan order" do
    rows = [policy_route("/public/z"), policy_route("/outside"), policy_route("/public/a"),
            policy_route("/public/v1/a", %w[python_flask oas2]), policy_route("/public/v2/b", %w[python_flask oas3])]
    result = Noir::Policy::Evaluator.evaluate(rules, rows, policy_coverage)
    result.violations.map(&.rule_id).should eq(%w[docs docs version version])
    result.violations.map(&.severity).should eq(%w[error error warning warning])
    result.violations.first.should eq(Noir::Policy::Finding.new("docs", "error", "GET", "/public/a", "app.py", 7, "not seen in openapi"))
    result.incomplete?.should be_false
    Noir::Policy::Evaluator.evaluate(rules, rows.reverse, policy_coverage).to_json.should eq(result.to_json)
  end

  it "distinguishes rules that selected nothing from rules that passed" do
    absent = rules.first.copy_with(id: "absent", selection: Noir::CLI::Inspect::Filters.routes(url: "/other/**"))
    rows = [policy_route("/public/v1/books", %w[python_flask oas3])]
    report = Noir::Policy::Evaluator.evaluate(rules + [absent], rows, policy_coverage)
    report.unmatched_rules.should eq(["absent"])
    report.violations.should be_empty
    report.incomplete?.should be_false
    empty = Noir::Policy::Evaluator.evaluate(rules, [] of Endpoint, nil)
    empty.unmatched_rules.should eq(%w[docs version])
    empty.unevaluated.should be_empty
  end

  it "orders reasons deterministically when two rows have the same route and location" do
    rows = [policy_route("/public/a"), policy_route("/public/a", [] of String)]
    result = Noir::Policy::Evaluator.evaluate(rules, rows, nil)
    result.unevaluated.map(&.reason).uniq!.size.should eq(2)
    Noir::Policy::Evaluator.evaluate(rules, rows.reverse, nil).to_json.should eq(result.to_json)
  end

  it "combines failed requirements without leaking a URL filter into the next rule" do
    both = rules.first.copy_with(id: "both", required_url: "/public/v1/*")
    rows = [policy_route("/public/books")]
    result = Noir::Policy::Evaluator.evaluate([both, rules.first], rows, policy_coverage)
    result.violations.map(&.reason).should eq(["URL must match /public/v1/*, not seen in openapi", "not seen in openapi"])
    result.unmatched_rules.should be_empty
  end

  it "does not substitute other specifications for OpenAPI" do
    rows = [policy_route("/public/v1/books", %w[python_flask grpc])]
    broad = rules.first.copy_with(id: "any-spec", documentation: "spec")
    result = Noir::Policy::Evaluator.evaluate(rules + [broad], rows, policy_coverage)
    result.violations.map(&.rule_id).should eq(["docs"])
    result.unevaluated.should be_empty
  end

  it "distinguishes missing or disabled evidence from an actual violation" do
    rows = [policy_route("/public/books")]
    {nil => "unavailable", Noir::OpenAPICoverage.new => "disabled", policy_coverage(false) => "no OpenAPI documents"}.each do |coverage, reason|
      result = Noir::Policy::Evaluator.evaluate(rules, rows, coverage)
      result.violations.map(&.rule_id).should eq(["version"])
      result.unevaluated.map(&.rule_id).should eq(["docs"])
      result.unevaluated.first.reason.should contain(reason)
      result.incomplete?.should be_true
    end
  end

  it "keeps scan failures and attributes only relevant gaps to documentation" do
    rows = [policy_route("/public/books"), policy_route("/public/v1/a", %w[python_flask oas3])]
    %w[detect oas3].each do |tech|
      failures = [AnalyzerFailure.new(tech, "skipped file")]
      result = Noir::Policy::Evaluator.evaluate(rules, rows, policy_coverage, failures)
      result.scan_errors.should eq(failures)
      result.unevaluated.map(&.reason).should eq(["OpenAPI analysis incomplete"])
      result.violations.map(&.rule_id).should eq(["version"])
    end
    failed = [AnalyzerFailure.new("python_flask", "skipped file")]
    result = Noir::Policy::Evaluator.evaluate(rules, rows, policy_coverage, failed)
    result.unevaluated.should be_empty
    result.incomplete?.should be_true
    result.violations.size.should eq(2)
  end

  it "keeps independent URL failures when documentation cannot be evaluated" do
    both = rules.first.copy_with(required_url: "/public/v1/*")
    result = Noir::Policy::Evaluator.evaluate([both], [Endpoint.new("/public/x", "GET")], policy_coverage)
    result.violations.first.reason.should contain("URL")
    result.unevaluated.first.reason.should contain("technology")
    result.unevaluated.first.path.should be_nil
  end
end
