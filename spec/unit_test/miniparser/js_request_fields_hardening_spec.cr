require "spec"
require "../../../src/miniparsers/js_request_fields"

private def hardened_js_reads(source : String)
  Noir::JSRequestFields.new(source).map { |field| {field.type, field.name} }
end

describe "JavaScript request field syntax" do
  it "reads static bracket Hono accessors without accepting dynamic context members" do
    hardened_js_reads(<<-JS).should eq([{"query", "page"}, {"header", "x-id"}, {"path", "id"}])
      c['req']['query']('page'); c?.[`req`]?.header('x-id'); c.req?.['param']?.('id');
      c[dynamic].query('fake'); c[`re${suffix}`].query('fake');
      JS
  end

  it "skips parenthesized deletes while retaining computed index reads" do
    hardened_js_reads(<<-JS).should eq([{"query", "key"}, {"query", "real"}])
      delete ((req.query.removed));
      delete (req.query[req.query.key]);
      req.query.real;
      JS
  end
end
