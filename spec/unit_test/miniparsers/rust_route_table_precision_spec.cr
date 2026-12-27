require "spec"
require "../../../src/miniparsers/rust_routes_macro_extractor"

private def route_table_entries(source : String)
  Noir::RustRoutesMacro.extract(source).flat_map(&.entries)
end

private def route_table_paths(args : String)
  route_table_entries("#[routes::routes(#{args})] struct Api;").map(&.path)
end

private def route_record_macro(name = "mk", matcher = "$({route: $r:literal, attr: $a:ident},)*")
  <<-RUST
    macro_rules! #{name} {
      (#{matcher}) => {
        pub mod $a {}
        #[routes::routes(routes($( $r => get($a::get) ),*))]
        struct Api;
      };
    }
    RUST
end

describe "Rust route table precision" do
  it "selects a direct table after nested metadata" do
    route_table_paths(%(meta(routes("/fake" => get(wrong))), routes("/live" => get(real)))).should eq(["/live"])
  end

  it "rejects an assignment whose value happens to be a routes call" do
    route_table_paths(%(metadata = routes("/fake" => get(wrong)))).should be_empty
  end

  it "ignores qualified helper calls" do
    route_table_paths(%(other::routes("/fake" => get(wrong)))).should be_empty
  end

  it "skips helpers in lists and brace groups" do
    route_table_paths(%([routes("/x" => get(x))], meta{routes("/y" => get(y))}, routes("/ok" => get(z)))).should eq(["/ok"])
  end

  it "allows trivia around attribute punctuation and prefix segments" do
    source = %Q(# /*mark*/ [ crate /*a*/ :: api :: routes :: routes ( routes("/ok" => get(show)) ) ] struct Api;)
    route_table_entries(source).map(&.path).should eq(["/ok"])
  end

  it "accepts an absolute attribute path" do
    route_table_entries(%(#[::routes::routes(routes("/abs" => get(show)))] struct Api;)).map(&.path).should eq(["/abs"])
  end

  it "reads raw identifiers on attribute segments, options and owners" do
    source = %(#[r#routes::r#routes(r#routes("/raw" => get(show)))] struct r#type;)
    Noir::RustRoutesMacro.extract(source).map(&.owner).should eq(["type"])
  end

  it "walks balanced attributes before a restricted owner" do
    source = %(#[routes::routes(routes("/ok" => get(show)))] #[helper(keys = [a, b])] pub (crate) struct Api;)
    Noir::RustRoutesMacro.extract(source).map(&.owner).should eq(["Api"])
  end

  it "does not attach to a later unrelated struct" do
    route_table_entries(%(#[routes::routes(routes("/x" => get(x)))] #[derive(Debug)] enum X {} struct Later;)).should be_empty
  end

  it "uses byte offsets for comments and spaced scope separators" do
    source = <<-RUST
      // 한글
      #[routes::routes(
        tag = r#"example, routes(ignored)"#,
        routes(
          /* 주석 */ "/list" => get(handlers /*a*/ :: list),
          "/child" => sub( child :: Api ),
        )
      )]
      struct Root;
      RUST
    route_table_entries(source.gsub("\n", "\r\n")).map { |e| {e.handler, e.sub, e.line} }.should eq([
      {"handlers::list", nil, 5}, {nil, "child::Api", 6},
    ])
  end

  it "normalizes raw handler and mount segments" do
    source = %(#[routes::routes(routes("/x" => [get(r#mod::r#type), sub(r#match::Api)]))] struct Api;)
    route_table_entries(source).map { |e| e.handler || e.sub }.should eq(["mod::type", "match::Api"])
  end

  it "rejects malformed handler paths without losing adjacent verbs" do
    source = %(#[routes::routes(routes("/x" => [get(a:b), post(a::), delete(42), head(a::::b), patch(ok)]))] struct Api;)
    route_table_entries(source).map(&.handler).should eq(["ok"])
  end

  it "does not join a split identifier across comments" do
    route_table_paths(%(routes("/x" => get(foo/*not a separator*/bar)))).should be_empty
  end

  it "does not read nested verbs from unsupported handlers" do
    route_table_paths(%(routes("/x" => [other(a, get(fake), b), delete(ok)]))).should eq(["/x"])
  end

  it "keeps later attributes after unsupported metadata" do
    source = %(#[routes::routes(tag = "none")] struct Ignored; #[routes::routes(routes("/x" => get(ok)))] struct Api;)
    route_table_entries(source).map(&.path).should eq(["/x"])
  end

  it "retains empty keys and a trailing verb comma" do
    route_table_paths(%(routes("" => [get(list), post(create),],))).should eq(["", ""])
  end

  it "respects cfg after spaced attributes" do
    source = %(# [routes::routes(routes("/bad" => get(bad)))] #[cfg(test)] struct Off; # [routes::routes(routes("/ok" => get(ok)))] struct On;)
    route_table_entries(source).map(&.path).should eq(["/ok"])
  end

  it "accepts bracket-delimited invocations" do
    source = route_record_macro + %(\nmk![{route: "/x", attr: foo},];)
    route_table_entries(source).map(&.handler).should eq(["foo::get"])
  end

  it "accepts brace-delimited invocations with raw keys" do
    source = route_record_macro + %(\nmk! { {route: r#"/x,}"#, attr: foo}, })
    route_table_entries(source).map(&.path).should eq(["/x,}"])
  end

  it "permits comments around macro punctuation" do
    source = route_record_macro.sub("macro_rules!", "macro_rules /*a*/ !") + %(\nmk /*b*/ ! /*c*/ ({route: "/x", attr: foo},);)
    route_table_entries(source).map(&.path).should eq(["/x"])
  end

  it "ignores unrelated qualified invocations" do
    source = route_record_macro + %(\nother::mk!({route: "/ghost", attr: foo},);)
    route_table_entries(source).should be_empty
  end

  it "does not expand invocations before the local definition" do
    source = %(mk!({route: "/earlier", attr: foo},);\n) + route_record_macro
    route_table_entries(source).should be_empty
  end

  it "keeps calls with the nearest preceding definition" do
    source = route_record_macro + %(\nmk!({route: "/one", attr: foo},);\n) +
             route_record_macro.sub("struct Api", "struct Second") + %(\nmk!({route: "/two", attr: bar},);)
    Noir::RustRoutesMacro.extract(source).map { |t| {t.owner, t.entries.map(&.path)} }.should eq([
      {"Api", ["/one"]}, {"Second", ["/two"]},
    ])
  end

  it "does not bind two records to a single-record matcher" do
    source = route_record_macro(matcher: "{route: $r:literal, attr: $a:ident}") +
             %(\nmk!({route: "/one", attr: foo}, {route: "/two", attr: bar});)
    route_table_entries(source).should be_empty
  end

  it "keeps comma-separated repetitions without a trailing separator" do
    source = route_record_macro(matcher: "$({route: $r:literal, attr: $a:ident}),+") +
             %(\nmk!({route: "/one", attr: foo}, {route: "/two", attr: bar});)
    route_table_entries(source).map(&.path).should eq(["/one", "/two"])
  end

  it "does not infer generated modules from another arm" do
    source = route_record_macro.sub("    pub mod $a {}", "").sub("mk {", "mk { (other: $a:ident) => { pub mod $a {} };") +
             %(\nmk!({route: "/one", attr: foo},);)
    route_table_entries(source).map(&.generated).should eq([false])
  end

  it "ignores fake invocations in strings and cfg-only invocations" do
    source = route_record_macro + <<-RUST
      const EXAMPLE: &str = r#"mk!({route: "/ghost", attr: foo},);"#;
      #[cfg(test)] mk![{route: "/hidden", attr: foo},];
      mk!({route: "/real", attr: foo},);
      RUST
    route_table_entries(source).map(&.path).should eq(["/real"])
  end

  it "preserves separate names across many generated tables" do
    source = String.build do |io|
      40.times do |i|
        io << route_record_macro("table#{i}") << "\ntable#{i}!({route: \"/#{i}\", attr: x},);\n"
      end
    end
    route_table_entries(source).map(&.path).should eq(Array.new(40) { |i| "/#{i}" })
  end
end

describe "Rust record macro boundaries" do
  it "restores a shadowed definition on leaving an inline module" do
    source = <<-RUST
      #{route_record_macro}
      mod nested {
        #{route_record_macro.sub("struct Api", "struct Inner")}
        mk!({route: "/child", attr: foo},);
      }
      mk!({route: "/root", attr: bar},);
      RUST
    Noir::RustRoutesMacro.extract(source).map { |t| {t.owner, t.entries.map(&.path)} }.should eq([
      {"Api", ["/root"]}, {"Inner", ["/child"]},
    ])
  end

  it "rejects an entire invocation if one record has the wrong keys" do
    source = route_record_macro + %(\nmk!({route: "/bad", attr: foo}, {wrong: "/skip", attr: bar},); mk!({route: "/good", attr: ok},);)
    route_table_entries(source).map(&.path).should eq(["/good"])
  end

  it "rejects an empty record between commas" do
    source = route_record_macro + %(\nmk!({route: "/bad", attr: foo},,);)
    route_table_entries(source).should be_empty
  end

  it "supports an optional trailing comma on a separated repetition" do
    source = route_record_macro(matcher: "$({route: $r:literal, attr: $a:ident}),* $(,)?") +
             %(\nmk!({route: "/one", attr: foo}, {route: "/two", attr: bar},);)
    route_table_entries(source).map(&.path).should eq(["/one", "/two"])
  end

  it "accepts adjacent records only for a matcher with no separators" do
    source = route_record_macro(matcher: "$({route: $r:literal, attr: $a:ident})*") +
             %(\nmk!({route: "/one", attr: foo} {route: "/two", attr: bar}); mk!({route: "/bad", attr: a}, {route: "/bad2", attr: b});)
    route_table_entries(source).map(&.path).should eq(["/one", "/two"])
  end

  it "handles the comma inside a transcriber repetition" do
    source = route_record_macro.sub("get($a::get) ),*", "get($a::get), )*") + %(\nmk!({route: "/ok", attr: foo},);)
    route_table_entries(source).map(&.path).should eq(["/ok"])
  end

  it "does not bind a record matcher that requires additional leading tokens" do
    source = route_record_macro(matcher: "special $({route: $r:literal, attr: $a:ident},)*") +
             %(\nmk!({route: "/wrong", attr: foo},);)
    route_table_entries(source).should be_empty
  end

  it "rejects a route call followed by extra tokens" do
    route_table_paths(%(routes("/bad" => get(fake)) + more)).should be_empty
  end

  it "handles raw Unicode names without changing literal contents" do
    source = %(#[routes::routes(routes(r#"/r#type/한글"# => get(모듈::읽기)))] struct 소유자;)
    route_table_entries(source).map { |e| {e.path, e.handler} }.should eq([{"/r#type/한글", "모듈::읽기"}])
  end
end
