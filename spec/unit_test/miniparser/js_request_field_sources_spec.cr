require "spec"
require "../../../src/miniparsers/js_request_fields"

describe "JavaScript request field sources" do
  it "keeps comparison operands while skipping simple writes" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.query.a = req.query.b; req.headers['x'] == 'v';
      req.cookies.lang === value; req.body.name /* local */ = data;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "b"}, {"header", "x"}, {"cookie", "lang"}])
  end
end
