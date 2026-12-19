require "../../spec_helper"
require "../../../src/models/saved_report"
require "../../../src/output_builder/json"
require "../../../src/output_builder/diff"

private def saved_report_json(endpoints : Array(Endpoint), failures = [] of AnalyzerFailure) : String
  builder = OutputBuilderJson.new(create_test_options)
  builder.io = IO::Memory.new
  builder.analyzer_failures = failures
  builder.print(endpoints)
  builder.io.to_s
end

private def expect_invalid(text : String, message : String)
  expect_raises(Noir::SavedReport::Invalid, message) { Noir::SavedReport.parse(text, "r.json") }
end

# An endpoint with every piece a diff compares: params with a schema, an
# auth tag carrying an access clause, and an origin.
private def guarded_endpoint(required : Bool, role : String) : Endpoint
  details = Details.new(PathInfo.new("app/routes.py", 12))
  details.origins = [Origin.new("python_fastapi", "source", "services/api")]
  locale = Param.new("locale", "en", "json")
  locale.schema = ParamSchema.new("string")
  locale.required = required
  clause = Access::Clause.new([Access::Atom.new(:role, role)], "Depends(require_role)", "app/routes.py", 11)
  endpoint = Endpoint.new("/reports", "POST", [locale], details)
  endpoint.add_tag(Tag.new("auth", "Depends(require_role)", "fastapi_auth", "app/routes.py", 11, [clause]))
  endpoint
end

describe Noir::SavedReport do
  it "reads the endpoints, errors and version of a scan report" do
    report = Noir::SavedReport.parse(saved_report_json([guarded_endpoint(true, "ADMIN")], [AnalyzerFailure.new("go_gin", "boom")]), "r.json")
    report.schema_version.should eq(OutputBuilderJson::SCHEMA_VERSION)
    report.endpoints.map { |endpoint| {endpoint.method, endpoint.url} }.should eq([{"POST", "/reports"}])
    report.errors.map { |failure| {failure.tech, failure.message} }.should eq([{"go_gin", "boom"}])
  end

  it "diffs a saved pair exactly as it diffs the endpoints they were written from" do
    old = [guarded_endpoint(false, "ADMIN"), Endpoint.new("/gone", "GET"), Endpoint.new("/same", "GET")]
    new = [guarded_endpoint(true, "USER"), Endpoint.new("/same", "GET"), Endpoint.new("/fresh", "PUT")]
    builder = OutputBuilderDiff.new(create_test_options)

    direct = builder.diff(new, old)
    before = Noir::SavedReport.parse(saved_report_json(old), "before.json")
    after = Noir::SavedReport.parse(saved_report_json(new), "after.json")
    saved = builder.diff(after.endpoints, before.endpoints)

    saved.to_json.should eq(direct.to_json)
    OutputBuilderDiff.gate_counts(saved).should eq(OutputBuilderDiff.gate_counts(direct))
    # The fixture exercises every gate that reads more than presence.
    OutputBuilderDiff.gate_counts(saved).select { |_, count| count > 0 }.keys.sort!.should eq(
      %w[access-widened added breaking changed removed])
  end

  it "finds nothing between a report and itself" do
    report = Noir::SavedReport.parse(saved_report_json([guarded_endpoint(true, "ADMIN"), Endpoint.new("/a", "GET")]), "r.json")
    result = OutputBuilderDiff.new(create_test_options).diff(report.endpoints, report.endpoints)
    OutputBuilderDiff.gate_counts(result).values.sum.should eq(0)
  end

  # The shape `noir -f json` wrote in v0.22: no `internal`, `kind` or
  # `callees` on an endpoint, and no `errors` in the report.
  it "reads a report from before versioning, filling fields it did not have" do
    text = <<-JSON
      {"endpoints": [{"url": "/a", "method": "GET", "params": [{"name": "q", "value": "", "param_type": "query", "tags": []}],
        "details": {"code_paths": [{"path": "app.py", "line": 3}]}, "protocol": "http", "tags": []}], "passive_results": []}
      JSON
    report = Noir::SavedReport.parse(text, "old.json")
    report.endpoints.map(&.params.map(&.name)).should eq([["q"]])
    current = Endpoint.new("/a", "GET", [Param.new("q", "", "query")], Details.new(PathInfo.new("app.py", 3)))
    result = OutputBuilderDiff.new(create_test_options).diff([current], report.endpoints)
    OutputBuilderDiff.gate_counts(result).values.sum.should eq(0)
    report.schema_version.should be_nil
    report.versioned?.should be_false
    report.errors.should be_empty
    report.recorded_errors.should be_nil
    report.complete?.should be_false
  end

  it "ignores fields it does not know, as an unchanged schema version allows" do
    report = JSON.parse(saved_report_json([Endpoint.new("/a", "GET")]))
    report.as_h["later"] = JSON::Any.new(true)
    report["endpoints"][0].as_h["new_field"] = JSON::Any.new(1_i64)
    Noir::SavedReport.parse(report.to_json, "r.json").endpoints.size.should eq(1)
  end

  it "refuses a newer schema version and says what to do" do
    expect_invalid(%({"schema_version": #{OutputBuilderJson::SCHEMA_VERSION + 1}, "endpoints": []}),
      "r.json: uses report schema version #{OutputBuilderJson::SCHEMA_VERSION + 1}, and this noir reads version #{OutputBuilderJson::SCHEMA_VERSION}. Upgrade noir")
  end

  it "refuses a schema version that is not a positive integer" do
    expect_invalid(%({"schema_version": "1", "endpoints": []}), %(expected `schema_version` to be a positive integer, got "1"))
    expect_invalid(%({"schema_version": 0, "endpoints": []}), "expected `schema_version` to be a positive integer, got 0")
    expect_invalid(%({"schema_version": null, "endpoints": []}), "expected `schema_version` to be a positive integer, got null")
    expect_invalid(%({"schema_version": 99999999999, "endpoints": []}), "uses report schema version 99999999999")
  end

  it "names what is wrong with input that is not a scan report" do
    expect_invalid("not json", "r.json: not a JSON document. noir diff reads `noir scan -f json` reports")
    expect_invalid(%({"url": "/a", "method": "GET"}\n{"url": "/b", "method": "GET"}), "JSONL streams are not supported")
    expect_invalid(%([1]), "r.json: expected a JSON object")
    expect_invalid(%({"added": [], "removed": [], "changed": [], "changes": []}), "r.json: is a diff report")
    expect_invalid(%({"passive_results": []}), "r.json: has no `endpoints` field")
    expect_invalid(%({"endpoints": {}}), "expected `endpoints` to be an array")
    expect_invalid(%({"endpoints": [{"url": "/a"}]}), "expected `endpoints[0]` to be an endpoint with a string `url` and `method`")
    expect_invalid(%({"endpoints": [{"url": "/a", "method": "GET", "params": "x"}]}), "r.json: `endpoints[0]`")
    # Version 1 always writes these, so a versioned report without one is cut or edited.
    expect_invalid(%({"schema_version": 1, "endpoints": [{"url": "/a", "method": "GET"}]}), "r.json: `endpoints[0]` Missing JSON attribute")
    expect_invalid(%({"endpoints": [], "errors": {}}), "expected `errors` to be an array")
    expect_invalid(%({"schema_version": 1, "endpoints": []}), "has no `errors` field, which every version 1 report has")
    expect_invalid(%({"endpoints": [], "errors": [{"tech": 1}]}), "r.json: `errors[0]` should have a string `tech` and `message`")
  end

  it "identifies the report and endpoint when an access clause is invalid" do
    document = JSON.parse(saved_report_json([guarded_endpoint(true, "ADMIN")]))
    document["endpoints"][0]["tags"][0]["requires"][0]["any_of"].as_a.clear
    expect_invalid(document.to_json, "r.json: `endpoints[0]` an access clause needs at least one atom")
  end

  it "names a missing file and a directory" do
    expect_raises(Noir::SavedReport::Invalid, "/nonexistent/noir.json: no such file") do
      Noir::SavedReport.load("/nonexistent/noir.json")
    end
    expect_raises(Noir::SavedReport::Invalid, "is a directory") { Noir::SavedReport.load(__DIR__) }
  end
end
