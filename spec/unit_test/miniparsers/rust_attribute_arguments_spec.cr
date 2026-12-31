require "spec"
require "../../../src/miniparsers/rust_attribute"

private def rust_argument_texts(text : String) : Array(String)
  source = "#[server(#{text})] fn serve() {}"
  result = [] of String
  Noir::TreeSitter.parse_rust(source) do |root|
    item = Noir::TreeSitter.first_named_arg(root).not_nil!
    attribute = Noir::TreeSitter.first_named_arg(item).not_nil!
    arguments = Noir::TreeSitter.field(attribute, "arguments").not_nil!
    result = Noir::RustAttribute.argument_texts(arguments, source)
  end
  result
end

describe "Rust attribute argument boundaries" do
  it "keeps commas and quotes inside raw strings" do
    rust_argument_texts(%q(prefix = r##"/a,"part""##, endpoint = "b")).should eq([
      %q(prefix = r##"/a,"part""##), %q(endpoint = "b"),
    ])
  end

  it "keeps generic codec arguments together" do
    rust_argument_texts("protocol = Websocket<Json, Json>, endpoint = \"b\"").should eq([
      "protocol = Websocket<Json, Json>", %q(endpoint = "b"),
    ])
  end

  it "keeps nested generic codec arguments together" do
    rust_argument_texts("input = Codec<A<B, C>, D>, endpoint = \"b\"").should eq([
      "input = Codec<A<B, C>, D>", %q(endpoint = "b"),
    ])
  end

  it "masks comments without joining adjacent identifiers" do
    arguments = rust_argument_texts("input = Get/* comment */Url, endpoint = \"b\"")
    arguments.first.should_not eq("input = GetUrl")
    arguments.last.should eq(%q(endpoint = "b"))
  end
end
