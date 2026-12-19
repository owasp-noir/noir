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

describe "Consumer impact reports" do
  it "groups distinct sites by caller project and escapes Markdown cells" do
    provider = Endpoint.new("/reports|v2", "POST")
    details = provider.details
    details.project = "api|v2"
    provider.details = details
    caller = ServiceEndpoint.new("web|app", "GET", "/ex`port\nrow")
    first = ServiceEdge.new(caller, "path|exact", "web|app.js", 4)
    second = ServiceEdge.new(caller, "path|exact", "web|app.js", 5)
    other = ServiceEdge.new(ServiceEndpoint.new("mobile", "GET", "/summary"), "url_exact")
    provider.called_by.concat([first, first, second, other])
    builder = OutputBuilderDiff.new(create_test_options)
    impact = OutputBuilderDiff::ConsumerImpact.new([provider], evaluated: true)
    result = builder.diff([] of Endpoint, [provider], impact)
    builder.io = IO::Memory.new
    builder.print_json(result, impact)
    rows = JSON.parse(builder.io.to_s)["consumer_impact"].as_a
    rows.size.should eq(1)
    row = rows.first
    row["provider"]["project"].should eq("api|v2")
    row["evidence"].should eq("evaluated")
    row["candidate_callers"]["web|app"].as_a.map(&.["line"].as_i).should eq([4, 5])
    row["candidate_callers"]["mobile"][0]["matched_by"].should eq("url_exact")

    builder.io = IO::Memory.new
    builder.print_markdown(result, impact)
    text = builder.io.to_s
    text.should contain("### Candidate callers")
    text.should contain("`api\\|v2 · POST /reports\\|v2`")
    text.should contain("`web\\|app` | ``GET /ex`port row``")
    text.should contain("`web\\|app.js:5` | `path\\|exact`")
    text.lines.count(&.includes?("app.js:4")).should eq(1)
    text.should contain("`GET /summary` | - | `url_exact`")
  end

  it "distinguishes unavailable links, zero matches and disabled reporting" do
    provider = Endpoint.new("/archive", "GET")
    details = provider.details
    details.project = "reports"
    provider.details = details
    builder = OutputBuilderDiff.new(create_test_options)
    [true, false].each do |evaluated|
      impact = OutputBuilderDiff::ConsumerImpact.new([provider], evaluated: evaluated)
      result = builder.diff([] of Endpoint, [provider], impact)
      builder.io = IO::Memory.new
      builder.print_json(result, impact)
      row = JSON.parse(builder.io.to_s)["consumer_impact"][0]
      row["candidate_callers"].as_h.should be_empty
      row["evidence"].should eq(evaluated ? "evaluated" : "unavailable")
      builder.io = IO::Memory.new
      builder.print_markdown(result, impact)
      builder.io.to_s.should contain(evaluated ? "No matching callers" : "Baseline service links unavailable")
    end

    plain = builder.diff([] of Endpoint, [provider])
    builder.io = IO::Memory.new
    builder.print_json(plain)
    JSON.parse(builder.io.to_s).as_h.has_key?("consumer_impact").should be_false
    builder.io = IO::Memory.new
    builder.print_markdown(plain)
    builder.io.to_s.should_not contain("Candidate callers")
  end
end
