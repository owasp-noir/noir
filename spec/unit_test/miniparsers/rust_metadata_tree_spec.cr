require "spec"
require "../../../src/miniparsers/rust_struct_fields"
require "../../../src/miniparsers/rust_use_imports"
require "../../../src/miniparsers/rust_mcp_extractor"

describe "Rust metadata from a shared tree" do
  it "returns the same owned metadata as the source-only entry points" do
    source = <<-'RUST'
      use crate::routes::read as handle;
      #[path = r#"impl/routes.rs"#] mod routes;
      const ROOT: &str = "/api";
      #[serde(rename_all = "camelCase")]
      struct Data { #[serde(rename = "wire\u{2d}name")] field: String, page_size: u32 }
      #[cfg(test)] struct Hidden { private: u32 }
      RUST
    imports = Noir::RustUseImports.parse(source)
    shapes = Noir::RustStructFields.parse(source)
    Noir::TreeSitter.parse_rust(source) do |root|
      shared = Noir::RustUseImports.parse(root, source)
      shared.names.should eq(imports.names)
      shared.mod_paths.should eq(imports.mod_paths)
      shared.consts.should eq(imports.consts)
      Noir::RustStructFields.parse(root, source).should eq(shapes)
    end
    10.times { Noir::TreeSitter.parse_rust("struct Other {}") { } }
    shapes["Data"].fields.should eq(["wire-name", "pageSize"])
    shapes.has_key?("Hidden").should be_false
  end

  it "keeps crate-level test gates in both metadata passes" do
    source = "#![cfg(test)]\nuse rmcp::tool; struct Data { value: String } fn hidden() {}"
    Noir::TreeSitter.parse_rust(source) do |root|
      Noir::RustUseImports.parse(root, source).fns.should be_empty
      Noir::RustUseImports.parse(root, source).names.should be_empty
      Noir::RustStructFields.parse(root, source).should be_empty
    end
    Noir::RustMcpExtractor.extract(source).should be_empty
  end

  it "keeps MCP tools and their decoded request fields when reusing the tree" do
    source = <<-RUST
      use rmcp::{tool, handler::server::wrapper::Parameters};
      #[serde(rename_all = "camelCase")]
      struct Data { #[serde(skip_serializing_if = "skip")] first_name: String }
      struct Server;
      impl Server { #[tool] fn lookup(&self, params: Parameters<Data>) {} }
      RUST
    result = Noir::RustMcpExtractor.extract(source)
    result.size.should eq(1)
    result[0].name.should eq("lookup")
    result[0].params.should eq(["firstName"])
  end

  it "keeps identical cfg struct shapes and permanently drops conflicting ones" do
    source = <<-RUST
      #[cfg(feature = "a")] struct Same { value: u32 }
      #[cfg(not(feature = "a"))] struct Same { value: u32 }
      #[cfg(feature = "a")] struct Different { value: u32 }
      #[cfg(not(feature = "a"))] struct Different { other: u32 }
      #[cfg(feature = "c")] struct Different { value: u32 }
      RUST
    shapes = Noir::RustStructFields.parse(source)
    shapes.keys.should eq(["Same"])
  end

  it "retains deserr bare rules and Rocket string names" do
    source = <<-RUST
      #[deserr(rename_all = camelCase)]
      struct Data { first_name: String, #[field(name = "wire")] r#type: String }
      RUST
    Noir::RustStructFields.parse(source)["Data"].fields.should eq(["firstName", "wire"])
  end

  it "does not reuse metadata across unrelated sources or scans" do
    first = "struct Data { one: String }"
    second = "struct Data { two: String }"
    Noir::RustStructFields.parse(first)["Data"].fields.should eq(["one"])
    Noir::RustStructFields.parse(second)["Data"].fields.should eq(["two"])
    Noir::RustStructFields.parse(first)["Data"].fields.should eq(["one"])
  end

  it "does not select named fields when another cfg variant is a tuple or unit struct" do
    source = <<-RUST
      #[cfg(feature = "a")] struct First { value: u32 }
      #[cfg(not(feature = "a"))] struct First(u32);
      #[cfg(feature = "a")] struct Second;
      #[cfg(not(feature = "a"))] struct Second { value: u32 }
      RUST
    Noir::RustStructFields.parse(source).should be_empty
  end

  it "marks conflicting function names as ambiguous to block import fallbacks" do
    imports = Noir::RustUseImports.parse(<<-RUST)
      use helpers::*;
      #[cfg(feature = "a")] fn route() {}
      #[cfg(not(feature = "a"))] fn route() {}
      RUST
    imports.ambiguous_fns.should contain("route")
  end

  it "keeps agreeing wire fields when cfg variants only reorder them" do
    source = <<-RUST
      #[cfg(feature = "a")] struct Data { first: String, second: String }
      #[cfg(not(feature = "a"))] struct Data { second: String, first: String }
      RUST
    Noir::RustStructFields.parse(source)["Data"].fields.should eq(["first", "second"])
  end
end
