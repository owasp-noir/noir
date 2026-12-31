require "spec"
require "../../../src/miniparsers/rust_use_imports"

describe "Rust string constant type aliases" do
  it "reads a route constant declared through a string type alias" do
    imports = Noir::RustUseImports.parse(%q(type Route = &'static str; const PATH: Route = "/route";))
    imports.consts["PATH"].text.should eq("/route")
  end

  it "resolves a type alias declared after the route constant" do
    imports = Noir::RustUseImports.parse(%q(const PATH: Route = "/route"; type Route = &'static str;))
    imports.consts["PATH"].text.should eq("/route")
  end

  it "follows a chain of string type aliases" do
    imports = Noir::RustUseImports.parse(%q(type Route = Text; type Text = &'static str; const PATH: Route = "/route";))
    imports.consts["PATH"].text.should eq("/route")
  end

  it "normalizes a raw type alias reference" do
    imports = Noir::RustUseImports.parse(%q(type r#Route = &'static str; const PATH: Route = "/route";))
    imports.consts["PATH"].text.should eq("/route")
  end

  it "reads an immutable static using a string type alias" do
    imports = Noir::RustUseImports.parse(%q(type Route = &'static str; static PATH: Route = "/route";))
    imports.consts["PATH"].text.should eq("/route")
  end

  it "rejects a mutable static using a string type alias" do
    imports = Noir::RustUseImports.parse(%q(type Route = &'static str; static mut PATH: Route = "/route";))
    imports.consts.should be_empty
  end

  it "does not resolve conflicting cfg type aliases" do
    imports = Noir::RustUseImports.parse(<<-RUST)
      #[cfg(feature = "a")] type Route = &'static str;
      #[cfg(not(feature = "a"))] type Route = u8;
      const PATH: Route = "/route";
      RUST
    imports.consts.should be_empty
  end

  it "does not loop on cyclic type aliases" do
    imports = Noir::RustUseImports.parse(%q(type Route = Text; type Text = Route; const PATH: Route = "/route";))
    imports.consts.should be_empty
  end
end
