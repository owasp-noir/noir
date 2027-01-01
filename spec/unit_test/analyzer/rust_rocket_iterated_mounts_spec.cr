require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/rust/rocket"

private HANDLERS = <<-RUST
  #[get("/one")] pub fn one() {}
  #[get("/two")] pub fn two() {}
  fn first() -> Vec<Route> { routes![one] }
  fn second() -> Vec<Route> { routes![two] }

  RUST
private PAIRS = %([("/a", routes![one]), ("/b", routes![two])])
private BARE  = ["GET /one", "GET /two"]

private def loop_routes(source : String, modules = {} of String => String) : Array(String)
  root = File.expand_path("virtual-rocket-app")
  CodeLocator.instance.clear_all
  CodeLocator.instance.register_file(File.join(root, "src/main.rs"), HANDLERS + source)
  modules.each { |name, body| CodeLocator.instance.register_file(File.join(root, "src", name), body) }
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  Analyzer::Rust::Rocket.new(options).analyze.map { |route| "#{route.method} #{route.url}" }.sort!
ensure
  CodeLocator.instance.clear_all
end

private def loop_body(table : String, body = "app = app.mount(base, routes);", pattern = "(base, routes)") : Array(String)
  loop_routes("fn mount(mut app: App) -> App { for #{pattern} in #{table} { #{body} } app }")
end

describe "Rocket mounts that run once per table row" do
  it "reads rows through borrows, casts, indexes and joined segments" do
    paired = ["GET /a/one", "GET /b/two"]
    loop_body("(&#{PAIRS}).iter().cloned()", pattern: "&(base, routes)").should eq(paired)
    functions = %([("/a", first as fn() -> Vec<Route>), ("/b", second)])
    loop_body(functions, "app = app.mount(base, make());", "(base, make)").should eq(paired)
    loop_body(functions, "app = app.mount(row.0, (row.1)());", "row").should eq(paired)
    loop_body(%(["a", "b"]), %(let base = ["/v", part].join("/"); app = app.mount(base, routes![one, two]);), "part")
      .should eq(["GET /v/a/one", "GET /v/a/two", "GET /v/b/one", "GET /v/b/two"])
    loop_routes("fn mount(app: App) -> App { #{PAIRS}.iter().fold(app, |app, (base, routes): &Row| { app.mount(*base, routes.clone()) }) }")
      .should eq(paired)
  end

  it "keeps the attribute paths when a row may be skipped or changed" do
    [".into_iter().skip(1)", ".into_iter().rev()", ".iter_mut()"].each do |adaptor|
      loop_body(PAIRS + adaptor).should eq(BARE)
    end
    [
      %(if base != "/b" { app = app.mount(base, routes); }),
      %(app = match base { "/b" => app, _ => app.mount(base, routes) };),
      %((base != "/b").then(|| app.mount(base, routes));),
      %(let Some(base) = check(base) else { continue }; app = app.mount(base, routes);),
      %(app = app.mount(base, routes); break;),
      %(verify!(base, return app); app = app.mount(base, routes);),
      %(let mut base = base.to_string(); base.push('x'); app = app.mount(base, routes);),
      %(const base: &str = "/c"; app = app.mount(base, routes);),
      %(for _ in 0..count() { app = app.mount(base, routes); }),
    ].each { |body| loop_body(PAIRS, body).should eq(BARE) }
    loop_body(PAIRS, %(base = "/c"; app = app.mount(base, routes);), "(mut base, routes)").should eq(BARE)
  end

  it "does not guess the value of an uncertain table" do
    mount = "fn mount(mut app: App) -> App { for base in TABLE { app = app.mount(base, routes![one, two]); } app }"
    loop_routes(%(const TABLE: &[&str] = &["/a"];\n#{mount})).should eq(["GET /a/one", "GET /a/two"])
    loop_routes(%(#[cfg(test)] const TABLE: [&str; 1] = ["/t"];\nconst TABLE: [&str; 1] = ["/a"];\n#{mount}))
      .should eq(["GET /a/one", "GET /a/two"])
    loop_routes(%(static mut TABLE: [&str; 1] = ["/a"];\n#{mount})).should eq(BARE)
    loop_routes(<<-RUST).should eq(BARE)
      #[cfg(feature = "a")] const TABLE: [&str; 1] = ["/a"];
      #[cfg(not(feature = "a"))] const TABLE: [&str; 1] = ["/b"];
      #{mount}
      RUST
    loop_routes(%(const TABLE: [&str; 1] = ["/a"];\n#{mount.sub("for", %(const TABLE: [&str; 1] = ["/b"]; for))}))
      .should eq(BARE)
    call = mount.sub("TABLE", "table()")
    loop_routes(%(fn table() -> Vec<&str> { vec!["/a"] }\n#{call})).should eq(["GET /a/one", "GET /a/two"])
    loop_routes(%(fn table() -> Vec<&str> { let mut t = vec!["/a"]; t.pop(); t }\n#{call})).should eq(BARE)
  end

  it "does not mount every branch of a collector that receives the row" do
    pick = %(fn pick(base: &str) -> Vec<Route> { match base { "/a" => routes![one], _ => routes![two] } }\n)
    loop_routes(pick + %(fn mount(mut app: App) { for base in ["/a", "/b"] { app = app.mount(base, pick(base)); } })).should eq(BARE)
    loop_routes(pick + %(fn mount(mut app: App) { for (base, routes) in [("/a", pick("/a")), ("/b", pick("/b"))] { app = app.mount(base, routes); } }))
      .should eq(BARE)
  end

  it "never leaves the name of a loop out of a joined prefix" do
    bases = %(["/a", "/b"])
    ["base", "base.as_str()", "*base", "&base.clone()"].each do |segment|
      joined = %(app = app.mount(["/v", #{segment}].concat(), routes![one, two]);)
      loop_body(bases + ".iter().rev()", joined, "base").should eq(BARE)
      loop_body(%([("/a", true), ("/b", false)]), "if on { #{joined} }", "(base, on)").should eq(BARE)
      loop_body("names()", joined, "base").should eq(BARE)
    end
  end

  it "still reads around a runtime segment that no loop sets" do
    mount = %(app.mount([base.as_str(), "/api"].concat(), routes![one, two]))
    known = ["GET /api/one", "GET /api/two"]
    loop_routes(%(fn mount(mut app: App) { for name in names() { let base = std::env::var("BASE").unwrap(); app = #{mount}; } })).should eq(known)
    env = %(let base = std::env::var("BASE").unwrap();)
    figment = %(let base: String = app.figment().extract_inner("base").unwrap();)
    {
      %(for base in ["/a", "/b"])         => env,
      %(for name in ["a", "b"])           => "{ let base = name; log(base); } #{env}",
      %(for name in ["x", "y"])           => "{ let mut base = String::new(); base.push_str(name); } #{env}",
      %(for fairing in fairings())        => "app = app.attach(fairing); #{figment}",
      %(for fairing in rocket_fairings()) => "let mut app = rocket::build().attach(fairing); #{figment}",
      %(for name in ["x", "y"] )          => %(let base: String = cfg.remove("base").unwrap_or_default();),
      %(while tries < 3)                  => "tries += 1; #{env}",
      %(for (i, name) in numbered())      => %(let base = std::env::vars().find(|(name, _)| name == "BASE").unwrap().1;),
    }.each { |head, body| loop_routes("fn mount(mut app: App) { #{head} { #{body} app = #{mount}; } }").should eq(known) }
    after = %(for name in ["a", "b"] { #{env} app = #{mount}; { let base = name; log(base); } })
    loop_routes("fn mount(mut app: App) { #{after} }").should eq(known)
    loop_routes("fn mount(mut app: App, base: String) { for name in names() { app = #{mount}; } }").should eq(known)
    once = %(std::env::args().skip(1).next().map(|base| rocket::build().mount([base.as_str(), "/api"].concat(), routes![one, two]));)
    loop_routes("fn mount() { #{once} }").should eq(known)
    loop_routes(%(fn mount(app: App) { names().iter().fold(app, |app, name| { let base: String = app.figment().extract_inner("base").unwrap(); #{mount} }) }))
      .should eq(known)
    loop_routes(%(fn mount() { AdHoc::on_ignite("api", |app| async move { let base: String = app.figment().extract_inner("base").unwrap(); #{mount} }) }))
      .should eq(known)
  end

  it "keeps the attribute path of a row whose base is unknown" do
    root = %(struct Paths; impl Paths { const ROOT: &'static str = "/"; }\n)
    table = %([(Paths::ROOT, routes![one]), ("/v1", routes![one]), ("/v2", routes![two])])
    loop_routes(root + "fn mount(mut app: App) { for (base, routes) in #{table} { app = app.mount(base, routes); } }")
      .should eq(["GET /one", "GET /v1/one", "GET /v2/two"])
  end

  it "does not mount rows that a macro of the project can skip" do
    skip = %(macro_rules! skip_b { ($b:expr) => { if $b == "/b" { continue; } }; }\n)
    mount = %(fn mount(mut app: App) { for (base, routes) in #{PAIRS} { skip_b!(base); app = app.mount(base, routes); } })
    loop_routes(skip + mount).should eq(BARE)
    loop_routes("#[macro_use] mod macros;\n" + mount, {"macros.rs" => skip}).should eq(BARE)
    loop_body(PAIRS, "println!(base); app = app.mount(base, routes);").should eq(["GET /a/one", "GET /b/two"])
  end

  it "does not read a loop value as the collector of the same name" do
    rows = %([("/a", second as fn() -> Vec<Route>)])
    mount = "app = app.mount(base, v);"
    loop_body(rows, "let mut v = first(); #{mount}", "(base, first)").should eq(BARE)
    extended = "let mut v = routes![two]; v.extend(first());"
    loop_body(rows, "#{extended} #{mount}", "(base, first)").should eq(["GET /a/two", "GET /one"])
    loop_routes("fn mount(app: App, first: Make) { #{extended} app.mount(\"/a\", v); }").should eq(["GET /a/two", "GET /one"])
  end

  it "does not pick one of several tables that a name can mean" do
    table = ->(base : String) { %(pub const TABLE: [&str; 1] = ["#{base}"];) }
    mount = "fn mount(mut app: App) { %s for base in TABLE { app = app.mount(base, routes![one, two]); } }"
    loop_routes("mod tables;\n#{table.call("/m")}\n#{mount % "use tables::*;"}", {"tables.rs" => table.call("/t")}).should eq(BARE)
    alternatives = %(#[cfg(feature = "x")] use a::TABLE;\n#[cfg(not(feature = "x"))] use b::TABLE;\nuse c::*;\n)
    loop_routes("mod a; mod b; mod c;\n#{alternatives}#{mount % ""}", {"a.rs" => table.call("/a"), "b.rs" => table.call("/b"), "c.rs" => table.call("/c")})
      .should eq(BARE)
  end

  it "bounds the registrations of one call site" do
    rows = (0..16).join(", ") { |i| %("/r#{i}") }
    mount = ->(inner : String) { "fn mount(mut app: App) { for a in [#{rows}] { for b in [#{inner}] { app = app.mount([a, b].concat(), routes![one]); } } }" }
    loop_routes(mount.call(%("/x", ""))).count(&.ends_with?("/one")).should eq(34)
    loop_routes(mount.call(rows)).should eq(BARE)
  end

  it "builds Route values of an imported table in the file that holds them" do
    loop_routes(<<-RUST, {"jobs.rs" => <<-JOBS}).should eq(["GET /a/job", "GET /one", "GET /two", "POST /b/job"])
      mod jobs;
      fn local() -> Route { Route::new(Method::Get, "/unused", run) }
      fn mount(mut app: App) { for (base, routes) in jobs::table() { app = app.mount(base, routes); } }
      RUST
      use rocket::{http::Method, Route};
      const JOB: &str = "/job";
      pub fn table() -> Vec<(&'static str, Vec<Route>)> {
          vec![("/a", vec![Route::new(Method::Get, JOB, run)]), ("/b", vec![Route::new(Method::Post, JOB, run)])]
      }
      JOBS
  end
end
