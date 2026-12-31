require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/rust/leptos"

private def legacy_server_endpoints(attribute : String) : Array(Endpoint)
  base = File.expand_path("./spec/functional_test/fixtures/rust/leptos")
  locator = CodeLocator.instance
  locator.clear_all
  locator.register_file(File.join(base, "Cargo.toml"), <<-TOML)
    [package]
    name = "legacy_literals"
    version = "0.1.0"
    [dependencies]
    leptos = "0.7"
    TOML
  locator.register_file(File.join(base, "src", "virtual.rs"), <<-RUST)
    use leptos::prelude::*;
    #{attribute}
    async fn lookup(term: String) -> Result<(), ServerFnError> { Ok(()) }
    RUST
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(base)])
  Analyzer::Rust::Leptos.new(options).analyze
ensure
  CodeLocator.instance.clear_all
end

describe "Rust server literal compatibility", tags: "functional" do
  # server_fn_macro v0.7.8 stringifies the endpoint token before building
  # its path. Prefix literals are emitted as expressions and decode normally.
  # https://github.com/leptos-rs/leptos/blob/v0.7.8/server_fn_macro/src/lib.rs
  it "preserves the legacy spelling of a raw endpoint token" do
    endpoints = legacy_server_endpoints(%q(#[server(endpoint = r#"lookup"#)]))
    endpoints.map(&.url).should eq([%q(/api/r#"lookup"#)])
  end

  it "preserves the legacy spelling of an escaped endpoint token" do
    endpoints = legacy_server_endpoints(%q(#[server(endpoint = "\x6cist")]))
    endpoints.map(&.url).should eq([%q(/api/\x6cist)])
  end

  it "decodes a raw prefix while retaining the endpoint spelling" do
    endpoints = legacy_server_endpoints(%q(#[server(prefix = r#"/raw"#, endpoint = "lookup")]))
    endpoints.map(&.url).should eq(["/raw/lookup"])
    endpoints.first.params.map { |param| {param.name, param.param_type} }.should eq([{"term", "form"}])
  end

  it "does not turn an unresolved prefix into a literal URL" do
    legacy_server_endpoints("#[server(prefix = DYNAMIC)]").should be_empty
  end
end
