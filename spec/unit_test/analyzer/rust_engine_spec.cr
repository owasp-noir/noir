require "../../spec_helper"
require "../../../src/analyzer/engines/rust_engine"

describe Analyzer::Rust::RustEngine do
  it "matches Rust grammar names for builder chains and recovered syntax" do
    seen = Set(String).new
    Noir::TreeSitter.parse_rust(<<-RUST) do |root|
      fn routes() -> Router { Router::new().route("/a", get(list)) }
      fn broken() { let = ???; }
      RUST
      Noir::TreeSitter.walk(root) do |node|
        kind = Noir::TreeSitter.node_type(node)
        Noir::TreeSitter.rust_node_type(node).should eq(kind)
        seen.add(kind)
      end
    end
    seen.should contain("call_expression")
    seen.should contain("ERROR")
  end

  it "checks the route attribute name even on qualified paths" do
    pattern = Analyzer::Rust::RustEngine::ROUTE_ATTRIBUTE
    "#[tokio::test] #[rocket::async_test] #[tracing::instrument()]".matches?(pattern).should be_false
    %(#[::actix_web::get("/live")]).matches?(pattern).should be_true
    "#[r#mod :: web :: POST { }]".matches?(pattern).should be_true
    "#[rocket:: /* comment */ get()]".matches?(pattern).should be_true
    "#[rocket /* comment */ ::get()]".matches?(pattern).should be_true
  end

  it "accepts raw verb names and bare server attributes in the route prefilter" do
    pattern = Analyzer::Rust::RustEngine::ROUTE_ATTRIBUTE
    %q(#[r#get("/live")]).matches?(pattern).should be_true
    "#[server]".matches?(pattern).should be_true
    "#[leptos::r#server]".matches?(pattern).should be_true
  end

  it "does not parse component files just because their bodies mention server or get" do
    source = %q(#[component] fn App() { let label = "server"; data.get(0); })
    source.matches?(Analyzer::Rust::RustEngine::ROUTE_ATTRIBUTE).should be_false
  end

  describe ".test_path?" do
    it "skips Cargo test modules named tests.rs" do
      Analyzer::Rust::RustEngine.test_path?("src/apps/todo/tests.rs").should be_true
    end
  end

  describe ".collect_cfg_test_regions" do
    it "treats braces inside a raw string as opaque so the region spans the whole block" do
      source = <<-RUST
        fn real() {
            Router::with_path("/real").get(real_handler);
        }

        #[cfg(test)]
        mod tests {
            #[test]
            fn renders() {
                let raw = r#"{ "openapi": { "paths": {} } }"#;
                Router::with_path("/test-only").get(test_handler);
            }
        }
        RUST

      regions = Analyzer::Rust::RustEngine.collect_cfg_test_regions(source)
      regions.size.should eq(1)
      start_byte, end_byte = regions[0]

      # The test-only route is registered *after* the brace-laden raw
      # string; without raw-string handling the region would close early
      # at a `}` inside the JSON and leak that route as an endpoint.
      test_route = source.byte_index("/test-only").not_nil!
      (test_route >= start_byte && test_route < end_byte).should be_true

      # The production route above the block stays outside the region.
      real_route = source.byte_index("/real").not_nil!
      (real_route >= start_byte && real_route < end_byte).should be_false
    end

    it "still closes a cfg(test) block that contains no raw strings" do
      source = <<-RUST
        #[cfg(test)]
        mod tests {
            fn t() { let x = 1; }
        }

        fn after() {}
        RUST

      regions = Analyzer::Rust::RustEngine.collect_cfg_test_regions(source)
      regions.size.should eq(1)
      _start_byte, end_byte = regions[0]
      after_byte = source.byte_index("fn after").not_nil!
      (after_byte >= end_byte).should be_true
    end

    it "captures brace-less test items without reaching following items" do
      source = <<-RUST
        #[cfg(test)]
        mod tests;
        #[cfg(test)]
        use crate::helpers::*;
        #[cfg(test)]
        const SIZES: [u8; 2] = [1, 2];

        #[get("/victim")]
        async fn victim() -> impl Responder {
            HttpResponse::Ok()
        }
        RUST

      regions = Analyzer::Rust::RustEngine.collect_cfg_test_regions(source)
      regions.size.should eq(3)
      _start_byte, end_byte = regions.last
      victim_byte = source.byte_index("#[get(\"/victim\")]").not_nil!
      (victim_byte >= end_byte).should be_true
    end

    it "opens no region for a cfg(test) struct field or enum variant" do
      source = <<-RUST
        struct Config {
            a: u8,
            #[cfg(test)]
            b: u8
        }
        enum Mode {
            Prod,
            #[cfg(test)]
            Mock
        }

        #[get("/after_struct_field")]
        async fn after() -> impl Responder {
            HttpResponse::Ok()
        }
        RUST

      Analyzer::Rust::RustEngine.collect_cfg_test_regions(source).should be_empty
    end

    it "treats cfg(all(.., test, ..)) as test-only, but not test under not() or any()" do
      source = <<-RUST
        #[cfg(all(test, feature = "integration"))]
        mod integration { fn a() {} }
        #[cfg(all(not(test), feature = "x"))]
        mod not_test { fn b() {} }
        #[cfg(any(test, feature = "x"))]
        mod any_test { fn c() {} }
        #[cfg(all(feature = "test"))]
        mod feature_named_test { fn d() {} }
        RUST

      regions = Analyzer::Rust::RustEngine.collect_cfg_test_regions(source)
      regions.size.should eq(1)
      start_byte, end_byte = regions[0]
      inside = source.byte_index("fn a").not_nil!
      (inside >= start_byte && inside < end_byte).should be_true
      (source.byte_index("fn b").not_nil! >= end_byte).should be_true
    end
  end
end
