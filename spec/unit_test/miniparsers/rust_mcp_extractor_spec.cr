require "spec"
require "../../../src/miniparsers/rust_mcp_extractor"

private def rust_capabilities(source : String)
  Noir::RustMcpExtractor.extract(source)
end

private def rust_tool(attribute : String)
  rust_capabilities("use rmcp::tool; impl Demo { #{attribute} fn lookup(&self) {} }").first
end

describe Noir::RustMcpExtractor do
  it "ignores assignment-shaped text in descriptions" do
    rust_tool(%(#[tool(description = "look, name = FAKE")])).name.should eq("lookup")
  end

  it "does not read nested metadata as a tool name" do
    rust_tool(%(#[tool(annotations(name = "nested"), name = "real")])).name.should eq("real")
  end

  it "skips fake assignments inside comments and reads across comments" do
    rust_tool(%(#[tool(/* , name = FAKE */ name /*x*/ = /*y*/ "real")])).name.should eq("real")
  end

  it "decodes a raw name as a resolved string" do
    entry = rust_tool(%(#[tool(name = r##"raw-name"##)]))
    {entry.name, entry.resolved}.should eq({"raw-name", true})
  end

  it "decodes Rust hexadecimal and Unicode escapes" do
    entry = rust_tool(%(#[tool(name = "look\\x2dup\\u{21}")]))
    {entry.name, entry.resolved}.should eq({"look-up!", true})
  end

  it "keeps a scoped expression unresolved" do
    entry = rust_tool(%(#[tool(name = config::NAME)]))
    {entry.name, entry.resolved}.should eq({"config::NAME", false})
  end

  it "keeps the full expression for a computed name" do
    entry = rust_tool(%(#[tool(name = concat!("a", "b"), description = "desc")]))
    {entry.name, entry.resolved}.should eq({ %(concat!("a", "b")), false })
  end

  it "recognizes an absolute SDK path with comments and spaces" do
    entries = rust_capabilities(%(impl Demo { # [ ::rmcp /* path */ :: prompt(name = "ask")] fn show() {} }))
    entries.map { |e| {e.kind, e.name} }.should eq([{"prompt", "ask"}])
  end

  it "recognizes SDK crate aliases and raw identifiers" do
    entries = rust_capabilities("use rmcp as sdk; impl r#type { #[sdk::tool] fn r#match() {} }")
    entries.map { |e| {e.server, e.name} }.should eq([{"type", "match"}])
  end

  it "recognizes raw aliases for macros" do
    entries = rust_capabilities("use rmcp::prompt as r#type; impl D { #[r#type] fn ask() {} }")
    entries.map(&.kind).should eq(["prompt"])
  end

  it "prefers explicit non-SDK macro imports to SDK globs" do
    rust_capabilities("use rmcp::*; use other::tool; impl D { #[tool] fn fake() {} }").should be_empty
  end

  it "rejects conflicting explicit imports even with a glob" do
    rust_capabilities("use rmcp::*; use rmcp::tool; use other::tool; impl D { #[tool] fn fake() {} }").should be_empty
  end

  it "does not resolve a shadowed SDK path" do
    rust_capabilities("use other as rmcp; impl D { #[rmcp::tool] fn fake() {} }").should be_empty
  end

  it "rejects a model-only glob for macro names" do
    rust_capabilities("use rmcp::model::*; impl D { #[tool] fn fake() {} }").should be_empty
  end

  it "retains a root glob and a renamed tool" do
    entries = rust_capabilities("use rmcp::*; use rmcp::tool as action; impl D { #[action] fn a() {} #[prompt] fn b() {} }")
    entries.map(&.name).should eq(["a", "b"])
  end

  it "skips cfg test methods and fully qualified test-only impls" do
    entries = rust_capabilities(<<-RUST)
      #[cfg(test)] impl D { #[rmcp::tool] fn hidden() {} }
      impl D {
        #[rmcp::tool] #[cfg(test)] fn internal() {}
        #[rmcp::tool] fn public() {}
      }
      RUST
    entries.map(&.name).should eq(["public"])
  end

  it "reads local module imports and structs without leaking parent bindings" do
    entries = rust_capabilities(<<-RUST)
      use rmcp::tool;
      struct Query { wrong: u32 }
      mod child {
        use rmcp::{prompt, handler::server::wrapper::Parameters};
        use other::tool;
        struct Query { right: u32 }
        impl Demo { #[prompt] fn ask(q: Parameters<Query>) {} #[tool] fn fake() {} }
      }
      RUST
    entries.map { |e| {e.name, e.params} }.should eq([{"ask", ["right"]}])
  end

  it "preserves explicit parent glob imports in an inline module" do
    entries = rust_capabilities("use rmcp::tool; mod child { use super::*; impl D { #[tool] fn visible() {} } }")
    entries.map(&.name).should eq(["visible"])
  end

  it "finds impls in function blocks and ignores lookalikes" do
    entries = rust_capabilities(%(use rmcp::tool; fn main() { let s = "impl"; impl D { #[tool] fn nested() {} } }))
    entries.map(&.name).should eq(["nested"])
  end

  it "reads a generic wrapper alias, comments and a raw local type" do
    entries = rust_capabilities(<<-RUST)
      use rmcp::{tool, handler::server::wrapper::Parameters as Args};
      struct r#type { id: u32 }
      impl D { #[tool] fn go(p: Args< /* input */ self::r#type, >) {} }
      RUST
    entries.first.params.should eq(["id"])
  end

  it "does not substitute a local struct for an unrelated qualified type" do
    entries = rust_capabilities("use rmcp::{tool, handler::server::wrapper::Parameters}; struct Data { wrong: u32 } impl D { #[tool] fn go(p: Parameters<remote::Data>) {} }")
    entries.first.params.should be_empty
  end

  it "does not drop siblings after eight flattened structs" do
    shapes = Array.new(12) { |i| "struct F#{i} { key#{i}: u32 }" }.join('\n')
    fields = Array.new(12) { |i| "#[serde(flatten)] f#{i}: F#{i}" }.join(", ")
    source = "use rmcp::{tool, handler::server::wrapper::Parameters}; #{shapes} struct Data { #{fields} } impl D { #[tool] fn go(p: Parameters<Data>) {} }"
    rust_capabilities(source).first.params.should eq(Array.new(12) { |i| "key#{i}" })
  end

  it "stops flatten cycles and deduplicates repeated fields" do
    entries = rust_capabilities(<<-RUST)
      use rmcp::{tool, handler::server::wrapper::Parameters};
      struct A { id: u32, #[serde(flatten)] b: B }
      struct B { count: u32, #[serde(flatten)] a: A }
      impl D { #[tool] fn go(p: Parameters<A>, q: Parameters<B>) {} }
      RUST
    entries.first.params.should eq(["id", "count"])
  end
end

private def rust_resources(body : String)
  rust_capabilities(<<-RUST)
    use rmcp::{ServerHandler, model::*};
    impl ServerHandler for D {
      fn list_resources(&self) {
        #{body}
      }
    }
    RUST
end

describe "Rust MCP resources" do
  it "decodes raw resource literals in vec and preserves their source line" do
    entry = rust_resources(%(vec![\n Resource::new(r#"data://{id}"#, r"book")])).first
    {entry.uri, entry.name, entry.line}.should eq({"data://{id}", "book", 5})
  end

  it "decodes escapes and parenthesized conversions in constructors" do
    entry = rust_resources(%(Resource::new(("data:\\x2f/x").into(), "a\\u{62}".to_owned()))).first
    {entry.uri, entry.name}.should eq({"data://x", "ab"})
  end

  it "reads raw template fields through zero-argument string conversions" do
    entry = rust_resources(%(RawResourceTemplate { uri_template: r"file://{id}".to_string(), name: r#"item"#.into() })).first
    {entry.uri, entry.name}.should eq({"file://{id}", "item"})
  end

  it "rejects character literals, byte strings and computed URIs" do
    rust_resources(%(Resource::new('x', "char"); Resource::new(b"y", "bytes"); Resource::new(uri(), "other"))).should be_empty
  end

  it "ignores test-only resource expressions in vec" do
    entries = rust_resources(%(vec![#[cfg(test)] Resource::new("data://hidden", "hidden"), Resource::new("data://ok", "ok")]))
    entries.map(&.name).should eq(["ok"])
  end

  it "ignores resources in nested functions" do
    entries = rust_resources(%(fn example() { Resource::new("data://hidden", "hidden"); } Resource::new("data://ok", "ok")))
    entries.map(&.name).should eq(["ok"])
  end

  it "recognizes fully qualified resource handlers without a use declaration" do
    entries = rust_capabilities(%(impl rmcp::ServerHandler for D { fn list_resources() { rmcp::model::Resource::new("data://ok", "ok") } }))
    entries.map(&.name).should eq(["ok"])
  end

  it "does not treat a shadowed Resource constructor as an SDK constructor" do
    rust_capabilities(%(use rmcp::{ServerHandler, model::*}; use other::Resource; impl ServerHandler for D { fn list_resources() { Resource::new("x", "bad") } })).should be_empty
  end
end

describe "Rust MCP scope and traversal boundaries" do
  it "resolves explicit imports from a parent module" do
    entries = rust_capabilities(<<-RUST)
      use rmcp::{tool, handler::server::wrapper::Parameters};
      struct Data { id: u32 }
      mod child {
        use super::{tool as action, Parameters, Data as Input};
        impl D { #[action] fn read(p: Parameters<Input>) {} }
      }
      RUST
    entries.map { |e| {e.name, e.params} }.should eq([{"read", ["id"]}])
  end

  it "stops at a shadowing import in a module using super glob" do
    entries = rust_capabilities(<<-RUST)
      use rmcp::{tool, handler::server::wrapper::Parameters};
      struct Data { wrong: u32 }
      mod child {
        use super::*;
        use other::Data;
        impl D { #[tool] fn read(p: Parameters<Data>) {} }
      }
      RUST
    entries.first.params.should be_empty
  end

  it "keeps byte offsets across Unicode, comments, unsafe impls and sibling modules" do
    entries = rust_capabilities(<<-RUST)
      // 한글 impl
      mod a { unsafe impl Send for D {} impl D { #[rmcp::tool] fn one() {} } }
      mod b { impl D { #[rmcp::prompt] fn two() {} } }
      impl Last { #[rmcp::tool] fn three() {} }
      RUST
    entries.map { |e| {e.name, e.line} }.should eq([{"one", 2}, {"two", 3}, {"three", 4}])
  end

  it "keeps an absolute SDK binding when a module shadows its name" do
    entries = rust_capabilities("mod rmcp {} impl D { #[rmcp::tool] fn fake() {} #[::rmcp::tool] fn real() {} }")
    entries.map(&.name).should eq(["real"])
  end

  it "does not leak a scope into a later source" do
    rust_capabilities("use rmcp::tool; impl D { #[tool] fn a() {} }").size.should eq(1)
    rust_capabilities("use other::tool; impl D { #[tool] fn a() {} }").should be_empty
  end

  it "preserves later tools after an unrelated deeply nested expression" do
    body = "(" * 1200 + "1" + ")" * 1200
    entries = rust_capabilities("use rmcp::tool; fn noise() { #{body}; } impl D { #[tool] fn read() {} }")
    entries.map(&.name).should eq(["read"])
  end

  it "does not turn nested method calls with arguments into literal resource URIs" do
    rust_resources(%(Resource::new("data://fake".into(value), "bad"))).should be_empty
  end

  it "handles namespaced list macros and retains URI fallback names" do
    entries = rust_resources(%(std::vec![Resource::new("data://ok", dynamic_name)]))
    entries.map(&.name).should eq(["data://ok"])
  end
end
