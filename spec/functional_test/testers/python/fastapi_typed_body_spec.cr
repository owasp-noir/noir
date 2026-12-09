require "../../func_spec"
require "../../../../src/output_builder/oas2"
require "../../../../src/output_builder/oas3"

describe "FastAPI typed body", tags: "functional" do
  it "exports DTO types, wire names, required fields and nested arrays" do
    endpoints = FunctionalTester.new("fixtures/python/fastapi_typed_body/", nil, nil).endpoints
    endpoints.size.should eq(1)
    endpoint = endpoints.first
    endpoint.params.find! { |param| param.name == "preview" }.required.should be_false

    options = ConfigInitializer.new.default_options
    v3 = OutputBuilderOas3.new(options)
    v3.io = IO::Memory.new
    v3.print(endpoints)
    operation = JSON.parse(v3.io.to_s)["paths"]["/catalog/{catalog_id}/orders"]["post"]
    schema = operation["requestBody"]["content"]["application/json"]["schema"]
    schema["required"].as_a.map(&.as_s).sort!.should eq(%w[codes lines mode notify pair roles])
    properties = schema["properties"]
    properties["notify"]["type"].as_s.should eq("boolean")
    properties["mode"]["enum"].as_a.map(&.as_s).should eq(%w[hold pickup])
    properties["codes"]["type"].as_s.should eq("array")
    properties["codes"]["items"]["type"].as_s.should eq("integer")
    properties["roles"]["type"].as_s.should eq("array")
    properties["roles"]["items"]["type"].as_s.should eq("string")
    properties["pair"]["type"].as_s.should eq("array")
    properties["pair"]["items"]["type"]?.should be_nil
    lines = properties["lines"]
    lines["type"].as_s.should eq("array")
    lines["items"]["required"].as_a.map(&.as_s).should eq(["bookId"])
    lines["items"]["properties"]["copies"]["type"].as_s.should eq("integer")

    v2 = OutputBuilderOas2.new(options)
    v2.io = IO::Memory.new
    v2.print(endpoints)
    parameters = JSON.parse(v2.io.to_s)["paths"]["/catalog/{catalog_id}/orders"]["post"]["parameters"].as_a
    parameters.find! { |param| param["in"].as_s == "body" }["schema"].should eq(schema)
    parameters.find! { |param| param["name"].as_s == "preview" }["type"].as_s.should eq("boolean")
  end
end
