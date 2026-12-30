require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/rust/axum"

private def axum_alias_routes(source : String)
  root = File.expand_path("virtual-axum-method-aliases")
  CodeLocator.instance.clear_all
  CodeLocator.instance.register_file(File.join(root, "src/main.rs"), source)
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  Analyzer::Rust::Axum.new(options).analyze
ensure
  CodeLocator.instance.clear_all
end

describe "Axum method constructor aliases" do
  %w[get post put delete patch head options trace connect query].each do |verb|
    {
      "renamed import" => "use axum::routing::#{verb} as dispatch; fn app() -> Router { Router::new().route(\"/item\", dispatch(handle)) }",
      "module alias"   => "use axum::routing as methods; fn app() -> Router { Router::new().route(\"/item\", methods::#{verb}(handle)) }",
      "block import"   => "fn app() -> Router { use axum::routing::#{verb} as dispatch; Router::new().route(\"/item\", dispatch(handle)) }",
      "generic alias"  => "use axum::routing::#{verb} as dispatch; fn app() -> Router { Router::new().route(\"/item\", dispatch::<_, _, ()>(handle)) }",
      "function value" => "use axum::routing::#{verb}; fn app() -> Router { let first = #{verb}; let dispatch = first; Router::new().route(\"/item\", dispatch(handle)) }",
    }.each do |context, builder|
      it "resolves #{verb.upcase} through #{context}" do
        endpoints = axum_alias_routes("use axum::Router; async fn handle() {} " + builder)
        endpoints.map { |e| {e.url, e.method, e.handler.try(&.name)} }.should eq([{"/item", verb.upcase, "handle"}])
      end
    end
  end

  it "resolves aliased on and service constructors" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::{Router, routing::{on as select, post_service as service, MethodFilter as Filter}};
      fn app() -> Router {
          Router::new().route("/on", select(Filter::CONNECT.or(Filter::POST), handle))
              .route("/service", service(svc))
      }
      async fn handle() {}
      RUST
    endpoints.map { |e| {e.url, e.method} }.sort!.should eq([{"/on", "CONNECT"}, {"/on", "POST"}, {"/service", "POST"}])
  end

  it "keeps an inner import separate from the outer constructor alias" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::{Router, routing::post as dispatch};
      fn first() -> Router {
          use axum::routing::delete as dispatch;
          Router::new().route("/inner", dispatch(handle))
      }
      fn second() -> Router { Router::new().route("/outer", dispatch(handle)) }
      async fn handle() {}
      RUST
    endpoints.map { |e| {e.url, e.method} }.sort!.should eq([{"/inner", "DELETE"}, {"/outer", "POST"}])
  end
  it "resolves absolute imports and generic calls through a module alias" do
    endpoints = axum_alias_routes(<<-RUST)
      use ::axum::{Router, routing::{post as submit, self as methods}};
      fn app() -> Router {
          Router::new().route("/absolute", submit(handle))
              .route("/generic", methods::delete::<_, _, ()>(handle))
      }
      async fn handle() {}
      RUST
    endpoints.map { |e| {e.url, e.method} }.sort!.should eq([{"/absolute", "POST"}, {"/generic", "DELETE"}])
  end

  it "preserves handler identity across a chain following an aliased constructor" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::{Router, routing::post as submit};
      fn app() -> Router {
          Router::new().route("/item", submit(first).delete(second).layer(layer))
      }
      async fn first() {}
      async fn second() {}
      RUST
    endpoints.map { |e| {e.method, e.handler.try(&.name)} }.sort_by!(&.[0]).should eq([{"DELETE", "second"}, {"POST", "first"}])
  end

  it "resolves a function value at the initializer's import scope" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::{Router, routing::post as submit};
      fn app() -> Router {
          let outer = submit;
          {
              use axum::routing::delete as submit;
              let inner = submit;
              Router::new().route("/inner", inner(handle)).route("/outer", outer(handle))
          }
      }
      async fn handle() {}
      RUST
    endpoints.map { |e| {e.url, e.method} }.sort!.should eq([{"/inner", "DELETE"}, {"/outer", "POST"}])
  end

  it "keeps inline module imports separate" do
    endpoints = axum_alias_routes(<<-RUST)
      mod left {
          use axum::{Router, routing::post as submit};
          pub fn app() -> Router { Router::new().route("/left", submit(handle)) }
          async fn handle() {}
      }
      mod right {
          use axum::{Router, routing::delete as submit};
          pub fn app() -> Router { Router::new().route("/right", submit(handle)) }
          async fn handle() {}
      }
      RUST
    endpoints.map { |e| {e.url, e.method} }.sort!.should eq([{"/left", "POST"}, {"/right", "DELETE"}])
  end

  it "does not infer an imported constructor through a shadowing parameter" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::{Router, routing::post as submit};
      fn app(submit: fn(Handler) -> MethodRouter) -> Router {
          Router::new().route("/item", submit(handle))
      }
      async fn handle() {}
      RUST
    endpoints.map(&.method).should_not contain("POST")
  end

  it "does not resolve a mutable function value using a stale initializer" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::{Router, routing::{post, delete}};
      fn app() -> Router {
          let mut submit = post;
          submit = delete;
          Router::new().route("/item", submit(handle))
      }
      async fn handle() {}
      RUST
    endpoints.map(&.method).should_not contain("POST")
  end

  it "follows a local helper named after a verb instead of treating it as an import" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::{Router, routing::get};
      fn post() -> MethodRouter { get(handle) }
      fn app() -> Router {
          let submit = post;
          Router::new().route("/local", submit()).route("/direct", post())
      }
      async fn handle() {}
      RUST
    endpoints.map { |e| {e.url, e.method} }.sort!.should eq([{"/direct", "GET"}, {"/local", "GET"}])
  end

  it "preserves constructors in the legacy axum handler module" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::{Router, handler::{get, post as submit}};
      fn app() -> Router {
          Router::new().route("/old", get(handle).delete(other))
              .route("/alias", submit(handle))
      }
      async fn handle() {}
      async fn other() {}
      RUST
    endpoints.map { |e| {e.url, e.method} }.sort!.should eq([{"/alias", "POST"}, {"/old", "DELETE"}, {"/old", "GET"}])
  end

  it "lets a block import shadow a module-level helper with a verb name" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::Router;
      fn post() -> MethodRouter { axum::routing::get(handle) }
      fn app() -> Router {
          use axum::routing::post;
          Router::new().route("/item", post(handle))
      }
      async fn handle() {}
      RUST
    endpoints.map(&.method).should eq(["POST"])
  end
  it "resolves constructor aliases in a long inline-module builder chain" do
    source = String.build do |io|
      io << "mod api { use axum::{Router, routing::post as submit}; async fn handle() {} fn app() -> Router { Router::new()"
      6000.times { |i| io << ".route(\"/r#{i}\", submit(handle))" }
      io << " } }"
    end
    endpoints = axum_alias_routes(source)
    endpoints.size.should eq(6000)
    endpoints.map(&.method).uniq!.should eq(["POST"])
    endpoints.map(&.url).uniq!.size.should eq(6000)
  end
  {
    "for pattern"   => "let mut r = Router::new(); for dispatch in [axum::routing::get] { r = r.route(\"/item\", dispatch(handle)); } r",
    "match pattern" => "match Some(axum::routing::get) { Some(dispatch) => Router::new().route(\"/item\", dispatch(handle)), None => Router::new() }",
    "mutable alias" => "let mut dispatch = axum::routing::get; dispatch = axum::routing::get; Router::new().route(\"/item\", dispatch(handle))",
  }.each do |context, body|
    it "does not use an outer constructor import hidden by a #{context}" do
      endpoints = axum_alias_routes("use axum::{Router, routing::post as dispatch}; async fn handle() {} fn app() -> Router { #{body} }")
      endpoints.map { |e| {e.url, e.method} }.should eq([{"/item", "GET"}])
    end
  end

  it "does not use an outer constructor import hidden by a destructured parameter" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::{Router, routing::post as dispatch};
      fn app((dispatch,): (Callback,)) -> Router {
          Router::new().route("/item", dispatch(handle))
      }
      async fn handle() {}
      RUST
    endpoints.map { |e| {e.url, e.method} }.should eq([{"/item", "GET"}])
  end

  it "keeps an if-let binding out of the else branch's constructor scope" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::{Router, routing::post as dispatch};
      fn app(enabled: bool) -> Router {
          if let Some(dispatch) = enabled.then_some(axum::routing::get) {
              Router::new().route("/inner", dispatch(handle))
          } else {
              Router::new().route("/outer", dispatch(handle))
          }
      }
      async fn handle() {}
      RUST
    endpoints.map { |e| {e.url, e.method} }.sort!.should eq([{"/inner", "GET"}, {"/outer", "POST"}])
  end
  %w[const static].each do |kind|
    it "does not use an outer constructor import hidden by a #{kind} function value" do
      endpoints = axum_alias_routes(<<-RUST)
        use axum::{Router, routing::post as dispatch};
        fn app() -> Router {
            #{kind} dispatch: Callback = read;
            Router::new().route("/item", dispatch(handle))
        }
        fn read() -> MethodRouter { axum::routing::get(handle) }
        async fn handle() {}
        RUST
      endpoints.map { |e| {e.url, e.method} }.should eq([{"/item", "GET"}])
    end
  end
  it "keeps module and function names in their separate Rust namespaces" do
    endpoints = axum_alias_routes(<<-RUST)
      mod delete { pub async fn handle() {} }
      use axum::{Router, routing::delete};
      fn app() -> Router { Router::new().route("/item", delete(delete::handle)) }
      RUST
    endpoints.map { |e| {e.url, e.method, e.handler.try(&.name)} }.should eq([{"/item", "DELETE", "handle"}])
  end

  it "does not let a block-local module hide an imported free function" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::{Router, routing::delete};
      fn app() -> Router {
          mod delete {}
          Router::new().route("/item", delete(handle))
      }
      async fn handle() {}
      RUST
    endpoints.map { |e| {e.url, e.method} }.should eq([{"/item", "DELETE"}])
  end

  it "keeps axum-codec constructors and resolves their aliases" do
    endpoints = axum_alias_routes(<<-RUST)
      use axum::Router;
      use axum_codec::routing::{get, post as submit};
      fn app() -> Router {
          Router::new().route("/read", get(read).into()).route("/write", submit(save).into())
      }
      async fn read() {}
      async fn save() {}
      RUST
    endpoints.map { |e| {e.url, e.method, e.handler.try(&.name)} }.sort_by!(&.[0]).should eq([{"/read", "GET", "read"}, {"/write", "POST", "save"}])
  end
end
