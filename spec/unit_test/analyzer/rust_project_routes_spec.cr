require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/rust/actix_web"
require "../../../src/analyzer/analyzers/rust/axum"
require "../../../src/analyzer/analyzers/rust/rocket"
require "../../../src/analyzer/analyzers/rust/salvo"
require "../../../src/analyzer/analyzers/rust/warp"

private def rust_project_routes(klass, source : String, other : String? = nil, *, callees = false, modules = {} of String => String)
  root = File.expand_path("virtual-rust-app")
  CodeLocator.instance.clear_all
  CodeLocator.instance.register_file(File.join(root, "src/main.rs"), source)
  CodeLocator.instance.register_file(File.join(root, "src/users.rs"), other) if other
  modules.each { |name, body| CodeLocator.instance.register_file(File.join(root, "src", name), body) }
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  options["include_callee"] = YAML::Any.new(callees)
  klass.new(options).analyze
ensure
  CodeLocator.instance.clear_all
end

describe "Rust project route composition", tags: "functional" do
  it "keeps local Axum mount constants scoped to their own use sites" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      const ROOT: &str = "/outer";
      fn first() -> Router {
          const ROOT: &str = "/one";
          let r = Router::new().route("/a", get(show));
          Router::new().nest(ROOT, r)
      }
      fn second() -> Router {
          const ROOT: &str = "/two";
          Router::new().nest(ROOT, Router::new().route("/b", post(save)))
      }
      fn third() -> Router {
          Router::new().nest(ROOT, Router::new().route("/c", get(show)))
      }
      RUST
    routes.map(&.url).sort!.should eq(["/one/a", "/outer/c", "/two/b"])
  end

  it "shares the only routing file with the utoipa index and still resolves external handlers" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, %(pub async fn show() {}))
      mod users;
      #[utoipa::path(get, path = "/ping")] fn ping() {}
      fn app() -> OpenApiRouter {
          let api = OpenApiRouter::new().routes(routes!(ping));
          OpenApiRouter::new().nest("/v1", api).route("/user", get(users::show))
      }
      RUST
    routes.map(&.url).sort!.should eq(["/user", "/v1/ping"])
    routes.find! { |e| e.url == "/user" }.handler.try(&.name).should eq("show")
  end

  it "keeps mount-only files and skips token trees without losing adjacent Axum builders" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn app() -> Router { Router::new().nest("/v1", users::routes()) }
      RUST
      pub fn routes() -> Router {
          template! { nested! { Router::new().route("/example", get(example)) } }
          Router::new().route("/show", get(show))
      }
      USERS
    routes.map(&.url).should eq(["/v1/show"])
  end

  it "follows re-exported modules through facades without mixing sibling routers" do
    modules = {
      "facade.rs"  => "pub use super::exports::*;",
      "exports.rs" => "pub use super::left::{self as users}; pub use super::right as admins;",
      "left.rs"    => %(pub fn routes() -> Router { Router::new().route("/list", get(list)) }),
      "right.rs"   => %(pub fn routes() -> Router { Router::new().route("/edit", post(edit)) }),
    }
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, modules: modules)
      pub mod left; pub mod right; mod exports; mod facade;
      use facade::admins as staff;
      fn app() -> Router {
          Router::new().nest("/a", facade::users::routes()).nest("/b", staff::routes())
      }
      RUST
    routes.map(&.url).sort!.should eq(["/a/list", "/b/edit"])
  end

  it "stops at private or cyclic intermediate module aliases" do
    modules = {
      "facade.rs" => "use super::users as hidden; pub use super::facade as cycle;",
      "users.rs"  => %(pub fn routes() -> Router { Router::new().route("/list", get(list)) }),
    }
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, modules: modules)
      mod users; mod facade;
      fn app() -> Router {
          Router::new().nest("/a", facade::hidden::routes()).nest("/b", facade::cycle::missing())
      }
      RUST
    routes.map(&.url).should eq(["/list"])
  end

  it "composes mounts through successive let bindings and a local path constant" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, %(pub fn routes() -> Router { Router::new().route("/x", get(x)) }))
      mod users;
      fn app() -> Router {
          const PREFIX: &'static str = "/v1";
          let public = Router::new().merge(users::routes());
          let api = Router::new().nest("/public", public);
          let parent = Router::new().merge(api);
          Router::new().nest(PREFIX, parent.clone()).nest("/v2", parent)
      }
      RUST
    routes.map(&.url).sort!.should eq(["/v1/public/x", "/v2/public/x"])
  end

  it "recognizes a root get_service router returned by a fallback factory" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      use axum::{Router, routing::get_service as files};
      fn assets() -> Router { Router::new().nest_service("/", files(svc)) }
      fn app() -> Router { Router::new().fallback_service(assets()) }
      RUST
    routes.map { |e| {e.url, e.method} }.uniq!.sort!.should eq([{"/*", "GET"}, {"/*", "HEAD"}])
  end

  it "checks imported service factories using the callee's imports" do
    modules = {
      "facade.rs" => "pub use super::files as assets;",
      "files.rs"  => <<-RUST,
        use tower_http::{services::ServeDir as Dir, set_header::SetResponseHeaderLayer as Header};
        pub fn serve() -> impl Service {
            let files = Dir::new("assets").precompressed_br();
            Header::if_not_present(name, value).layer(files)
        }
        RUST
    }
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, modules: modules)
      pub mod files; mod facade;
      fn spa() -> impl Service { facade::assets::serve() }
      fn app() -> Router { Router::new().fallback_service(spa()) }
      RUST
    routes.map(&.method).sort!.should eq(%w[GET HEAD])
  end

  it "does not use a file factory shadowed by an argument or block-local function" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn files() -> ServeDir { tower_http::services::ServeDir::new("public") }
      fn first(files: impl Fn() -> Service) -> Router {
          Router::new().fallback_service(files())
      }
      fn second() -> Router {
          fn files() -> Service { proxy() }
          Router::new().fallback_service(files())
      }
      RUST
    routes.size.should eq(14)
  end

  it "keeps additional methods when a returned method router gains a fallback" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn service() -> MethodRouter { axum::routing::get_service(files) }
      fn app() -> Router { Router::new().fallback_service(service().fallback(other)) }
      RUST
    routes.map(&.method).uniq!.size.should eq(7)
  end

  it "restricts file mounts and GET fallbacks but keeps opaque services broad" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      use tower_http::services::{ServeDir, ServeFile};
      use axum::routing::{get as read, get_service};
      fn app() -> Router {
          let dir = ServeDir::new("static");
          Router::new().route_service("/logo", ServeFile::new("logo.svg"))
              .nest_service("/assets", dir)
              .nest_service("/proxy", custom())
              .nest("/a", Router::new().fallback(read(handler)))
              .nest("/b", Router::new().fallback(get_service(files).handle_error(error)))
              .nest("/c", Router::new().fallback(read(handler).post(other)))
      }
      RUST
    methods = routes.group_by(&.url).transform_values(&.map(&.method).sort!)
    %w[/logo /assets/* /a/* /b/*].each { |path| methods[path].should eq(%w[GET HEAD]) }
    %w[/proxy/* /c/*].each { |path| methods[path].size.should eq(7) }
  end

  it "retains broad methods for uncertain service factories and local overrides" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      use tower_http::services::ServeDir;
      fn files() -> ServeDir { ServeDir::new("dist") }
      fn mixed() -> ServeDir {
          if flag { return other(); }
          ServeDir::new("assets")
      }
      fn other() -> ServeDir { files().call_fallback_on_method_not_allowed(true) }
      fn cycle() -> ServeDir { cycle() }
      fn app() -> Router {
          let files = || proxy;
          Router::new().nest("/a", Router::new().fallback_service(files()))
              .nest("/b", Router::new().fallback_service(mixed()))
              .nest("/c", Router::new().fallback_service(other()))
              .nest("/d", Router::new().fallback_service(cycle()))
      }
      RUST
    routes.group_by(&.url).transform_values(&.size).should eq({"/a/*" => 7, "/b/*" => 7, "/c/*" => 7, "/d/*" => 7})
  end

  it "keeps other structs available after a glob lookup misses a name" do
    root = File.expand_path("virtual-rust-globs")
    CodeLocator.instance.clear_all
    CodeLocator.instance.register_file(File.join(root, "src/main.rs"), <<-RUST)
      mod pages;
      mod users;
      use pages::*;
      use users::*;
      #[get("/items")]
      fn items(filter: web::Query<Filter>, page: web::Query<Page>) {}
      RUST
    CodeLocator.instance.register_file(File.join(root, "src/pages.rs"), "pub struct Page { pub offset: usize }")
    CodeLocator.instance.register_file(File.join(root, "src/users.rs"), "pub struct Filter { pub term: String }")
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(root)])
    routes = Analyzer::Rust::ActixWeb.new(options).analyze
    routes.first.params.map(&.name).sort!.should eq(["offset", "term"])
  ensure
    CodeLocator.instance.clear_all
  end

  it "resolves imported Axum factories without relocating other constructors" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      use users::Controller as Accounts;
      fn app() {
          Router::new()
              .nest("/users", Accounts::new())
              .nest("/staff", users::Staff::new())
              .nest("/missing", users::Missing::new());
      }
      RUST
      pub struct Controller;
      pub struct Staff;
      impl Controller {
          pub fn new() -> Router { Router::new().route("/me", get(me)) }
      }
      impl Staff {
          pub fn new() -> Router { Router::new().route("/list", get(list)) }
      }
      fn new() -> Router { Router::new().route("/free", get(free)) }
      USERS
    routes.map(&.url).sort!.should eq(["/free", "/staff/list", "/users/me"])
  end

  it "mounts Axum updates only on snapshots that can see them" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn app() -> Router {
          let mut api = Router::new().route("/read", get(read));
          let early = api.clone();
          #[cfg(test)] api = api.route("/fake", get(fake));
          api = api.route("/write", post(write));
          Router::new().nest("/early", early)
              .nest("/one", api.clone()).nest("/two", api)
      }
      RUST
    routes.map { |ep| {ep.method, ep.url} }.sort!.should eq([
      {"GET", "/early/read"}, {"GET", "/one/read"}, {"GET", "/two/read"},
      {"POST", "/one/write"}, {"POST", "/two/write"},
    ])
  end

  it "discards superseded Axum registrations without changing an earlier clone" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn app() -> Router {
          let mut api = Router::new().route("/one", get(read));
          let original = api.clone();
          api = api.route("/gone", post(write));
          api = Router::new().route("/two", get(other));
          Router::new().nest("/before", original).nest("/after", api)
      }
      RUST
    routes.map(&.url).sort!.should eq(["/after/two", "/before/one"])
  end

  it "resolves replacement Axum bindings and factories at their write sites" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn replacement() -> Router { Router::new().route("/two", post(write)) }
      fn app() -> Router {
          let mut api = Router::new().route("/old", get(old));
          let next = Router::new().route("/one", get(read));
          api = next;
          let saved = api.clone();
          api = replacement();
          Router::new().nest("/before", saved).nest("/after", api)
      }
      RUST
    routes.map(&.url).sort!.should eq(["/after/two", "/before/one"])
  end

  it "keeps Axum updates on shadowed bindings in their own blocks" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn app() -> Router {
          let mut api = Router::new();
          {
              let mut api = Router::new();
              api = api.route("/inside", post(write));
              let inner = Router::new().nest("/inner", api);
          }
          api = api.route("/outside", get(read));
          Router::new().nest("/outer", api)
      }
      RUST
    routes.map(&.url).sort!.should eq(["/inner/inside", "/outer/outside"])
  end

  it "follows Axum inputs by position through two factories and a reassignment" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn combine(left: Router, right: Router) -> Router {
          Router::new().nest("/l", left).nest("/r", right)
      }
      fn swap(a: Router, b: Router) -> Router {
          let saved = b;
          combine(saved, a)
      }
      fn app() -> Router {
          let mut api = Router::new().route("/one", get(one));
          let other = Router::new().route("/two", get(two));
          api = swap(api, other);
          Router::new().nest("/api", api)
      }
      RUST
    routes.map(&.url).sort!.should eq(["/api/l/two", "/api/r/one"])
  end

  it "uses the returned Axum router without descending into unused inputs" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn select(unused: Router, r: Router) -> Router { r.layer(middleware) }
      fn app() -> Router {
          Router::new().nest("/api", select(
              Router::new().route("/unused", get(unused)),
              Router::new().route("/live", post(write)),
          ))
      }
      RUST
    routes.map(&.url).should eq(["/api/live"])
  end

  it "composes an updated Axum router with a helper imported from another module" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      use users::wrap as install;
      fn app() -> Router {
          let mut api = Router::new().route("/one", get(one));
          api = api.route("/two", post(two));
          Router::new().nest("/api", install(state, api))
      }
      RUST
      pub fn wrap(state: State, input: Router) -> Router {
          Router::new().nest("/users", input).route("/status", get(status))
      }
      USERS
    routes.map(&.url).sort!.should eq(["/api/status", "/api/users/one", "/api/users/two"])
  end

  it "prefixes Axum subrouters merged by assignment across files" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn app() -> Router {
          let mut api = Router::new();
          api = api.merge(users::routes());
          Router::new().nest("/api", api)
      }
      RUST
      pub fn routes() -> Router { Router::new().route("/me", get(me)) }
      USERS
    routes.map(&.url).should eq(["/api/me"])
  end

  it "carries an outer prefix through a local Axum builder into a merged module" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn api() -> Router {
          Router::new().route("/ping", get(ping))
              .nest("/users", users::read().merge(users::write()))
      }
      fn app() -> Router { Router::new().nest("/v1", api()) }
      RUST
      pub fn read() -> Router { Router::new().route("/list", get(list)) }
      pub fn write() -> Router { Router::new().route("/add", post(add)) }
      USERS
    routes.map(&.url).sort!.should eq(["/v1/ping", "/v1/users/add", "/v1/users/list"])
  end

  it "preserves inline routes across conditional Axum block declarations" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn app() -> Router {
          Router::new().nest("/api", {
              let r = Router::new().route("/one", get(one));
              #[cfg(feature = "extra")]
              let r = r.route("/two", post(two));
              #[cfg(test)]
              let r = Router::new().route("/fake", get(fake));
              r
          })
      }
      RUST
    routes.map(&.url).sort!.should eq(["/api/one", "/api/two"])
  end

  it "keeps every production alternative of a feature-gated Axum block" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn app() -> Router {
          Router::new().nest("/api", {
              #[cfg(test)]
              { Router::new().route("/fake", get(fake)) }
              #[cfg(feature = "metrics")]
              { users::routes() }
              #[cfg(not(feature = "metrics"))]
              { Router::new().route("/basic", get(basic)) }
          })
      }
      RUST
      pub fn routes() -> Router { Router::new().route("/metrics", get(metrics)) }
      USERS
    routes.map(&.url).sort!.should eq(["/api/basic", "/api/metrics"])
  end

  it "keeps the outer Axum prefix on the block receiver of a longer chain" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn app() -> Router {
          Router::new().nest("/admin", {
              let r = users::routes().route("/metrics", get(metrics));
              #[cfg(feature = "profiling")]
              let r = r.route("/profile", get(profile));
              #[cfg(feature = "logging")]
              let r = r.layer(log);
              r
          }.nest("/more", users::other()).layer(auth))
      }
      RUST
      pub fn routes() -> Router { Router::new().route("/list", get(list)) }
      pub fn other() -> Router { Router::new().route("/item", post(item)) }
      USERS
    routes.map(&.url).sort!.should eq(["/admin/list", "/admin/metrics", "/admin/more/item", "/admin/profile"])
  end

  it "mounts only the returned Axum factory from a block" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn app() -> Router {
          Router::new().nest("/group", {
              let _other = users::other();
              let selected = users::routes();
              selected
          })
      }
      RUST
      pub fn routes() -> Router { Router::new().route("/list", get(list)) }
      pub fn other() -> Router { Router::new().route("/other", get(other)) }
      USERS
    routes.map(&.url).sort!.should eq(["/group/list", "/other"])
  end

  it "keeps same-named inline Axum factories and handlers under their own mounts" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      mod users {
          pub fn router() -> Router { Router::new().route("/me", get(show)) }
          async fn show() {}
      }
      mod jobs {
          pub fn router() -> Router { Router::new().route("/next", post(show)) }
          async fn show() {}
      }
      fn router() -> Router { Router::new().route("/root", get(home)) }
      fn app() -> Router {
          let people = users::router();
          router().nest("/u", people).nest("/j", jobs::router().layer(auth))
      }
      RUST
    routes.map(&.url).sort!.should eq(["/j/next", "/root", "/u/me"])
    routes.find! { |e| e.url == "/u/me" }.handler.not_nil!.line.should eq(3)
    routes.find! { |e| e.url == "/j/next" }.handler.not_nil!.line.should eq(7)
  end

  it "resolves nested inline Axum modules relative to each mounting function" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn app() -> Router { Router::new().nest("/v1", api::router()) }
      mod api {
          pub fn router() -> Router { Router::new().nest("/docs", self::docs::router()).merge(health::router()) }
          mod docs {
              pub fn router() -> Router { Router::new().nest("/all", super::pages::router()) }
          }
          mod pages {
              pub fn router() -> Router { Router::new().route("/index", get(index)) }
          }
          mod health {
              pub fn router() -> Router { Router::new().route("/ping", get(ping)) }
          }
      }
      RUST
    routes.map(&.url).sort!.should eq(["/v1/docs/all/index", "/v1/ping"])
  end

  it "carries an inline Axum mount into an external module without a root copy" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn app() -> Router { Router::new().nest("/v1", api::router()) }
      mod api {
          pub fn router() -> Router { Router::new().nest("/people", crate::users::router()) }
      }
      RUST
      pub fn router() -> Router { Router::new().route("/list", get(list)) }
      USERS
    routes.map(&.url).should eq(["/v1/people/list"])
  end

  it "resolves imported aliases of inline Axum factories without mixing up their leaf names" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      use crate::one::router as first;
      mod one { pub fn router() -> Router { Router::new().route("/a", get(a)) } }
      mod two { pub fn router() -> Router { Router::new().route("/b", get(b)) } }
      fn app() -> Router {
          use two::router as second;
          Router::new().nest("/first", first()).nest("/second", second())
      }
      RUST
    routes.map(&.url).sort!.should eq(["/first/a", "/second/b"])
  end

  it "limits tower-http file fallbacks to GET and HEAD at the mounted prefix" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      use tower_http::services::{ServeDir as Assets, ServeFile};
      fn app() -> Router {
          let dir = Assets::new("dist").fallback(ServeFile::new("index.html"));
          Router::new().nest("/app", Router::new().fallback_service(dir.clone()))
              .nest("/doc", Router::new().fallback_service(ServeFile::new("doc.html")))
      }
      RUST
    routes.map { |e| {e.url, e.method} }.sort!.should eq([
      {"/app/*", "GET"}, {"/app/*", "HEAD"}, {"/doc/*", "GET"}, {"/doc/*", "HEAD"},
    ])
  end

  it "follows get_service and response headers around file fallbacks inside an impl" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      use axum::routing::get_service;
      use tower::ServiceBuilder;
      use tower_http::{services::ServeDir, set_header::SetResponseHeaderLayer as Header};
      impl App {
          fn build() -> Router {
              let files = get_service(ServeDir::new("assets")).handle_error(handle);
              let spa = ServiceBuilder::new()
                  .layer(Header::if_not_present(name, value))
                  .service(ServeDir::new("dist"));
              let custom = ServiceBuilder::new().layer(proxy).service(ServeDir::new("other"));
              Router::new().nest("/assets", Router::new().fallback_service(files))
                  .nest("/spa", Router::new().fallback_service(spa))
                  .nest("/custom", Router::new().fallback_service(custom))
          }
      }
      RUST
    routes.size.should eq(11)
    ["/assets/*", "/spa/*"].each do |prefix|
      routes.select { |e| e.url == prefix }.map(&.method).sort!.should eq(%w[GET HEAD])
    end
    routes.count { |e| e.url == "/custom/*" }.should eq(7)
  end

  it "respects the Axum get_service filter across cfg branches and local shadowing" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      use axum::routing::get_service;
      use tower_http::services::ServeDir;
      fn app() -> Router {
          let files = ServeDir::new("dist");
          #[cfg(feature = "errors")]
          let files = get_service(files).handle_error(handle);
          #[cfg(not(feature = "errors"))]
          let files = get_service(files);
          let get_service = custom_builder;
          Router::new().nest("/files", Router::new().fallback_service(files))
              .nest("/other", Router::new().fallback_service(get_service(proxy)))
      }
      RUST
    routes.select { |e| e.url == "/files/*" }.map(&.method).sort!.should eq(%w[GET HEAD])
    routes.count { |e| e.url == "/other/*" }.should eq(7)
  end

  it "keeps an uncertain file service broad and ignores a shadowed tower_http module" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      mod tower_http { pub mod services { pub struct ServeDir; } }
      fn app() -> Router {
          let mut svc = ::tower_http::services::ServeDir::new("dist");
          svc = custom_service();
          Router::new().nest("/a", Router::new().fallback_service(svc))
              .nest("/b", Router::new().fallback_service(tower_http::services::ServeDir::new("docs")))
      }
      RUST
    routes.size.should eq(14)
    routes.select { |e| e.method == "POST" }.map(&.url).sort!.should eq(["/a/*", "/b/*"])
  end

  it "preserves generic fallback methods for custom services and method delegation" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      use custom::ServeDir;
      fn app() -> Router {
          let files = tower_http::services::ServeDir::new("dist")
              .fallback(proxy).call_fallback_on_method_not_allowed(true);
          Router::new().nest("/app", Router::new().fallback_service(files))
              .nest("/custom", Router::new().fallback_service(ServeDir::new("docs")))
      }
      RUST
    routes.size.should eq(14)
    ["/app/*", "/custom/*"].each do |prefix|
      routes.select { |e| e.url == prefix }.map(&.method).sort!.should eq(%w[DELETE GET HEAD OPTIONS PATCH POST PUT])
    end
  end

  it "uses the exact Axum declaration for a returned factory even with warm imports" do
    root = File.expand_path("virtual-axum-returns")
    CodeLocator.instance.clear_all
    CodeLocator.instance.register_file(File.join(root, "src/main.rs"), <<-RUST)
      mod users;
      fn app() -> Router {
          Router::new().nest("/one", users::first()).nest("/two", users::second())
      }
      RUST
    CodeLocator.instance.register_file(File.join(root, "src/users.rs"), <<-RUST)
      pub fn first() -> Router { left() } pub fn second() -> Router { right().with_state(state) }
      #[cfg(test)]
      pub fn first() -> Router { right() }
      fn left() -> Router { Router::new().route("/left", get(read)) }
      fn right() -> Router { Router::new().route("/right", post(write)) }
      RUST
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(root)])
    analyzer = Analyzer::Rust::Axum.new(options)
    2.times do
      # Keep the import cache but score one scan at a time.
      analyzer.result.clear
      analyzer.analyze.map(&.url).sort!.should eq(["/one/left", "/two/right"])
    end
  ensure
    CodeLocator.instance.clear_all
  end

  it "follows an inherent factory returned by a mounted Axum function" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn app() -> Router { Router::new().nest("/api", users::build()) }
      RUST
      struct Users;
      impl Users {
          fn new() -> Router { Router::new().route("/list", get(list)) }
      }
      pub fn build() -> Router { Users::new().layer(auth) }
      USERS
    routes.map(&.url).should eq(["/api/list"])
  end

  it "keeps real Axum mounts after raw router templates" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      const SAMPLE: &str = r##"Router::new().nest("/fake", api())"##;
      fn app() -> Router { Router::new().nest("/real", api()) }
      fn api() -> Router { Router::new().route(r#"/items"#, get(list)) }
      RUST
    routes.map(&.url).should eq(["/real/items"])
  end

  it "follows Axum return aliases through modules without mounts at both prefixes" do
    modules = {
      "bridge.rs"     => "use super::users::build as inner; pub fn wrap() -> Router { inner().layer(auth) }",
      "users.rs"      => "mod jobs; pub fn build() -> Router { let r = jobs::routes(); return r; }",
      "users/jobs.rs" => %q(pub fn routes() -> Router { Router::new().route("/:id", get(show)) }),
    }
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, modules: modules)
      mod bridge;
      mod users;
      fn app() -> Router {
          Router::new().nest("/tasks", bridge::wrap()).nest("/jobs", bridge::wrap())
      }
      RUST
    routes.map(&.url).sort!.should eq(["/jobs/:id", "/tasks/:id"])
  end

  it "distinguishes Axum re-exports from identically named routes files" do
    modules = {
      "auth/mod.rs"    => "mod routes; pub use routes::router;",
      "auth/routes.rs" => %q(pub fn router() -> Router { Router::new().route("/sign-in", post(login)) }),
      "user/mod.rs"    => "mod routes; pub use routes::router;",
      "user/routes.rs" => %q(pub fn router() -> Router { Router::new().route("/me", get(me)) }),
    }
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, modules: modules)
      mod auth;
      mod user;
      fn app() -> Router {
          Router::new().nest("/auth", auth::router()).nest("/user", user::router())
      }
      RUST
    routes.map(&.url).sort!.should eq(["/auth/sign-in", "/user/me"])
  end

  it "excludes state and shadowed calls from returned Axum routers" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn inner() -> Router { Router::new().route("/other", get(other)) }
      fn wrap() -> Router { users::build().with_state(users::state()) }
      fn shadow() -> Router { let inner = factory; inner() }
      fn app() -> Router { Router::new().nest("/v", wrap()).nest("/s", shadow()) }
      RUST
      pub fn build() -> Router { Router::new().route("/live", get(live)) }
      pub fn state() -> Router { Router::new().route("/state", get(state)) }
      USERS
    routes.map(&.url).sort!.should eq(["/other", "/state", "/v/live"])
  end

  it "terminates cycles of returned Axum routers across modules" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn first() -> Router { users::second() }
      fn app() -> Router { Router::new().nest("/v", first()).route("/ok", get(ok)) }
      RUST
      pub fn second() -> Router { super::first() }
      USERS
    routes.map(&.url).should eq(["/ok"])
  end

  it "keeps a factory receiver's outer mount on nested Axum modules" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn api() -> Router {
          let group = users::list().nest("/:id", users::details()).layer(auth);
          Router::new().nest("/users", group)
      }
      fn app() -> Router { Router::new().nest("/v1", api()) }
      RUST
      pub fn list() -> Router { Router::new().route("/list", get(all)) }
      pub fn details() -> Router { Router::new().route("/details", get(details)) }
      USERS
    routes.map(&.url).sort!.should eq(["/v1/users/:id/details", "/v1/users/list"])
  end

  it "passes a local merge receiver's prefix to its external descendants" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn read() -> Router { Router::new().merge(users::list()) }
      fn write() -> Router { Router::new().route("/write", post(save)) }
      fn api() -> Router { read().merge(write()) }
      fn app() -> Router { Router::new().nest("/api", api()) }
      RUST
      pub fn list() -> Router { Router::new().route("/read", get(list_users)) }
      USERS
    routes.map(&.url).sort!.should eq(["/api/read", "/api/write"])
  end

  it "terminates recursive Axum forwarding without inventing a mounted argument" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn recurse(r: Router) -> Router { recurse(r) }
      fn app() -> Router {
          Router::new().nest("/api", recurse(Router::new().route("/unused", post(write))))
              .route("/ok", get(ok))
      }
      RUST
    routes.map(&.url).should eq(["/ok"])
  end

  it "mounts a stateful Axum router at every prefix without leaking its root" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn app() {
          let api = Router::new().nest("/todos", Router::new().route("/all", get(list)));
          let ready = api.with_state(state);
          Router::new().nest("/one", ready.clone()).nest("/two", ready);
      }
      RUST
    routes.map(&.url).sort!.should eq(["/one/todos/all", "/two/todos/all"])
  end

  it "follows a wrapped Axum factory across files and ignores test and comment matches" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      // 문서 Router::new().nest("/example", users::routes());
      #[cfg(test)] fn test() { Router::new().nest("/test", users::routes()); }
      fn app() {
          let api = users::routes();
          Router::new().nest /* mount */ ("/v1", api.with_state(state));
      }
      RUST
      pub fn routes() -> Router { Router::new().route /* path */ ("/me", get(me)) }
      USERS
    routes.map(&.url).should eq(["/v1/me"])
  end

  it "keeps all verbs of cloned Axum method routers at the binding's declaration" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn app() {
          let files = get(view).delete(remove);
          let saved = (files).clone();
          let files = post(upload);
          Router::new()
              .route("/browse", saved.clone(/* shared */))
              .route("/write", files.with_state(state));
      }
      RUST
    routes.map { |ep| {ep.method, ep.url} }.sort!.should eq([
      {"DELETE", "/browse"}, {"GET", "/browse"}, {"POST", "/write"},
    ])
  end

  it "retains the root merge when an Axum router is also nested by name" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn app() {
          let shared = Router::new().route("/ping", get(ping));
          Router::new().merge(shared.clone()).nest("/v1", shared.with_state(state));
      }
      RUST
    routes.map(&.url).sort!.should eq(["/ping", "/v1/ping"])
  end

  it "visits a shared Axum initializer once per prefix through repeated merges" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST)
      fn app() {
          let empty = Router::new();
          let shared = Router::new().merge(empty.clone()).route("/ping", get(ping));
          let pair = Router::new().merge(shared.clone()).merge(empty);
          Router::new().nest("/one", pair).nest("/two", shared);
      }
      RUST
    routes.map(&.url).sort!.should eq(["/one/ping", "/two/ping"])
  end

  it "prefixes a cross-file merge passed to a nested Axum factory" do
    routes = rust_project_routes(Analyzer::Rust::Axum, <<-RUST, <<-USERS)
      mod users;
      fn app() {
          Router::new().nest("/api", wrap(state, core().merge(users::routes())));
      }
      fn wrap(state: State, extra: Router) -> Router { Router::new().merge(extra) }
      RUST
      pub fn routes() -> Router {
          let api = Router::new().route("/me", get(me));
          Router::new().nest("/users", api.clone()).nest("/accounts", api)
      }
      USERS
    routes.map(&.url).sort!.should eq(["/api/accounts/me", "/api/users/me"])
  end

  it "composes local utoipa collectors with the outer Axum mount" do
    routes = rust_project_routes(Analyzer::Rust::Axum,
      %(mod users; fn app() { OpenApiRouter::new().nest("/api", users::router()); }),
      <<-RUST)
        #[utoipa::path(get, path = "")] fn list() {}
        #[utoipa::path(post, path = "/login")] fn login() {}
        #[utoipa::path(get, path = "/health")] fn health() {}
        #[utoipa::path(get, path = "/disabled")] fn disabled() {}
        pub fn router() -> OpenApiRouter {
            let accounts = OpenApiRouter::new().routes(routes!(list));
            let auth = OpenApiRouter::new().routes(routes!(login));
            #[cfg(test)] let unused = OpenApiRouter::new().routes(routes!(disabled));
            OpenApiRouter::new().routes(routes!(health))
                .nest("/users", accounts)
                .nest("/auth", auth)
        }
        RUST
    routes.map { |ep| {ep.method, ep.url} }.sort!.should eq([
      {"GET", "/api/health"}, {"GET", "/api/users"}, {"POST", "/api/auth/login"},
    ])
  end

  it "keeps original Axum handler offsets before a large test suffix" do
    handlers = <<-RUST
      // 사용자
      pub fn me(agent: TypedHeader<UserAgent>) { lookup(); }
      #[cfg(test)] mod tests {
          fn test() { Router::new().route("/test", get(me)); }
          // #{"x" * (512 * 1024)}
      }
      RUST
    routes = rust_project_routes(Analyzer::Rust::Axum,
      %(mod users; fn app() { Router::new().route("/me", get(users::me)); }),
      handlers, callees: true)
    routes.map(&.url).should eq(["/me"])
    routes.first.handler.try(&.line).should eq(2)
    routes.first.params.map(&.name).should eq(["User-Agent"])
    routes.first.callees.map { |call| {call.name, call.line} }.should eq([{"lookup", 2}])
  end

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

  it "drops a private unreferenced route in a Rocket binary without hiding dynamic or public handlers" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      #[cfg(test)] mod tests;
      #[get("/live")] fn live() {}
      #[get("/unused")] fn unused() {}
      #[get("/dynamic")] fn dynamic() {}
      #[get("/exported")] pub fn exported() {}
      fn main() {
          // .mount("/", routes![unused])
          let example = r#"routes![unused]"#;
          rocket::build()
              .mount("/api", routes![live])
              .mount(config(), routes![dynamic]);
      }
      RUST
    routes.map(&.url).sort!.should eq(["/api/live", "/dynamic", "/exported"])
  end

  it "keeps a private route that could be registered by a child module" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST, "pub fn extra() { register!(super::child); }")
      mod users;
      #[get("/live")] fn live() {}
      #[get("/child")] fn child() {}
      #[launch] fn app() -> _ { rocket::build().mount("/", routes![live]) }
      RUST
    routes.map(&.url).sort!.should eq(["/child", "/live"])
  end

  it "resolves mount constants and local bindings through Rust route-list trivia" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      const API: &str = "/api";
      #[get("/user")] fn r#match() {}
      #[get("/posts")] fn posts() {}
      fn main() {
          let base = API;
          let v2 = [base, "v2"].join("/").to_owned();
          let base = "/other";
          rocket::build()
              .mount(v2, rocket::routes![/* nested /* x */ // */ r#match, posts])
              .mount(base, routes!{posts});
      }
      RUST
    routes.map(&.url).sort!.should eq(["/api/v2/posts", "/api/v2/user", "/other/posts"])
  end

  it "keeps registered methodless Rocket routes separate from custom or unresolved methods" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      #[route("/<path..>")] fn redirect() {}
      #[route("/skip", method = PROPFIND)] fn dav() {}
      #[route("/other", method = "INVALID")] fn invalid() {}
      #[route("/trace", method = "TRACE")] fn trace() {}
      #[route(uri = "/uri", method = GET)] fn named() {}
      #[route(CONNECT, uri = "/connect")] fn connect() {}
      #[route("/unknown")] fn unknown() {}
      fn app() { rocket::build().mount("/api", routes![redirect, dav, invalid, trace, connect, named]); }
      RUST
    routes.select { |ep| ep.url == "/api/{*path}" }.map(&.method).sort!.should eq(ANY_ROUTE_HTTP_METHODS.sort)
    routes.reject { |ep| ep.url == "/api/{*path}" }.map { |ep| {ep.method, ep.url} }.sort!.should eq([
      {"CONNECT", "/api/connect"}, {"GET", "/api/uri"}, {"TRACE", "/api/trace"},
    ])
  end

  it "extracts only mounted manual routes with their handler lines and parameters" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST, callees: true)
      use rocket::Route;
      use rocket::http::Method::{Get, Post};
      fn read() { fetch(); }
      fn write() {}
      fn main() {
          let unused = Route::new(Get, "/unused", read);
          let entry = Route::ranked(2, Get, "/<id>?<lang>", read);
          let routes = vec![entry.clone(), Route::new(Post, "/", write)];
          rocket::build().mount /* first */ ("/one", routes).mount /* second */ ("/two", vec![entry]);
      }
      RUST
    routes.map { |ep| {ep.method, ep.url} }.sort!.should eq([
      {"GET", "/one/{id}"}, {"GET", "/two/{id}"}, {"POST", "/one"},
    ])
    route = routes.find! { |ep| ep.url == "/one/{id}" }
    route.params.map { |p| {p.name, p.param_type} }.should eq([{"id", "path"}, {"lang", "query"}])
    route.handler.try(&.line).should eq(3)
    route.callees.map(&.name).should eq(["fetch"])
  end

  it "requires the correct constructor import and the matching collector owner" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      use other::Route;
      use rocket::http::Method;
      impl Api {
          fn routes() -> Vec<rocket::Route> {
              let unused = vec![rocket::Route::new(Method::Get, "/unused", h)];
              vec![rocket::Route::new(Method::Get, "/ok", h)]
          }
      }
      fn app() {
          let wrong = Route::new(Method::Get, "/foreign", h);
          rocket::build().mount("/", vec![wrong])
              .mount("/wrong", Other::routes())
              .mount("/right", Api::routes());
      }
      RUST
    routes.map(&.url).should eq(["/right/ok"])
  end

  it "ignores disabled declarations, manual mounts and prefix bindings" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      use rocket::{Route, http::Method};
      #[cfg(false)] #[get("/disabled")] fn disabled() {}
      #[cfg(any(true, test))] #[get("/live")] fn live() {}
      #[cfg(not(true))] fn setup() {
          rocket::build().mount("/", vec![Route::new(Method::Get, "/skip", h)]);
      }
      fn app() {
          let base = "/api";
          #[cfg(false)] let base = "/disabled";
          rocket::build().mount(base, routes![live]);
      }
      RUST
    routes.map(&.url).should eq(["/api/live"])
  end

  it "does not report stale Rocket prefixes or mutable route vectors" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      use rocket::Route;
      use rocket::http::Method;
      #[get("/live")] fn live() {}
      fn app() {
          let mut base = "/wrong";
          base = config();
          let mut list = vec![Route::new(Method::Get, "/old", h)];
          list.clear();
          rocket::build().mount(base, routes![live]).mount("/", list);
      }
      RUST
    routes.map(&.url).should eq(["/live"])
  end

  it "follows imported Rocket constructors and empty join segments" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      use rocket::Route as Entry;
      use rocket::http::Method::*;
      fn app() {
          let root = ["", "api"].join("/");
          rocket::build().mount(root, std::vec![Entry::new(Post, "/items", save)]);
      }
      RUST
    routes.map { |ep| {ep.method, ep.url} }.should eq([{"POST", "/api/items"}])
  end

  it "expands method arrays only for the Rocket vector passed to mount" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      use rocket::{http::Method as M, route::Route};
      fn app() {
          let mut other = Vec::new();
          other.push(Route::new(M::Delete, "/unmounted", h));
          let mut live = Vec::new();
          for verb in [M::Get, M::Patch] {
              live.push(Route::ranked(2, verb, "/posts/<id>?<lang>", h));
          }
          #[cfg(test)] live.push(Route::new(M::Get, "/test", h));
          rocket::build().mount("/v1", live);
      }
      RUST
    routes.map { |e| {e.method, e.url} }.sort!.should eq([{"GET", "/v1/posts/{id}"}, {"PATCH", "/v1/posts/{id}"}])
    routes.first.params.map(&.name).sort!.should eq(["id", "lang"])
  end

  it "resolves Rocket factory options through a workspace re-export and respects explicit overrides" do
    root = File.expand_path("virtual-rocket-factory")
    CodeLocator.instance.clear_all
    files = {
      "Cargo.toml"               => "[workspace]\nmembers = [\"web\", \"settings\"]",
      "settings/Cargo.toml"      => "[package]\nname = \"settings\"",
      "settings/src/lib.rs"      => "mod defaults; pub use defaults::*; pub const ROOT: &str = \"/default\";",
      "settings/src/defaults.rs" => <<-RUST,
        use crate::ROOT;
        pub struct Options { pub path: String, pub status: Option<String> }
        impl Default for Options {
            fn default() -> Self {
                Self { path: ROOT.to_string(), status: Some("/ready".into()) }
            }
        }
        RUST
      "web/Cargo.toml"      => "[package]\nname = \"web\"\n[dependencies]\nrocket = \"0.5\"\nsettings = { path = \"../settings\" }",
      "web/src/lib.rs"      => "mod handlers; pub use handlers::build; pub use settings::Options;",
      "web/src/handlers.rs" => <<-RUST,
        use rocket::http::Method as M;
        use rocket::route::Route;
        const METHODS: [M; 2] = [M::Get, M::Post];
        fn make(path: &str, method: M) -> Route { Route::new(method, path, h) }
        pub fn build(opts: &settings::Options, debug: bool) -> Vec<Route> {
            let mut out = Vec::new();
            for verb in METHODS { out.push(make(&opts.path, verb)); }
            if let Some(p) = opts.status.as_deref() { out.push(make(p, M::Head)); }
            if debug { out.push(make("/debug", M::Get)); }
            out
        }
        RUST
      "web/examples/demo/pages.rs" => <<-RUST,
        #[get("/page")] fn page() {}
        pub fn routes() -> Vec<rocket::Route> { routes![page] }
        RUST
      "web/examples/demo/main.rs" => <<-RUST,
        use web::{build, Options};
        mod pages;
        fn main() {
            let a = Options { status: None, ..Default::default() };
            let b = Options { path: "/custom".into(), ..Default::default() };
            let mut first = build(&a, false);
            first.extend(pages::routes());
            rocket::build().mount("/a", first).mount("/b", build(&b, true));
        }
        RUST
    }
    files.each { |name, source| CodeLocator.instance.register_file(File.join(root, name), source) }
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(root)])
    routes = Analyzer::Rust::Rocket.new(options).analyze
    routes.map { |e| "#{e.method} #{e.url}" }.sort!.should eq([
      "GET /a/default", "GET /a/page", "GET /b/custom", "GET /b/debug",
      "HEAD /b/ready", "POST /a/default", "POST /b/custom",
    ])
  ensure
    CodeLocator.instance.clear_all
  end

  it "rejects cleared Rocket vectors and unresolved method and option values" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      use rocket::{Route, http::Method as M};
      struct Options { path: String }
      impl Default for Options { fn default() -> Self { Self { path: "/old".into() } } }
      fn build(opts: &Options) -> Vec<Route> {
          let mut out = vec![];
          out.push(Route::new(M::Get, &opts.path, h));
          for method in dynamic() { out.push(Route::new(method, "/unknown", h)); }
          for method in [M::Delete; 0] { out.push(Route::new(method, "/empty", h)); }
          out.push(Route::new(M::Post, "/ok", h));
          out
      }
      fn cleared() -> Vec<Route> {
          let mut out = Vec::new();
          out.push(Route::new(M::Get, "/old", h));
          out.clear();
          out
      }
      fn app() {
          let opts = Options { path: read_config(), ..Default::default() };
          let mut routes = build(&opts);
          routes.clear();
          rocket::build().mount("/api", build(&opts)).mount("/bad", cleared()).mount("/empty", routes);
      }
      RUST
    routes.map(&.url).should eq(["/api/ok"])
  end

  it "does not reuse a Rocket factory argument after mutation or shadowing" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      use rocket::{Route, http::Method as M};
      struct Options { path: String }
      fn change(mut opts: Options) -> Vec<Route> {
          let mut out = Vec::new();
          opts.path = configured_path();
          out.push(Route::new(M::Get, &opts.path, h));
          out
      }
      fn shadow(path: &str) -> Vec<Route> {
          let mut out = Vec::new();
          let path = configured_path();
          out.push(Route::new(M::Get, path, h));
          out
      }
      fn app() {
          let opts = Options { path: "/old".into() };
          rocket::build().mount("/a", change(opts)).mount("/b", shadow("/old"));
      }
      RUST
    routes.should be_empty
  end

  it "does not register discarded macro lists inside a generated Rocket collector" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      use rocket::{Route, http::Method};
      #[get("/other")] fn other() {}
      fn build() -> Vec<Route> {
          let unused = routes![other];
          let mut out = Vec::new();
          out.push(Route::new(Method::Get, "/ok", h));
          out
      }
      fn app() { rocket::build().mount("/api", build()).mount("/actual", routes![other]); }
      RUST
    routes.map(&.url).sort!.should eq(["/actual/other", "/api/ok"])
  end

  it "does not mistake a foreign constructor or a discarded helper result for a Rocket route" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      use foreign::Route;
      use rocket::http::Method as M;
      fn make(m: M, path: &str) -> rocket::Route {
          let unused = rocket::Route::new(m, path, h);
          other()
      }
      fn build() -> Vec<rocket::Route> {
          let mut out = Vec::new();
          out.push(Route::new(M::Post, "/foreign", h));
          out.push(make(M::Get, "/unused"));
          out
      }
      fn app() { rocket::build().mount("/api", build()); }
      RUST
    routes.should be_empty
  end

  it "keeps interleaved mutable Rocket lists separate across feature-gated additions" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      #[get("/me")] fn profile() {}
      #[get("/login")] fn login() {}
      #[post("/oauth")] fn oauth() {}
      #[get("/signup")] fn signup() {}
      fn setup() {
          let mut auth = rocket::routes![profile];
          let mut pages = routes![login];
          #[cfg(feature = "oauth")]
          auth.extend(rocket::routes![oauth]);
          #[cfg(test)]
          auth.clear();
          pages.append(&mut routes![signup]);
          #[cfg(false)]
          pages.extend(routes![profile]);
          rocket::build().mount("/api", auth).mount("/web", pages);
      }
      RUST
    routes.map(&.url).sort!.should eq(["/api/me", "/api/oauth", "/web/login", "/web/signup"])
  end

  it "distinguishes a mutable routes binding from other routes macros and comments" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      #[get("/x")] fn x() {}
      #[get("/y")] fn y() {}
      fn setup() {
          let mut routes = routes![x];
          // routes.clear();
          log("routes.clear()");
          routes.extend(/* more */ routes![y]);
          rocket::build().mount("/other", routes![y]).mount("/api", routes);
      }
      RUST
    routes.map(&.url).sort!.should eq(["/api/x", "/api/y", "/other/y"])
  end

  it "drops a mutable Rocket prefix on destructive or unknown uses before the mount" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      #[get("/x")] fn x() {}
      #[get("/y")] fn y() {}
      fn setup() {
          let mut a = routes![x];
          a.extend(routes![y]);
          a.clear();
          let mut b = routes![x];
          b = routes![y];
          let mut c = routes![x];
          change(&mut c);
          let mut d = routes![x];
          if disabled { d.pop(); }
          let mut e = routes![x];
          let mut r#stale = routes![x];
          stale.clear();
          let mut f = routes![x];
          let f = routes![y];
          rocket::build().manage({ e.clear(); state }).mount("/clear", a).mount("/replace", b)
              .mount("/borrow", c).mount("/nested", d)
              .mount("/inline", e).mount("/stale", r#stale)
              .mount("/shadow", f).mount("/ok", routes![x, y]);
      }
      RUST
    routes.map(&.url).sort!.should eq(["/ok/x", "/ok/y", "/shadow/y"])
  end

  it "follows a Rocket collector through a forwarding file without route macros" do
    routes = rust_project_routes(Analyzer::Rust::Rocket,
      <<-RUST, %(pub fn group() -> Vec<Route> { let unused = super::other(); super::entries() }))
        mod users;
        #[get("/x")] fn x() {}
        #[get("/y")] fn y() {}
        fn entries() -> Vec<Route> { routes![x] }
        fn other() -> Vec<Route> { routes![y] }
        fn setup() { rocket::build().mount("/api", users::group()).mount("/else", other()); }
        RUST
    routes.map(&.url).sort!.should eq(["/api/x", "/else/y"])
  end

  it "composes a mapped Rocket list at each mount and retains its path parameters" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      fn prepend(path: &str, item: Route) -> Route {
          item.map_base(|old| format!("{}{}", path, /* old base */ old)).unwrap()
      }
      fn under(routes: Vec<Route>, base: &str) -> Vec<Route> {
          routes.into_iter().map(|r| prepend(base, r)).collect()
      }
      mod api {
          #[get("/items/<id>")] fn read(id: u64) {}
          pub fn routes() -> Vec<Route> {
              super::under(routes![read], "/v1")
          }
      }
      fn app() { rocket::build().mount("/", api::routes()).mount("/api", api::routes()); }
      RUST
    routes.map(&.url).sort!.should eq(["/api/v1/items/{id}", "/v1/items/{id}"])
    routes.each do |ep|
      ep.handler.try(&.name).should eq("read")
      ep.params.map(&.name).should eq(["id"])
    end
  end

  it "binds Rocket collectors and leaves to their full inline scope" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      mod web { pub mod posts {
          #[post("/new")] pub fn create() {}
          pub fn routes() -> Vec<Route> { routes![self::create] }
      }}
      mod api { pub mod posts {
          #[post("/posts")] pub fn create() {}
          pub fn routes() -> Vec<Route> { routes![create] }
      }}
      fn app() {
          rocket::build().mount("/", web::posts::routes()).mount("/api", api::posts::routes());
      }
      RUST
    routes.map(&.url).sort!.should eq(["/api/posts", "/new"])
  end

  it "distinguishes identically named files under different Rocket modules" do
    root = File.expand_path("rocket-posts")
    CodeLocator.instance.clear_all
    {
      "main.rs"      => %(mod web; mod api; fn app() { rocket::build().mount("/", routes![web::posts::create]).mount("/v1", routes![api::posts::create]); }),
      "web/mod.rs"   => "pub mod posts;",
      "api/mod.rs"   => "pub mod posts;",
      "web/posts.rs" => %(#[post("/new")] pub fn create() {}),
      "api/posts.rs" => %(#[post("/posts")] pub fn create() {}),
    }.each { |file, text| CodeLocator.instance.register_file(File.join(root, "src", file), text) }
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(root)])
    routes = Analyzer::Rust::Rocket.new(options).analyze
    routes.map(&.url).sort!.should eq(["/new", "/v1/posts"])
  ensure
    CodeLocator.instance.clear_all
  end

  it "resolves an inline Rocket module inside an external file" do
    routes = rust_project_routes(Analyzer::Rust::Rocket,
      %(mod users; fn app() { rocket::build().mount("/v1", routes![users::api::list]); }),
      %(pub mod api { #[get("/users")] pub fn list() {} }))
    routes.map(&.url).should eq(["/v1/users"])
  end

  it "follows Rocket route list appends without treating discarded calls as registrations" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      #[get("/one")] fn one() {}
      #[get("/two")] fn two() {}
      #[get("/other")] fn other() {}
      fn first() -> Vec<Route> { routes![one] }
      fn second() -> Vec<Route> { routes![two] }
      fn unused() -> Vec<Route> { routes![other] }
      fn combined() -> Vec<Route> {
          unused();
          let mut all = first();
          all.append(&mut second());
          all
      }
      fn app() { rocket::build().mount("/api", combined()).mount("/separate", unused()); }
      RUST
    routes.map(&.url).sort!.should eq(["/api/one", "/api/two", "/separate/other"])
  end

  it "follows simple rebase iterators, ignoring disabled wrapper definitions" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      #[get("/data")] fn read() {}
      #[cfg(false)] fn under(p: &str, v: Vec<Route>) -> Vec<Route> { v }
      fn under(p: &str, v: Vec<Route>) -> Vec<Route> {
          v.into_iter().map(|r| r.rebase(p)).collect()
      }
      fn app() {
          let prefix = "/v1";
          rocket::build()
              .mount("/api", under(prefix, routes![read]))
              .mount("/", routes![read].into_iter().map(|r| r.rebase("/v2")).collect());
      }
      RUST
    routes.map(&.url).sort!.should eq(["/api/v1/data", "/v2/data"])
  end

  it "keeps manual Rocket rebases in outer-to-inner order" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      use rocket::{Route, http::Method};
      fn app() {
          let r = Route::new(Method::Get, "/x", handler);
          let inner = r.map_base(|old| format!("{}{}", "/inside", old)).unwrap();
          rocket::build().mount("/api", vec![inner.rebase("/outside")]);
      }
      RUST
    routes.map(&.url).should eq(["/api/outside/inside/x"])
  end

  it "does not infer a prefix from unrelated or non-prepending Rocket helpers" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      #[get("/x")] fn x() {}
      fn wrong(p: &str, input: Vec<Route>) -> Vec<Route> {
          input.into_iter().map(|r| r.map_base(|old| format!("{}{}", old, p)).unwrap()).collect()
      }
      fn shadow(p: &str, input: Vec<Route>) -> Vec<Route> {
          input.into_iter().map(|r| r.map_base(|p| format!("{}{}", p, p)).unwrap()).collect()
      }
      fn wrap(p: &str, input: Vec<Route>) -> Vec<Route> {
          input.into_iter().map(|r| r.rebase(p)).collect()
      }
      fn app() {
          {
              let wrap = |_, list| list;
              rocket::build().mount("/shadow", wrap("/guess", routes![x]));
          }
          rocket::build().mount("/one", wrong("/guess", routes![x]))
              .mount("/two", shadow("/guess", routes![x]))
              .mount("/three", foreign::wrap("/guess", routes![x]))
              .mount("/four", wrap(config(), routes![x]))
              .mount("/verified", routes![x]);
      }
      RUST
    routes.map(&.url).should eq(["/verified/x"])
  end

  it "keeps impl collectors, nested functions and inline aliases separate" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      #[get("/first")] fn first() {}
      #[get("/second")] fn second() {}
      struct Site;
      impl Site { fn routes() -> Vec<Route> { routes![first] } }
      mod api {
          #[get("/other")] fn other() {}
          pub fn routes() -> Vec<Route> { routes![other] }
      }
      use api::routes as api_routes;
      fn routes() -> Vec<Route> {
          fn ignored() -> Vec<Route> { routes![first] }
          routes![first];
          routes![second]
      }
      fn app() {
          rocket::build().mount("/site", Site::routes())
              .mount("/api", api_routes()).mount("/main", routes());
      }
      RUST
    routes.map(&.url).sort!.should eq(["/api/other", "/main/second", "/site/first"])
  end

  it "resolves parent globs and explicit aliases without overriding local handlers" do
    routes = rust_project_routes(Analyzer::Rust::Rocket, <<-RUST)
      #[get("/parent")] fn index() {}
      #[get("/shared")] fn shared() {}
      mod inner {
          use super::*;
          use super::index as root;
          #[get("/local")] fn index() {}
          fn app() {
              rocket::build().mount("/v1", routes![index, shared]).mount("/v2", routes![root]);
          }
      }
      RUST
    routes.map(&.url).sort!.should eq(["/v1/local", "/v1/shared", "/v2/parent"])
  end

  it "keeps Rocket mounts in files without route attributes" do
    routes = rust_project_routes(Analyzer::Rust::Rocket,
      %(mod users; fn app() { rocket::build().mount("/api", routes![users::show]); }),
      %(#[get("/<id>")] fn show(id: u32) {}))
    routes.map(&.url).should eq(["/api/{id}"])
  end
end
