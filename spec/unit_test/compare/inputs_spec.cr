require "../../spec_helper"
require "../../../src/compare/inputs"

describe "OpenAPI contract comparison inputs" do
  it "reads Swagger JSON outside the implementation tree with inherited path parameters" do
    File.tempfile("orders", ".json") do |file|
      file.puts <<-JSON
        {"swagger":"2.0","basePath":"/v2","paths":{"/orders/{id}":{
          "parameters":[{"name":"id","in":"path","type":"integer","required":true}],
          "get":{"parameters":[{"name":"status","in":"query","type":"string","enum":["open","done"]}]}
        }}}
        JSON
      file.flush
      routes = Noir::Compare::Inputs.document(file.path)
      routes.size.should eq(1)
      routes.first.url.should eq("/v2/orders/{id}")
      routes.first.params.first.schema.not_nil!.data_type.should eq("integer")
      routes.first.params.last.schema.not_nil!.enum_values.should eq(%w[open done])
    end
  end

  it "uses the Swagger operation override only on the operation that declares it" do
    document = <<-YAML
      swagger: "2.0"
      paths:
        /orders:
          parameters:
            - {name: size, in: query, type: string, required: false}
          get:
            parameters:
              - {name: size, in: query, type: integer, required: true}
          post: {}
      YAML
    {".yaml" => document, ".json" => YAML.parse(document).to_json}.each do |extension, content|
      File.tempfile("orders", extension) do |file|
        file.puts content
        file.flush
        routes = Noir::Compare::Inputs.document(file.path).to_h { |ep| {ep.method, ep.params} }
        routes["GET"].size.should eq(1)
        routes["GET"].first.schema.not_nil!.data_type.should eq("integer")
        routes["GET"].first.required.should be_true
        routes["POST"].first.schema.not_nil!.data_type.should eq("string")
        routes["POST"].first.required.should be_false
      end
    end
  end

  it "reads a flow-style YAML mapping even when the first character is a brace" do
    File.tempfile("api", ".yml") do |file|
      file.puts "{openapi: 3.0.3, paths: {/ready: {get: {}}}}"
      file.flush
      Noir::Compare::Inputs.document(file.path).map(&.url).should eq(["/ready"])
    end
  end

  it "isolates repeated reads through the same OpenAPI analyzer" do
    analyzer = Analyzer::Specification::Oas3.new(Noir::Compare::Inputs.options("."))
    %w[ready orders].each do |name|
      content = "openapi: 3.0.3\npaths: {/#{name}: {get: {}}}"
      routes = analyzer.analyze_contract("#{name}.yaml", content, YAML.parse(content))
      routes.map(&.url).should eq(["/#{name}"])
    end
  end

  it "distinguishes an empty paths mapping from input failures" do
    File.tempfile("orders", ".yaml") do |file|
      file.puts "openapi: 3.0.0\npaths: {}"
      file.flush
      Noir::Compare::Inputs.document(file.path).should be_empty
    end
    ["openapi: [", "paths: {}", "openapi: 3.0.0\npaths: []",
     "openapi: 3.0.0\npaths: {/orders: {get: false}}",
     "openapi: 3.0.0\npaths: {/orders: {get: {parameters: [{name: x, in: missing}]}}}",
     "openapi: 3.0.0\npaths: {/orders: {parameters: [{name: x, in: query, required: 'false'}]}}",
     "openapi: 3.0.0\npaths: {/orders: {$ref: '#/missing'}}"].each do |input|
      File.tempfile("bad", ".yaml") do |file|
        file.puts input
        file.flush
        expect_raises(Noir::Compare::InvalidInput, file.path) { Noir::Compare::Inputs.document(file.path) }
      end
    end
  end
end
