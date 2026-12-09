require "../../spec_helper"
require "../../../src/output_builder/curl"
require "../../../src/output_builder/oas2"
require "../../../src/output_builder/oas3"
require "../../../src/cli/inspect"

describe "message consumer endpoints" do
  endpoint = Endpoint.new("kafka:///orders", "SUBSCRIBE", [Param.new("orderId", "", "json")])
  endpoint.protocol = "kafka"
  endpoint.kind = "message-consumer"
  http = Endpoint.new("/status", "GET")

  {% for builder in %w[OutputBuilderCurl OutputBuilderOas2 OutputBuilderOas3] %}
    it "preserves HTTP-only {{ builder.id }} output when the report includes a consumer" do
      builder = {{ builder.id }}.new(create_test_options)
      builder.io = IO::Memory.new
      builder.print([http])
      expected = builder.io.to_s

      builder.io = IO::Memory.new
      builder.print([http, endpoint])
      builder.io.to_s.should eq(expected)
    end
  {% end %}

  it "does not change the representation of existing AsyncAPI subscriptions" do
    imported = Endpoint.new("/orders", "SUBSCRIBE")
    imported.protocol = "kafka"
    imported.non_http?.should be_false
    endpoint.non_http?.should be_true
  end

  it "filters source consumers by the broker protocol" do
    filters = Noir::CLI::Inspect::Filters.new(protocols: ["kafka"])
    Noir::CLI::Inspect.query([http, endpoint], filters, false).map(&.url).should eq(["kafka:///orders"])
  end
end
