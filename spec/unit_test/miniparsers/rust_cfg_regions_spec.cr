require "spec"
require "../../../src/miniparsers/rust_cfg"

describe "Rust cfg test regions" do
  it "drops only complete trailing test modules with their attributes" do
    production = "fn live() { let _ = \"#[cfg(test)] mod fake {}\"; }\r\n"
    source = production + <<-RUST
      #[cfg(feature = "shard")] #[cfg(test)] mod first { /* } */ }
      // more tests
      #[cfg(test)] mod second;
      RUST
    Noir::RustCfg.without_test_modules(source).should eq(production)
  end

  it "preserves byte and line offsets after interior test modules" do
    source = "fn start() {}\r\n#[cfg(test)] mod hidden {\r\n" +
             ("fn helper() { let _ = \"사용자}\"; }\r\n" * 200) +
             "}\r\nfn live() {}\r\n#[cfg(test)] mod tail {}"
    result = Noir::RustCfg.without_test_modules(source)
    result.should_not contain("helper")
    result.should_not contain("tail")
    result.byte_index("fn live").should eq(source.byte_index("fn live"))
    result.count('\n').should eq(source.count('\n'))
    result.count('\r').should eq(source.count('\r'))
    result.should end_with("}\r\nfn live() {}\r\n")
  end

  it "keeps code after a test module and does not cut an enclosing item" do
    [
      "#[cfg(test)] mod hidden {} fn live() {}",
      "mod nested { #![cfg(test)] fn helper() {} }",
      "#[cfg(test)] mod incomplete {",
      "#[cfg(any(test, feature = \"live\"))] mod live {}",
    ].each do |source|
      Noir::RustCfg.without_test_modules(source).should be(source)
    end
  end

  it "keeps commented raw cfg attributes and ignores cfg bindings" do
    source = %q(#[r#cfg /* gate */ (test)] fn hidden() {} fn live(cfg: Config) {})
    regions = Noir::RustCfg.test_regions(source)
    regions.size.should eq(1)
    Noir::RustCfg.region_contains_byte?(source.byte_index("fn live").not_nil!, regions).should be_false
    Noir::RustCfg.test_regions(%q(#[derive(Clone)] struct State { cfg: Config })).should be_empty
  end

  it "excludes a test body after additional attributes with braced arguments" do
    source = %q(#[get("/before")] #[cfg(test)] #[helper({ nested() })] fn hidden() { route("/hidden"); } fn live() {})
    regions = Noir::RustCfg.test_regions(source)
    regions.size.should eq(1)
    regions[0][0].should eq(0)
    Noir::RustCfg.region_contains_byte?(source.byte_index("/hidden").not_nil!, regions).should be_true
    Noir::RustCfg.region_contains_byte?(source.byte_index("fn live").not_nil!, regions).should be_false
  end

  it "does not extend a field attribute into a later enum variant" do
    source = %q(enum Mode { #[cfg(test)] Mock, Live { callback: fn() } } fn live() {})
    Noir::RustCfg.test_regions(source).should be_empty
  end

  it "does not extend a field attribute into a following closure initializer" do
    source = %q(struct S { #[cfg(test)] r#where: u8, live: fn() } fn live() { let x = || {}; })
    Noir::RustCfg.test_regions(source).should be_empty
  end

  it "ignores braces and quotes in Unicode character literals" do
    source = %q(#[cfg(test)] fn hidden() { let a = '🦀'; let b = '"'; route("/hidden"); } fn live() {})
    regions = Noir::RustCfg.test_regions(source)
    regions.size.should eq(1)
    Noir::RustCfg.region_contains_byte?(source.byte_index("/hidden").not_nil!, regions).should be_true
    Noir::RustCfg.region_contains_byte?(source.byte_index("fn live").not_nil!, regions).should be_false
  end

  it "keeps a cfg predicate inside a raw string opaque" do
    source = %q(#[cfg(all(feature = r#"value", test, "tail"#))] fn live() {})
    Noir::RustCfg.test_regions(source).should be_empty
  end

  it "supports comments between attribute tokens and a trailing predicate comma" do
    source = %q(# /* a */ [ /* b */ cfg /* c */ (test,)] fn hidden() {} fn live() {})
    regions = Noir::RustCfg.test_regions(source)
    regions.size.should eq(1)
    Noir::RustCfg.region_contains_byte?(source.byte_index("fn hidden").not_nil!, regions).should be_true
  end

  it "ignores cfg examples in comments, raw strings and escaped strings" do
    source = <<-RUST
      // #[cfg(test)] fn comment() {}
      /* #[cfg(test)] mod example {} */
      const EXAMPLE: &str = r##"#[cfg(test)] fn example() {}"##;
      const OTHER: &str = "#[cfg(test)] fn example() {}";
      fn live() {}
      RUST
    Noir::RustCfg.test_regions(source).should be_empty
  end

  it "ends an inner module gate at its enclosing brace" do
    source = %q(mod hidden { #![allow(unused)] #![cfg(test)] fn route() {} } mod live { fn route() {} })
    regions = Noir::RustCfg.test_regions(source)
    regions.size.should eq(1)
    regions[0][0].should eq(source.byte_index("#![allow"))
    Noir::RustCfg.region_contains_byte?(source.byte_index("fn route").not_nil!, regions).should be_true
    Noir::RustCfg.region_contains_byte?(source.byte_index("mod live").not_nil!, regions).should be_false
  end

  it "excludes the rest of a crate with an inner test gate" do
    source = %q(#![cfg(test)] fn hidden() {} fn also_hidden() {})
    Noir::RustCfg.test_regions(source).should eq([{0, source.bytesize}])
  end

  it "coalesces nested test attributes into the enclosing region" do
    source = "#[cfg(test)] mod outer { " * 500 + "fn hidden() {}" + "}" * 500 + " fn live() {}"
    regions = Noir::RustCfg.test_regions(source)
    regions.size.should eq(1)
    Noir::RustCfg.region_contains_byte?(source.byte_index("fn live").not_nil!, regions).should be_false
  end

  it "keeps many disjoint inner gates sorted and isolated" do
    source = (0...500).map { |i| "mod m#{i} { #![cfg(test)] fn hidden() {} } fn live#{i}() {}" }.join('\n')
    regions = Noir::RustCfg.test_regions(source)
    regions.size.should eq(500)
    regions.each_cons_pair do |left, right|
      left[1].should be <= right[0]
    end
    Noir::RustCfg.region_contains_byte?(source.byte_index("fn live499").not_nil!, regions).should be_false
  end

  it "uses byte offsets after non-ASCII code and comments" do
    source = "// 한글 🦀\nfn café() {}\n#[cfg(test)] fn hidden() {}\nfn live() {}"
    regions = Noir::RustCfg.test_regions(source)
    regions[0][0].should eq(source.byte_index("#[cfg"))
    regions[0][1].should eq(source.byte_index("\nfn live"))
  end

  it "ends braceless items without covering their production sibling" do
    source = %q(#[cfg(test)] const X: [u8; 2] = [1, 2]; #[cfg(test)] mod hidden; fn live() {})
    regions = Noir::RustCfg.test_regions(source)
    regions.size.should eq(2)
    Noir::RustCfg.region_contains_byte?(source.byte_index("fn live").not_nil!, regions).should be_false
  end

  it "skips braced expressions inside an attributed function parameter list" do
    source = %q(#[cfg(test)] fn hidden(x: [u8; { 2 }], y: [u8; (1 < 2) as usize]) -> [u8; (1 < 2) as usize] { route("/hidden"); [0] } fn live() {})
    regions = Noir::RustCfg.test_regions(source)
    Noir::RustCfg.region_contains_byte?(source.byte_index("/hidden").not_nil!, regions).should be_true
    Noir::RustCfg.region_contains_byte?(source.byte_index("fn live").not_nil!, regions).should be_false
  end

  it "supports raw identifiers for cfg attributes" do
    Noir::RustCfg.test_regions("#[r#cfg(test)] fn hidden() {}").size.should eq(1)
  end

  it "keeps commas in generic function headers inside the test item" do
    source = %q(#[cfg(test)] fn hidden<T: Fn() -> (), U>() where T: Send, U: Sync { route("/hidden"); } fn live() {})
    regions = Noir::RustCfg.test_regions(source)
    regions.size.should eq(1)
    Noir::RustCfg.region_contains_byte?(source.byte_index("/hidden").not_nil!, regions).should be_true
    Noir::RustCfg.region_contains_byte?(source.byte_index("fn live").not_nil!, regions).should be_false
  end

  it "skips const generic blocks before an attributed function body" do
    source = %q(#[cfg(test)] fn hidden<T>() -> Wrapper<fn() -> (), Other<{ 2 }>> where T: Send, T: Sync { route("/hidden"); } fn live() {})
    regions = Noir::RustCfg.test_regions(source)
    Noir::RustCfg.region_contains_byte?(source.byte_index("/hidden").not_nil!, regions).should be_true
    Noir::RustCfg.region_contains_byte?(source.byte_index("fn live").not_nil!, regions).should be_false
  end

  it "stops scanning an unterminated cfg predicate conservatively" do
    source = "#[cfg(all(" * 2000 + "fn live() {}"
    Noir::RustCfg.test_regions(source).should be_empty
  end

  it "leaves malformed and incomplete cfg attributes unclassified" do
    ["#[cfg(all(test unix))] fn live() {}", "#[cfg(test) fn live() {}", "#[cfg(test)] fn incomplete() {",
     "#[cfg(test)] mod m { " * 1000, "mod m { #![cfg(test)] " * 1000,
     "#[cfg(test)] fn incomplete() " * 1000].each do |source|
      Noir::RustCfg.test_regions(source).should be_empty
    end
  end

  it "uses half-open membership at adjacent region boundaries" do
    regions = [{2, 5}, {5, 8}, {10, 12}]
    [-1, 0, 1, 8, 9, 12, 100].each { |byte| Noir::RustCfg.region_contains_byte?(byte, regions).should be_false }
    [2, 4, 5, 7, 10, 11].each { |byte| Noir::RustCfg.region_contains_byte?(byte, regions).should be_true }
    Noir::RustCfg.region_contains_byte?(0, [] of Tuple(Int32, Int32)).should be_false
  end
end
