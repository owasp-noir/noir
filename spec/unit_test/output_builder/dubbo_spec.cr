require "../../spec_helper"
require "../../../src/output_builder/curl"
require "../../../src/output_builder/oas2"
require "../../../src/output_builder/oas3"

describe "Dubbo service output" do
  rpc = Endpoint.new("dubbo://example.api.Inventory/count", "RPC")
  rpc.protocol = "dubbo"
  rest = Endpoint.new("/v1/items", "GET")

  {% for builder in %w[OutputBuilderCurl OutputBuilderOas2 OutputBuilderOas3] %}
    it "keeps only REST mappings in {{ builder.id }} output" do
      builder = {{ builder.id }}.new(create_test_options)
      builder.io = IO::Memory.new
      builder.print([rest])
      expected = builder.io.to_s
      expected.should contain("/v1/items")

      builder.io = IO::Memory.new
      builder.print([rest, rpc])
      builder.io.to_s.should eq(expected)
    end
  {% end %}
end
