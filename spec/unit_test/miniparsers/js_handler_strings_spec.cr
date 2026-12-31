require "spec"
require "../../../src/miniparsers/js_handler_table"

describe "JavaScript handler static strings" do
  it "decodes file handler config and inferred method strings consistently" do
    source = <<-'JS'
      export const config = { path: `/\u0061pi/\${fixed}` };
      export default function handler(req) {
        if (req.method === `P\x4fST`) return req.body.title;
      }
      JS
    table = Noir::JSHandlerTable.for(source, "handler.ts")
    table.config.should eq({"path" => ["/api/${fixed}"]})
    table.default.not_nil!.methods.should eq(["POST"])
  end
end
