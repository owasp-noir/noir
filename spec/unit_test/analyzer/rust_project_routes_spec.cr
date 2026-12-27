require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/rust/axum"
require "../../../src/analyzer/analyzers/rust/rocket"
require "../../../src/analyzer/analyzers/rust/salvo"
require "../../../src/analyzer/analyzers/rust/warp"

private def rust_project_routes(klass, source : String, other : String? = nil)
  root = File.expand_path("virtual-rust-app")
  CodeLocator.instance.clear_all
  CodeLocator.instance.register_file(File.join(root, "src/main.rs"), source)
  CodeLocator.instance.register_file(File.join(root, "src/users.rs"), other) if other
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  klass.new(options).analyze
ensure
  CodeLocator.instance.clear_all
end

describe "Rust project route composition", tags: "functional" do
  it "keeps local Axum handlers separate through forwarding, nesting and merging" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn mount(p: &str, methods: MethodRouter<()>) -> Router {
          Router::new().route(p, methods)
      }
      fn read() -> Router {
          async fn handler(user: TypedHeader<UserAgent>) {}
          mount("/items", get(handler.layer(trace)))
      }
      fn write() -> Router {
          async fn handler(auth: TypedHeader<Authorization<Bearer>>) {}
          mount("/items", post(handler))
      }
      fn app() -> Router {
          Router::new().nest("/v1", Router::new().merge(read()).merge(write()))
      }
      RUST
    routes.map { |ep| {ep.method, ep.url, ep.params.map(&.name)} }.sort!.should eq([
      {"GET", "/v1/items", ["User-Agent"]},
      {"POST", "/v1/items", ["Authorization"]},
    ])
  end

  it "does not infer forwarding for shadowed, unrelated or test-only calls" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn mount(p: &str, m: MethodRouter) -> Router { Router::new().route(p, m) }
      fn other(p: &str, m: MethodRouter) -> Router { Router::new().route(p, get(show)) }
      fn run() {
          let mount = |p, m| ();
          mount("/shadow", post(save));
          other("/other", post(save));
          logger::mount("/log", post(save));
      }
      #[cfg(test)]
      fn test() { mount("/test", get(show)); }
      RUST
    routes.should be_empty
  end

  it "preserves a cross-file Axum mount with comments before arguments" do
    routes = rust_project_routes(Analyzer::Rust::Axum,
      %(mod users; fn app() -> Router { Router::new().nest /* base */ ("/v2", users::build()) }),
      %(pub fn build() -> Router { Router::new().route /* public */ ("/list", get(list)) }))
    routes.map(&.url).should eq(["/v2/list"])
  end

  it "finds Salvo goals under middleware and ignores unrelated builders" do
    routes = rust_project_routes(Analyzer::Rust::Salvo, <<-RUST)
      fn app() {
          let options = IndexModel::builder().options(opts).build();
          let cache = Cache::new().get(key);
          Router::with_path("restricted").filter(method_filter).goal(guarded);
          Router::with_filter(custom).push(Router::with_path("child").goal(guarded));
          Router::with_hoop(check).goal(home)
              .push(Router::with_path("posts/{id}").goal(item));
      }
      RUST
    routes.size.should eq(14)
    routes.group_by(&.url).each_value { |group| group.map(&.method).sort!.should eq(ANY_ROUTE_HTTP_METHODS.sort) }
    items = routes.select(&.url.==("/posts/{id}"))
    items.size.should eq(7)
    items.map(&.params.map(&.name)).uniq!.should eq([["id"]])
  end

  it "keeps shared Warp paths and their method-specific params in lexical scope" do
    routes = rust_project_routes(Analyzer::Rust::Warp, <<-RUST)
      fn app() {
          let prefix = warp::path!("orders" / u32);
          let a = prefix.and(warp::get()).and(warp::header::<String>("trace"));
          let b = prefix.and(warp::post()).and(warp::body::json());
          {
              let prefix = warp::path("other");
              let c = prefix.and(warp::delete()).and(warp::cookie("sid"));
          }
      }
      RUST
    routes.map { |ep| {ep.method, ep.url, ep.params.map(&.name)} }.sort!.should eq([
      {"DELETE", "/other", ["sid"]},
      {"GET", "/orders/:param", ["param", "trace"]},
      {"POST", "/orders/:param", ["param", "body"]},
    ])
  end

  it "retains the same Warp filter under a prefix and at the root" do
    routes = rust_project_routes(Analyzer::Rust::Warp, <<-RUST)
      fn routes() {
          let list = warp::path!("list").map(show);
          let api = warp::path("api").and(list);
          let routes = warp::get().and(api.or(list));
      }
      RUST
    routes.map(&.url).sort!.should eq(["/api/list", "/list"])
  end

  it "keeps Rocket mounts in files without route attributes" do
    routes = rust_project_routes(Analyzer::Rust::Rocket,
      %(mod users; fn app() { rocket::build().mount("/api", routes![users::show]); }),
      %(#[get("/<id>")] fn show(id: u32) {}))
    routes.map(&.url).should eq(["/api/{id}"])
  end
end
