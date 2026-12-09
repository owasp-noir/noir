require "../../spec_helper"
require "../../../src/miniparsers/java_parameter_extractor_ts"
require "../../../src/output_builder/oas3"

describe "Spring parameter schemas" do
  it "renders request body DTO types, nested objects and explicit query flags in OpenAPI" do
    source = <<-JAVA
      record Filter(boolean enabled) {}
      record Input(Long limit, java.util.List<Filter> filters) {}
      public class Controller {
        public void submit(@RequestBody Input input, @RequestParam(required = true) int version) {}
      }
      JAVA
    extractor = Noir::TreeSitterJavaParameterExtractor
    params = [] of Param
    Noir::TreeSitter.parse_java(source) do |tree|
      fields = extractor.extract_class_fields_from(tree, source)
      params = extractor.extract_method_parameters_from(tree, source, "Controller", "submit", "POST", nil, fields)
    end
    endpoint = Endpoint.new("/search", "POST", params)
    builder = OutputBuilderOas3.new(create_test_options)
    builder.io = IO::Memory.new
    builder.print([endpoint])

    operation = JSON.parse(builder.io.to_s)["paths"]["/search"]["post"]
    query = operation["parameters"].as_a.find! { |param| param["name"] == "version" }
    query["required"].as_bool.should be_true
    query["schema"]["type"].as_s.should eq("integer")
    body = operation["requestBody"]["content"]["application/json"]["schema"]["properties"]
    body["limit"]["type"].as_s.should eq("integer")
    body["filters"]["items"]["properties"]["enabled"]["type"].as_s.should eq("boolean")
  end
end
