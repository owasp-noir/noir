require "../../spec_helper"
require "../../../src/output_builder/yaml"
require "../../../src/models/endpoint"
require "../../../src/models/passive_scan"
require "../../../src/utils/utils"

describe "OutputBuilderYaml" do
  it "print with only endpoints" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderYaml.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "GET")
    endpoint.push_param(Param.new("id", "1", "query"))
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Verify output is valid YAML and contains expected data
    yaml = YAML.parse(output)
    endpoints_yaml = yaml["endpoints"].as_a

    endpoints_yaml.size.should eq(1)
    first_endpoint = endpoints_yaml[0]
    first_endpoint["url"].as_s.should eq("/test")
    first_endpoint["method"].as_s.should eq("GET")
    first_endpoint["params"].as_a.size.should eq(1)
    first_endpoint["requires"]?.should be_nil
  end

  it "rolls up the access requirements and retains declaration locations" do
    builder = OutputBuilderYaml.new(create_test_options)
    builder.io = IO::Memory.new
    endpoint = Endpoint.new("/admin", "GET")
    endpoint.add_tag(Tag.new("denied", "policy", "app_auth", "routes.rb", 8))

    builder.print([endpoint])
    row = YAML.parse(builder.io.to_s)["endpoints"][0]
    row["requires"][0]["any_of"][0]["kind"].as_s.should eq("deny")
    row["requires"][0]["line"].as_i.should eq(8)
    Access.of(Endpoint.from_yaml(row.to_yaml)).should eq(Access.of(endpoint))
  end

  it "print with endpoints and passive results" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderYaml.new(options)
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

    # Verify output is valid YAML and contains both endpoints and passive results
    yaml = YAML.parse(output)
    yaml["endpoints"].as_a.size.should eq(1)
    yaml["passive_results"].as_a.size.should eq(1)

    passive_result = yaml["passive_results"][0]
    passive_result["file_path"].as_s.should eq("test.cr")
    passive_result["line_number"].as_i.should eq(10)
  end
end
