require "spec"
require "../../../src/miniparsers/rust_use_imports"

describe "Rust import metadata" do
  it "decodes raw module paths without changing spaces inside the path" do
    imports = Noir::RustUseImports.parse(%q(#[path = r#"impl/two  words.rs"#] mod routes;))
    imports.mod_paths["routes"].should eq("impl/two  words.rs")
  end

  it "decodes escapes in module paths" do
    imports = Noir::RustUseImports.parse(%q(#[path = "impl/\u{72}outes.rs"] mod routes;))
    imports.mod_paths["routes"].should eq("impl/routes.rs")
  end

  it "preserves line comments in cfg predicates" do
    imports = Noir::RustUseImports.parse(<<-RUST)
      #[cfg(all( // only tests
          test))]
      fn hidden() {}
      fn live() {}
      RUST
    imports.fns.keys.should eq(["live"])
  end

  it "normalizes raw module names" do
    imports = Noir::RustUseImports.parse(%q(#[path = "routes.rs"] mod r#type;))
    imports.mods.to_a.should eq(["type"])
    imports.mod_paths["type"].should eq("routes.rs")
  end

  it "ignores comments between imported path segments" do
    imports = Noir::RustUseImports.parse("use crate /* note */ :: handlers :: read as get;")
    imports.names["get"].should eq("crate::handlers::read")
  end

  it "reads str types with comments between their tokens" do
    imports = Noir::RustUseImports.parse(%q(const ROOT: & /* doc */ 'static str = "/api";))
    imports.consts["ROOT"].text.should eq("/api")
  end

  it "unwraps parenthesized constant literals and aliases" do
    imports = Noir::RustUseImports.parse(%q(const ROOT: &str = (("/api")); const ALIAS: &str = (ROOT);))
    imports.consts["ROOT"].should eq(Noir::RustUseImports::ConstValue.new("/api", false))
    imports.consts["ALIAS"].should eq(Noir::RustUseImports::ConstValue.new("ROOT", true))
  end

  it "drops ambiguous function definitions instead of choosing one cfg variant" do
    imports = Noir::RustUseImports.parse(<<-RUST)
      #[cfg(feature = "a")]
      fn route() {}
      #[cfg(not(feature = "a"))]
      fn route() {}
      fn live() {}
      RUST
    imports.fns.keys.should eq(["live"])
  end
end
