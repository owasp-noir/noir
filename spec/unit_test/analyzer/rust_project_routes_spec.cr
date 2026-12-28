require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/rust/actix_web"
require "../../../src/analyzer/analyzers/rust/axum"
require "../../../src/analyzer/analyzers/rust/rocket"
require "../../../src/analyzer/analyzers/rust/salvo"
require "../../../src/analyzer/analyzers/rust/warp"

private def rust_project_routes(klass, source : String, other : String? = nil, *, callees = false)
  root = File.expand_path("virtual-rust-app")
  CodeLocator.instance.clear_all
  CodeLocator.instance.register_file(File.join(root, "src/main.rs"), source)
  CodeLocator.instance.register_file(File.join(root, "src/users.rs"), other) if other
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  options["include_callee"] = YAML::Any.new(callees)
  klass.new(options).analyze
ensure
  CodeLocator.instance.clear_all
end

describe "Rust project route composition", tags: "functional" do
  it "uses the requested Axum function when handlers share a line" do
    routes = rust_project_routes(Analyzer::Rust::Axum,
      %(mod users; fn app() { Router::new().route("/me", get(users::me)); }),
      <<-RUST, callees: true)
        // 사용자
        pub fn other() { unrelated(); } pub fn me(agent: TypedHeader<UserAgent>) {
            load_user();
        }
        RUST
    route = routes.first
    route.handler.try(&.name).should eq("me")
    route.handler.try(&.line).should eq(2)
    route.params.map(&.name).should eq(["User-Agent"])
    route.callees.map { |call| {call.name, call.line} }.should eq([{"load_user", 3}])
  end

  it "keeps handler locations and parameters from a large Axum router module" do
    handlers = "// " + ("x" * (512 * 1024)) + "\n" + <<-RUST
      pub fn me(agent: TypedHeader<UserAgent>) { load_user(); }
      pub fn app() { Router::new().merge(other()); }
      RUST
    routes = rust_project_routes(Analyzer::Rust::Axum,
      %(mod users; fn app() { Router::new().route("/me", get(users::me)); }),
      handlers, callees: true)
    route = routes.find! { |entry| entry.url == "/me" }
    route.handler.try(&.line).should eq(2)
    route.params.map(&.name).should eq(["User-Agent"])
    route.callees.map { |call| {call.name, call.line} }.should eq([{"load_user", 2}])
  end

  it "keeps raw Axum handler spelling after resolving an import alias" do
    routes = rust_project_routes(Analyzer::Rust::Axum,
      %(mod users; use users::r#match as lookup; fn app() { Router::new().route("/me", get(lookup)); }),
      "// a raw identifier\npub fn r#match() {}")
    routes.first.handler.try(&.name).should eq("r#match")
    routes.first.handler.try(&.line).should eq(2)
  end

  it "keeps Actix handler and callee lines across multiline declarations" do
    routes = rust_project_routes(Analyzer::Rust::ActixWeb,
      %(mod users; fn app() { App::new().route("/me", web::get().to(users::show)); }),
      <<-RUST, callees: true)
        pub fn other() {}
        pub async fn
        show() {
            load_user();
        }
        RUST
    routes.first.handler.try(&.line).should eq(3)
    routes.first.callees.map { |call| {call.name, call.line} }.should eq([{"load_user", 4}])
  end

  it "keeps commented and qualified attributes and spaced builder arguments" do
    rocket = rust_project_routes(Analyzer::Rust::Rocket,
      %(#[rocket::get /* note */ ("/live")] fn live() {}))
    rocket.map(&.url).should eq(["/live"])
    actix = rust_project_routes(Analyzer::Rust::ActixWeb, <<-RUST)
      #[actix_web::get("/live")] fn live() {}
      fn app() { App::new().route /* page */ ("/page", web::post().to(save)); }
      RUST
    actix.map(&.url).sort!.should eq(["/live", "/page"])
  end

  it "normalizes relative and empty Actix resources without a scope index" do
    routes = rust_project_routes(Analyzer::Rust::ActixWeb, <<-RUST)
      fn register(cfg: &mut web::ServiceConfig) {
          cfg.service(web::resource("stats").route(web::get().to(stats)));
          cfg.service(web::resource("").route(web::get().to(index)));
      }
      RUST
    routes.map(&.url).sort!.should eq(["/", "/stats"])
  end

  it "visits both ends of long Actix chains without losing their scope" do
    chain = String.build do |io|
      550.times { |i| io << %(.route("/p#{i}", web::get().to(index))) }
    end
    routes = rust_project_routes(Analyzer::Rust::ActixWeb,
      %(fn register(cfg: &mut web::ServiceConfig) { cfg.service(web::scope("/api")#{chain}); }))
    routes.size.should eq(550)
    routes.first.url.should eq("/api/p549")
    routes.last.url.should eq("/api/p0")
  end

  it "keeps Actix service mounts across whitespace and comments" do
    main = <<-RUST
      mod users;
      fn serve() {
          App::new().service /* outer */ (
              web::scope /* scope */ ("/v1").service
                  (users::show));
      }
      RUST
    routes = rust_project_routes(Analyzer::Rust::ActixWeb, main, %(#[get("/user")] pub async fn show() {}))
    routes.map(&.url).should eq(["/v1/user"])
  end

  it "keeps Actix configure mounts with trivia before the argument" do
    main = <<-RUST
      mod users;
      fn serve() {
          App::new().service(web::scope("/v1").configure /* routes */ (users::register));
      }
      RUST
    routes = rust_project_routes(Analyzer::Rust::ActixWeb, main, <<-RUST)
      pub fn register(cfg: &mut web::ServiceConfig) {
          cfg.route("/user", web::get().to(show));
      }
      RUST
    routes.map(&.url).should eq(["/v1/user"])
  end

  it "reads static Actix registrations from an invoked application macro once" do
    routes = rust_project_routes(Analyzer::Rust::ActixWeb, <<-RUST)
      // 사용자
      #[macro_export]
      macro_rules! build_app {
          ($state:expr) => {
              App::new().app_data($state)
                  .service(web::resource("/live").route(web::get().to(live)))
                  .service(web::scope("/api").route("/save", web::post().to(save)))
                  .route($state, web::get().to(other))
          };
      }
      fn live() {}
      fn save() {}
      fn serve() { build_app!(state); build_app!(other); }
      RUST
    routes.map { |r| {r.method, r.url, r.handler.try(&.name), r.details.code_paths.first.line} }.sort_by!(&.[1]).should eq([
      {"POST", "/api/save", "save", 7},
      {"GET", "/live", "live", 6},
    ])
  end

  it "resolves macro crate constants and constrained path parameters" do
    routes = rust_project_routes(Analyzer::Rust::ActixWeb, <<-RUST)
      const TARGET: &str = "/item/{item:[a-f0-9]{32}}/{page:[0-9]{1,3}}";
      macro_rules! make {
          () => { App::new().service(web::resource($crate::TARGET).route(web::get().to(load))) }
      }
      fn serve() { make!(); }
      RUST
    routes.map(&.url).should eq(["/item/{item}/{page}"])
    routes.first.params.map(&.name).should eq(["item", "page"])
  end

  it "does not treat an unknown resource as its enclosing scope" do
    routes = rust_project_routes(Analyzer::Rust::ActixWeb, <<-RUST)
      fn serve() {
          App::new().service(web::scope("/api")
              .service(web::resource(dynamic()).route(web::post().to(save)))
              .service(web::resource(&prefix("/path")).to(save))
              .service(web::resource("").route(web::get().to(index))));
      }
      RUST
    routes.map { |r| {r.method, r.url} }.should eq([{"GET", "/api"}])
  end

  it "keeps literal empty resources at each level of a nested Actix scope" do
    routes = rust_project_routes(Analyzer::Rust::ActixWeb, <<-RUST)
      fn configure(cfg: &mut web::ServiceConfig) {
          cfg.service(web::scope("/objects")
              .service(web::resource("").route(web::get().to(index)))
              .service(web::scope("/{id}").service(web::resource(r"")
                  .route(web::get().to(show)).route(web::delete().to(remove)))));
      }
      RUST
    routes.map { |r| {r.method, r.url} }.sort!.should eq([
      {"DELETE", "/objects/{id}"}, {"GET", "/objects"}, {"GET", "/objects/{id}"},
    ])
  end

  it "ignores unused, shadowed, qualified, test-only and multi-arm App macros" do
    routes = rust_project_routes(Analyzer::Rust::ActixWeb, <<-RUST)
      macro_rules! unused { () => { App::new().route("/unused", web::get().to(h)) } }
      macro_rules! mock { () => { App::new().route("/mock", web::get().to(h)) } }
      macro_rules! choice {
          (a) => { App::new().route("/a", web::get().to(h)) };
          (b) => { App::new().route("/b", web::get().to(h)) };
      }
      macro_rules! duplicate { () => { App::new().route("/first", web::get().to(h)) } }
      macro_rules! duplicate { () => { App::new().route("/second", web::get().to(h)) } }
      #[cfg(test)]
      fn test_app() { mock!(); }
      fn serve() {
          other::unused!(); choice!(a); duplicate!();
          App::new().route("/live", web::get().to(h));
      }
      RUST
    routes.map(&.url).should eq(["/live"])
  end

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
