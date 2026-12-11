require "../../spec_helper"
require "../../../src/models/code_locator"
require "../../../src/analyzer/analyzers/rust/axum"

# `RustEngine#resolve_rust_str`, seen through the axum adapter's nest prefix.
private def axum_urls(files : Hash(String, String)) : Array(String)
  temp_dir = File.tempname("rust_const_str")
  CodeLocator.instance.clear_all
  files.each do |relative, content|
    path = File.join(temp_dir, relative)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, content)
    CodeLocator.instance.register_file(path, content)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
  Analyzer::Rust::Axum.new(options).analyze.map(&.url).sort!
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(temp_dir) if temp_dir
end

describe "RustEngine#resolve_rust_str" do
  it "follows a const through a module, a glob import and an alias chain" do
    axum_urls({
      "src/consts.rs" => <<-RUST,
        pub const ROOT: &str = "/root";
        pub const MID: &str = ROOT;
        pub const TOP: &str = self::MID;
        RUST
      "src/main.rs" => <<-RUST,
        mod consts;
        use consts::*;
        fn a() -> Router { Router::new().route("/a", get(h)) }
        fn b() -> Router { Router::new().route("/b", get(h)) }
        fn app() -> Router { Router::new().nest(TOP, a()).nest(consts::ROOT, b()) }
        RUST
    }).should eq(["/root/a", "/root/b"])
  end

  it "leaves an alias cycle, a block-local use and an inline mod unresolved" do
    axum_urls({
      "src/main.rs" => <<-RUST,
        const LOOP_A: &str = LOOP_B;
        const LOOP_B: &str = LOOP_A;
        const P: &str = "/top";
        fn a() -> Router { Router::new().route("/a", get(h)) }
        fn b() -> Router { Router::new().route("/b", get(h)) }
        fn c() -> Router { Router::new().route("/c", get(h)) }
        fn app() -> Router {
            use other::P;
            Router::new().nest(LOOP_A, a()).nest(P, b())
        }
        mod inner {
            const P: &str = "/inner";
            pub fn app() -> Router { Router::new().nest(P, super::c()) }
        }
        RUST
    }).should eq(["/a", "/b", "/c"])
  end
end
