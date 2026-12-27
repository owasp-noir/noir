require "spec"
require "../../../src/miniparsers/js_handler_request_fields"

private def ast_request_fields(body : String)
  source = "function handler(req) { #{body} }"
  fields = nil.as(Noir::JSHandlerRequestFields?)
  Noir::TreeSitter.parse_js_family(source, "handler.ts") do |root|
    handler = Noir::TreeSitter.first_named_child(root)
    groups = {"query" => :query, "headers" => :header, "state" => :cookie, "payload" => :body}
    fields = Noir::JSHandlerRequestFields.new(source, groups, handler)
  end
  fields.not_nil!
end

describe Noir::JSHandlerRequestFields do
  it "follows object rest copies of request field containers" do
    fields = ast_request_fields(<<-JS)
      const { omitted, ...q } = req.query; q.page;
      const { unused, ...h } = req.headers; h['x-id'];
      const { query, ...other } = req; other.query.fake;
      const [first, ...array] = req.query.list; array.fake;
      JS
    fields.query_params.should eq(["omitted", "page", "list"])
    fields.header_params.should eq(["unused", "x-id"])
  end
end
