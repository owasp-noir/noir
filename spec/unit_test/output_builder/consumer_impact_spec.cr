require "../../spec_helper"
require "../../../src/models/noir"

describe OutputBuilderDiff::ConsumerImpact do
  it "uses the provider identity before a breaking edit and skips unverified changes" do
    field = Param.new("locale", "", "json")
    field.required = false
    details = Details.new
    details.project = "api"
    old = Endpoint.new("/reports", "POST", [field], details)
    old.service_variant = "baseline"
    caller = ServiceEdge.new(ServiceEndpoint.new("web", "GET", "/export"), "path_exact")
    old.called_by << caller
    field.required = true
    current = Endpoint.new("/reports", "POST", [field], details)
    current.service_variant = "current"
    builder = OutputBuilderDiff.new(create_test_options)
    impact = OutputBuilderDiff::ConsumerImpact.new([old], evaluated: true)
    builder.diff([current], [old], impact)
    impact.routes.first.provider.variant.should eq("baseline")
    impact.routes.first.candidate_callers["web"].should eq([caller])

    unknown = Endpoint.new("/reports", "POST", [Param.new("locale", "", "json")], details)
    impact = OutputBuilderDiff::ConsumerImpact.new([unknown], evaluated: true)
    builder.diff([current], [unknown], impact)
    impact.routes.should be_empty
  end

  it "finds direct callers of deleted and stricter routes in the old graph only" do
    scan = ->(side : String) do
      options = create_test_options
      path = File.expand_path("../../functional_test/fixtures/consumer_impact/#{side}", __DIR__)
      options["base"] = YAML::Any.new([YAML::Any.new(path)])
      options["ai_context"] = YAML::Any.new(true)
      runner = NoirRunner.new(options)
      runner.detect
      runner.analyze
      runner.analyzer_failures.should be_empty
      runner
    end
    old = scan.call("before")
    current = scan.call("after")
    current.endpoints.flat_map(&.calls).flat_map(&.matches).map(&.endpoint.url).should_not contain("/archive")
    old.endpoints.find! { |endpoint| endpoint.url == "/status" }.called_by.should_not be_empty

    impact = OutputBuilderDiff::ConsumerImpact.new(old.endpoints, evaluated: true)
    result = current.diff(old, impact)
    OutputBuilderDiff.gate_counts(result).should eq(OutputBuilderDiff.gate_counts(current.diff(old)))
    routes = impact.routes.sort_by(&.provider.url)
    routes.map { |route| {route.provider.project, route.provider.url, route.change} }.should eq([
      {"reports", "/archive", "removed"},
      {"reports", "/reports", "breaking"},
    ])
    callers = routes.map(&.candidate_callers.["web"].first)
    callers.map(&.endpoint.url).should eq(["/history", "/export"])
    callers.map(&.matched_by).should eq(["path_exact", "path_exact"])
    callers.map(&.line).should eq([5, 10])
    callers.each { |edge| edge.path.not_nil!.should end_with("/before/web/app.js") }

    reverse = OutputBuilderDiff::ConsumerImpact.new(current.endpoints, evaluated: true)
    old.diff(current, reverse)
    reverse.routes.should be_empty
  ensure
    CodeLocator.instance.clear_all
  end
end
