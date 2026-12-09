require "../../spec_helper"
require "../../../src/output_builder/curl"
require "../../../src/output_builder/httpie"
require "../../../src/output_builder/postman"

describe "typed JSON request examples" do
  it "preserves object, array, boolean, numeric, and string values across request formats" do
    limit = Param.new("limit", "12", "json")
    limit.schema = ParamSchema.new("integer")
    enabled = Param.new("enabled", "", "json")
    enabled.schema = ParamSchema.new("boolean")
    options = Param.new("options", "", "json")
    options.schema = ParamSchema.new("object", properties: [enabled])
    roles = Param.new("roles", "", "json")
    roles.schema = ParamSchema.new("array", items: ParamSchema.new("string", enum_values: ["reader"] of ParamSchema::Scalar))
    endpoint = Endpoint.new("/things", "POST", [limit, options, roles, Param.new("text", "12", "json")])
    expected = %({"limit":12,"options":{"enabled":false},"roles":["reader"],"text":"12"})

    curl = OutputBuilderCurl.new(create_test_options)
    curl.io = IO::Memory.new
    curl.print([endpoint])
    curl.io.to_s.should contain(expected)

    httpie = OutputBuilderHttpie.new(create_test_options)
    httpie.io = IO::Memory.new
    httpie.print([endpoint])
    httpie.io.to_s.should contain(%('limit:=12' 'options:={"enabled":false}' 'roles:=["reader"]' 'text=12'))

    postman = OutputBuilderPostman.new(create_test_options)
    postman.io = IO::Memory.new
    postman.print([endpoint])
    JSON.parse(postman.io.to_s)["item"][0]["request"]["body"]["raw"].as_s.should eq(expected)
  end
end
