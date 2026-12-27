require "spec"
require "../../../src/miniparsers/js_request_fields"

describe "JavaScript request keys" do
  it "requires exact literal validation targets" do
    fields = Noir::JSRequestFields.new(<<-JS)
      c.req.valid('query').term; c.req.valid("cookie").sid;
      c.req.valid(`form`).file; c.req.valid('json' + kind).fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "term"}, {"cookie", "sid"}, {"form", "file"}])
  end
end
