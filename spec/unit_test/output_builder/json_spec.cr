require "../../spec_helper"
require "../../../src/output_builder/json"
require "../../../src/models/endpoint"
require "../../../src/models/passive_scan"
require "../../../src/utils/utils"
require "json"

describe "OutputBuilderJson" do
  it "print with only endpoints" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderJson.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "GET")
    endpoint.push_param(Param.new("id", "1", "query"))
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Verify output is valid JSON and contains expected data
    json = JSON.parse(output)
    endpoints_json = json["endpoints"].as_a

    endpoints_json.size.should eq(1)
    first_endpoint = endpoints_json[0]
    first_endpoint["url"].as_s.should eq("/test")
    first_endpoint["method"].as_s.should eq("GET")
    first_endpoint["params"].as_a.size.should eq(1)
    first_endpoint["requires"]?.should be_nil
  end

  it "rolls up the access requirements from every guard" do
    builder = OutputBuilderJson.new(create_test_options)
    builder.io = IO::Memory.new
    endpoint = Endpoint.new("/admin", "GET")
    requirement = Access::Clause.new([Access::Atom.new(:role, "ADMIN")], "@RolesAllowed", "Admin.java", 5)
    endpoint.add_tag(Tag.new("auth", "roles", "jaxrs_auth", requires: [requirement]))
    endpoint.add_tag(Tag.new("authz", "custom guard", "custom_auth"))

    builder.print([endpoint])
    row = JSON.parse(builder.io.to_s)["endpoints"][0]
    row["requires"][0].should eq(row["tags"][0]["requires"][0])
    row["requires"][1]["any_of"][0]["kind"].as_s.should eq("unresolved")
    Access.of(Endpoint.from_json(row.to_json)).should eq(Access.of(endpoint))
  end

  it "print with endpoints and passive results" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderJson.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/api/users", "POST")
    endpoint.push_param(Param.new("username", "test", "json"))

    # Create passive scan result using the actual model structure
    scan_yaml = YAML.parse <<-YAML
      id: test-rule
      info:
        name: "Test Rule Name"
        author: ["test-author"]
        severity: "high"
        description: "Test Description"
        reference: ["https://example.com"]
      matchers-condition: "or"
      matchers:
        - type: "regex"
          patterns: ["test"]
          condition: "or"
      category: "secret"
      techs: ["*"]
      YAML
    passive_scan = PassiveScan.new(scan_yaml)
    passive_result = PassiveScanResult.new(
      passive_scan,
      "test.cr",
      10,
      "test finding"
    )

    endpoints = [endpoint]
    passive_results = [passive_result]

    builder.print(endpoints, passive_results)
    output = builder.io.to_s

    # Verify output is valid JSON and contains both endpoints and passive results
    json = JSON.parse(output)
    json["endpoints"].as_a.size.should eq(1)
    json["passive_results"].as_a.size.should eq(1)

    passive_result = json["passive_results"][0]
    passive_result["file_path"].as_s.should eq("test.cr")
    passive_result["line_number"].as_i.should eq(10)
    passive_result["extract"].as_s.should eq("[REDACTED]")
    output.should_not contain("test finding")
  end
  it "omits empty ai_context buckets from endpoint JSON" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderJson.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/upload", "POST")
    context = AIContext.new
    context.push_signal(AIContextEntry.new("file_upload", "file_upload", source: "FileUpload", confidence: 74,
      description: "Endpoint characteristics suggest file upload or file handling (tagger heuristic; not a confirmed vulnerability)."))
    endpoint.ai_context = context

    builder.print([endpoint])
    json = JSON.parse(builder.io.to_s)
    ai = json["endpoints"][0]["ai_context"]
    ai.as_h.has_key?("signals").should be_true
    ai["signals"].as_a.size.should eq(1)
    ai["signals"][0]["confidence"].as_i.should eq(74)
    ai.as_h.has_key?("guards").should be_false
    ai.as_h.has_key?("sinks").should be_false
    ai.as_h.has_key?("sources").should be_false
  end
end
