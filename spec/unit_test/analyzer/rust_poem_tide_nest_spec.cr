require "file_utils"
require "../../spec_helper"
require "../../../src/models/code_locator"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/rust/poem"
require "../../../src/analyzer/analyzers/rust/tide"

private def routes_of(analyzer : Analyzer, source : String) : Array(String)
  dir = File.tempname("rust_nest")
  Dir.mkdir_p(dir)
  file = File.join(dir, "main.rs")
  File.write(file, source)
  analyzer.analyze_file(file).map { |e| "#{e.method} #{e.url}" }.sort!
ensure
  FileUtils.rm_rf(dir) if dir
end

describe "Rust nested route prefixes" do
  options = create_test_options

  it "applies poem .nest prefixes to inline and same-file fn routes" do
    routes_of(Analyzer::Rust::Poem.new(options), <<-RUST).should eq([
      fn main() {
          let app = Route::new()
              .at("/root", get(h))
              .nest("/api", Route::new().at("/users", get(h)))
              .nest("/v1", Route::new().nest("/inner", Route::new().at("/deep", get(h))).at("/flat", get(h)))
              .nest("/admin", admin())
              .nest_no_strip("/static", Route::new().at("/static/x", get(h)));
      }

      fn admin() -> Route {
          Route::new().at("/panel", get(h))
      }
      RUST
      "GET /admin/panel", "GET /api/users", "GET /root", "GET /static/x", "GET /v1/flat", "GET /v1/inner/deep",
    ])
  end

  it "does not resolve a module-qualified or self-mounting poem .nest to a local fn" do
    routes_of(Analyzer::Rust::Poem.new(options), <<-RUST).should eq(["GET /", "GET /r", "GET /s/leaf"])
      pub fn routes() -> Route {
          Route::new()
              .at("/", get(index))
              .nest("/admin", admin::routes())
      }

      fn rec() -> Route {
          Route::new().at("/r", get(index)).nest("/again", rec())
      }

      fn scoped() -> Route {
          Route::new().nest("/s", self::leaf())
      }

      fn leaf() -> Route {
          Route::new().at("/leaf", get(index))
      }
      RUST
  end

  it "composes tide .at() with route variables and chained .at() calls" do
    routes_of(Analyzer::Rust::Tide.new(options), <<-RUST).should eq([
      fn main() {
          let mut app = tide::new();
          let mut api = app.at("/api");
          api.at("/c").get(h);
          let mut v2 = api.at("/v2");
          v2.at("/e").post(h);
          app.at("/a").at("/b").get(h);
          app.at("/top").get(h);
          let ok = items.iter().all(|x| x > 0);
      }
      RUST
      "GET /a/b", "GET /api/c", "GET /top", "POST /api/v2/e",
    ])
  end

  it "prefixes the returned server only, including routes added after a move" do
    routes_of(Analyzer::Rust::Tide.new(options), <<-RUST).should eq([
      fn main() {
          let mut app = tide::new();
          let sub = tide::new();
          let mut moved = sub;
          moved.at("/after").get(h);
          app.at("/api").nest(moved);
          app.at("/outer").nest({
              let mut side = tide::new();
              side.at("/independent").post(h);
              let mut inner = tide::new();
              inner.at("/child").nest({
                  let mut leaf = tide::new();
                  leaf.at("/deep").put(h);
                  leaf
              });
              inner /* returned server */
          });
      }
      RUST
      "GET /api/after", "POST /independent", "PUT /outer/child/deep",
    ])
  end

  it "traces a borrowed route but ignores an at call in an unrelated argument" do
    routes_of(Analyzer::Rust::Tide.new(options), <<-RUST).should eq(["GET /users"])
      fn main() {
          let mut app = tide::new();
          let mut route = app.at("/users");
          (&mut route).get(h);
          let table = wrap(app.at("/noise"));
          table.get("key");
      }
      RUST
  end

  it "bounds composed tide route-variable paths on long let chains" do
    lets = (1...5000).map { |i| "    let a#{i} = a#{i - 1}.at(\"/segment\");" }.join("\n")
    source = "fn main() {\n    let mut app = tide::new();\n    let a0 = app.at(\"/segment\");\n#{lets}\n    a4999.get(h);\n    a10.get(h);\n}\n"
    routes = routes_of(Analyzer::Rust::Tide.new(options), source)
    routes.should contain("GET #{"/segment" * 11}")
    routes.size.should eq(2)
    routes.each(&.bytesize.should(be <= Analyzer::Rust::Tide::MAX_COMPOSED_VAR_PATH_BYTES + 64))
  end

  it "fans tide .all() out to every method" do
    routes_of(Analyzer::Rust::Tide.new(options), <<-RUST).should eq(ANY_ROUTE_HTTP_METHODS.map { |m| "#{m} /any" }.sort!)
      fn main() {
          let mut app = tide::new();
          app.at("/any").all(h);
      }
      RUST
  end
end
