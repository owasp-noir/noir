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

  it "distinguishes an empty paths mapping from input failures" do
    File.tempfile("orders", ".yaml") do |file|
      file.puts "openapi: 3.0.0\npaths: {}"
      file.flush
      Noir::Compare::Inputs.document(file.path).should be_empty
    end
    ["openapi: [", "paths: {}", "openapi: 3.0.0\npaths: []",
     "openapi: 3.0.0\npaths: {/orders: {get: false}}",
     "openapi: 3.0.0\npaths: {/orders: {$ref: '#/missing'}}"].each do |input|
      File.tempfile("bad", ".yaml") do |file|
        file.puts input
        file.flush
        expect_raises(Noir::Compare::InvalidInput, file.path) { Noir::Compare::Inputs.document(file.path) }
      end
    end
  end
end
