require "../../spec_helper"
require "../../../src/miniparsers/rust_use_imports"

describe Noir::RustUseImports do
  describe "consts" do
    it "records top-level &str constants: literals and path aliases" do
      imports = Noir::RustUseImports.parse(<<-'RUST')
        pub const API: &str = "/api/v1";
        const ESC: &'static str = "/a\tb";
        const RAW: &str = r#"/raw\t"#;
        pub static STAT: &str = "/stat";
        pub const CHAINED: &str = crate::consts::BASE;
        const BARE: &str = API;
        fn handler() {}
        RUST
      imports.consts["API"].should eq(Noir::RustUseImports::ConstValue.new("/api/v1", false))
      imports.consts["ESC"].should eq(Noir::RustUseImports::ConstValue.new("/a\tb", false))
      imports.consts["RAW"].should eq(Noir::RustUseImports::ConstValue.new("/raw\\t", false))
      imports.consts["STAT"].should eq(Noir::RustUseImports::ConstValue.new("/stat", false))
      imports.consts["CHAINED"].should eq(Noir::RustUseImports::ConstValue.new("crate::consts::BASE", true))
      imports.consts["BARE"].should eq(Noir::RustUseImports::ConstValue.new("API", true))
      imports.fns.keys.should eq(["handler"])
    end

    it "leaves out values it cannot read, static mut, other types and nested items" do
      imports = Noir::RustUseImports.parse(<<-RUST)
        const JOINED: &str = concat!("/jo", "ined");
        const OWNED: String = String::new();
        const BYTES: &[u8] = b"/b";
        static mut MUTABLE: &str = "/m";
        const N: usize = 3;
        struct Cfg;
        impl Cfg { pub const PREFIX: &'static str = "/assoc"; }
        mod inline { pub const INNER: &str = "/inner"; }
        fn f() { const LOCAL: &str = "/local"; }
        #[cfg(test)]
        const TEST_ONLY: &str = "/test";
        RUST
      imports.consts.should be_empty
    end

    it "drops a name two definitions bind to different values" do
      imports = Noir::RustUseImports.parse(<<-RUST)
        #[cfg(feature = "v2")]
        const TWIN: &str = "/v2";
        #[cfg(not(feature = "v2"))]
        const TWIN: &str = "/v1";
        #[cfg(feature = "v2")]
        const SAME: &str = "/same";
        #[cfg(not(feature = "v2"))]
        const SAME: &str = "/same";
        #[cfg(feature = "v2")]
        const MIXED: &str = concat!("/a", "b");
        #[cfg(not(feature = "v2"))]
        const MIXED: &str = "/ab";
        RUST
      imports.consts.keys.should eq(["SAME"])
    end

    it "keeps consts apart from fns and use names" do
      imports = Noir::RustUseImports.parse(<<-RUST)
        use crate::consts::API_PREFIX as RP;
        static routes: &str = "/s";
        fn routes() {}
        RUST
      imports.fns.has_key?("routes").should be_true
      imports.names["RP"].should eq("crate::consts::API_PREFIX")
      imports.consts.keys.should eq(["routes"])
    end
  end

  describe "tables" do
    it "records where each top-level const and static item starts" do
      source = <<-RUST
        pub const PAIRS: [(&str, u8); 1] = [("/é", 1)];
        static r#type: &[&str] = &["/b"];
        mod inline { const INNER: [&str; 1] = ["/c"]; }
        fn f() { const LOCAL: [&str; 1] = ["/d"]; }
        #[cfg(test)]
        const TEST_ONLY: [&str; 1] = ["/e"];
        RUST
      tables = Noir::RustUseImports.parse(source).tables
      tables.should eq({"PAIRS" => source.byte_index("pub const PAIRS"), "type" => source.byte_index("static r#type")})
    end

    it "maps a name that several items share to nil" do
      tables = Noir::RustUseImports.parse(<<-RUST).tables
        #[cfg(feature = "a")]
        const TWIN: [&str; 1] = ["/a"];
        #[cfg(feature = "b")]
        const TWIN: [&str; 1] = ["/b"];
        #[cfg(feature = "c")]
        static TWIN: [&str; 1] = ["/a"];
        RUST
      tables.should eq({"TWIN" => nil})
    end
  end
end
