require "spec"
require "../../../src/miniparsers/rust_bindings"

private def precision_binding_values(body : String) : Array(String)
  source = "fn main() { #{body} }"
  values = [] of String
  Noir::TreeSitter.parse_rust(source) do |root|
    bindings = Noir::RustBindings.new(source, Noir::RustCfg.test_regions(source))
    Noir::TreeSitter.walk(root) do |node|
      next unless Noir::TreeSitter.node_type(node) == "call_expression"
      function = Noir::TreeSitter.field(node, "function") || next
      next unless Noir::TreeSitter.node_text(function, source) == "inspect"
      args = Noir::TreeSitter.field(node, "arguments") || next
      argument = Noir::TreeSitter.first_named_arg(args) || next
      values << Noir::TreeSitter.node_text(bindings.resolve(argument), source)
    end
  end
  values
end

private def precision_bound_flags(source : String) : Array(Bool)
  flags = [] of Bool
  Noir::TreeSitter.parse_rust(source) do |root|
    bindings = Noir::RustBindings.new(source, Noir::RustCfg.test_regions(source))
    Noir::TreeSitter.walk(root) do |node|
      next unless Noir::TreeSitter.node_type(node) == "call_expression"
      function = Noir::TreeSitter.field(node, "function") || next
      next unless Noir::TreeSitter.node_text(function, source) == "inspect"
      args = Noir::TreeSitter.field(node, "arguments") || next
      argument = Noir::TreeSitter.first_named_arg(args) || next
      flags << bindings.locally_bound?(argument)
    end
  end
  flags
end

describe "Rust binding precision" do
  it "stops an outer initializer at a block constant" do
    precision_binding_values("let api = 1; { const api: u8 = 2; inspect(api); }").should eq(["api"])
  end

  it "honors a block constant declared after the lookup" do
    precision_binding_values("let api = 1; { inspect(api); const api: u8 = 2; }").should eq(["api"])
  end

  it "stops an outer initializer at a block static" do
    precision_binding_values("let api = 1; { static api: u8 = 2; inspect(api); }").should eq(["api"])
  end

  it "stops an outer initializer at a local function" do
    precision_binding_values("let api = 1; { fn api() {} inspect(api); }").should eq(["api"])
  end

  it "stops an outer initializer at a local use" do
    precision_binding_values("let api = 1; { use crate::other as api; inspect(api); }").should eq(["api"])
  end

  it "leaves local imports available to the framework import resolver" do
    precision_bound_flags("fn main() { let api = 1; { use crate::other as api; inspect(api); } }").should eq([false])
  end

  it "does not let an outer parameter hide a block import" do
    precision_bound_flags("fn main(api: Router) { { use crate::other as api; inspect(api); } }").should eq([false])
  end

  it "keeps locally defined values opaque to the import resolver" do
    precision_bound_flags("fn main() { { const api: u8 = 1; inspect(api); } { fn api() {} inspect(api); } }").should eq([true, true])
  end

  it "stops an outer initializer at a unit struct constructor" do
    precision_binding_values("let api = 1; { struct api; inspect(api); }").should eq(["api"])
  end

  it "does not let a type-only alias hide a value" do
    precision_binding_values("let api = 1; { type api = u8; inspect(api); }").should eq(["1"])
  end

  it "does not let a named-field struct hide a value" do
    precision_binding_values("let api = 1; { struct api { value: u8 } inspect(api); }").should eq(["1"])
  end

  it "ignores a test-only local constant" do
    precision_binding_values("let api = 1; { #[cfg(test)] const api: u8 = 2; inspect(api); }").should eq(["1"])
  end

  it "resolves a raw declaration through an ordinary reference" do
    precision_binding_values("let r#api = 1; inspect(api);").should eq(["1"])
  end

  it "resolves an ordinary declaration through a raw reference" do
    precision_binding_values("let api = 1; inspect(r#api);").should eq(["1"])
  end

  it "tracks mixed raw spellings in an alias chain" do
    precision_binding_values("let r#api = 1; let other = api; inspect(other);").should eq(["1"])
  end

  it "normalizes raw destructuring shadows" do
    precision_binding_values("let api = 1; { let (r#api, _) = pair; inspect(api); }").should eq(["api"])
  end

  it "normalizes raw closure parameter shadows" do
    precision_binding_values("let api = 1; let f = |r#api| inspect(api);").should eq(["api"])
  end

  it "normalizes raw loop pattern shadows" do
    precision_binding_values("let api = 1; for r#api in items { inspect(api); }").should eq(["api"])
  end

  it "normalizes raw match pattern shadows" do
    precision_binding_values("let api = 1; match value { Some(r#api) => inspect(api), _ => () }").should eq(["api"])
  end

  it "keeps an outer binding available in a raw if-let else arm" do
    precision_binding_values("let api = 1; if let Some(r#api) = value { inspect(api); } else { inspect(api); }").should eq(["api", "1"])
  end
end
