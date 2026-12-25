require "../../spec_helper"
require "../../../src/miniparsers/rust_routes_macro_extractor"

describe Noir::RustRoutesMacro do
  it "reads verbs, multi-verb lists and sub mounts, skipping comments and macro fragments" do
    source = <<-RUST
      #[routes::routes(
          routes(
              "" => [get(list), post(create)],
              // "/ghost" => get(ghost),
              "/{id}" => delete(remove),
              "/x" => sub(x::XApi),
              $( $route => get($attr::get) ),*
          ),
          tag = "T",
      )]
      pub struct ThingsApi;
      RUST
    tables = Noir::RustRoutesMacro.extract(source)
    tables.size.should eq 1
    tables[0].owner.should eq "ThingsApi"
    tables[0].entries.map { |e| {e.path, e.verb, e.handler, e.sub} }.should eq [
      {"", "GET", "list", nil},
      {"", "POST", "create", nil},
      {"/{id}", "DELETE", "remove", nil},
      {"/x", nil, nil, "x::XApi"},
    ]
    tables[0].entries[0].line.should eq 3
  end

  it "binds record keys through the matcher's metavariables, not by name" do
    source = <<-RUST
      macro_rules! mk {
          ($({route: $r:literal, update_verb: $uv:ident, attr: $a:ident},)*) => {
              pub mod $a {}
              #[routes::routes(routes(
                  $( $r => [get($a::get), $uv($a::update)] ),*
              ))]
              pub struct Api;
          };
      }
      mk!(
          {route: "/x", update_verb: put, attr: xx},
      );
      RUST
    entries = Noir::RustRoutesMacro.extract(source)[0].entries
    entries.map { |e| {e.path, e.verb, e.handler, e.generated} }.should eq [
      {"/x", "GET", "xx::get", true},
      {"/x", "PUT", "xx::update", true},
    ]
  end

  it "reads values with arrows, generics and comparisons, and keeps later records" do
    source = <<-RUST
      macro_rules! mk {
          ($({route: $r:literal, value_type: $t:ty, extra: $e:expr, attr: $a:ident},)*) => {
              #[routes::routes(routes(
                  $( $r => get($a::get) ),*
              ))]
              pub struct Api;
          };
      }
      mk!(
          {route: "/arrow", value_type: fn(u32) -> u32, extra: 1, attr: aa},
          {route: "/map", value_type: HashMap<String, u32>, extra: 1 < 2, attr: bb},
          {route: "/char", value_type: u8, extra: ')', attr: cc},
          {route: "/last", value_type: u8, extra: 3, attr: cc},
      );
      RUST
    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.path).should eq ["/arrow", "/map", "/char", "/last"]
  end

  it "expands only invocations the table's own arm accepts" do
    source = <<-RUST
      macro_rules! mk {
          ({route: $r:literal, attr: $a:ident}) => {
              pub mod $a {}
          };
          ($({route: $r:literal, attr: $a:ident},)*) => {
              #[routes::routes(routes(
                  $( $r => get($a::get) ),*
              ))]
              pub struct Api;
          };
      }
      mk!({route: "/single", attr: one});
      mk!({route: "/b1", attr: b1}, {route: "/b2", attr: b2},);
      RUST
    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.path).should eq ["/b1", "/b2"]
  end

  it "does not expand macro invocations inside raw strings" do
    source = <<-RUST
      macro_rules! mk {
          ($({route: $r:literal, attr: $a:ident},)*) => {
              #[routes::routes(routes(
                  $( $r => get($a::get) ),*
              ))]
              pub struct Api;
          };
      }
      let docs = r#"mk!({route: "/ghost", attr: ghost},);"#;
      mk!({route: "/real", attr: real},);
      RUST

    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.path).should eq ["/real"]
  end

  it "keeps commas inside raw string macro arguments" do
    source = <<-RUST
      macro_rules! mk {
          ($({route: $r:literal, attr: $a:ident},)*) => {
              #[routes::routes(routes(
                  $( $r => get($a::get) ),*
              ))]
              pub struct Api;
          };
      }
      mk!({route: r#"/quoted/"comma,segment"#, attr: raw},);
      RUST

    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.path).should eq ["/quoted/\"comma,segment"]
  end

  it "does not mark a handler of an unrelated module as macro-generated" do
    source = <<-RUST
      macro_rules! mk {
          ($({route: $r:literal, attr: $a:ident},)*) => {
              pub mod $a {}
              #[routes::routes(routes(
                  "/ext" => get(external_crate::get),
                  $( $r => get($a::get) ),*
              ))]
              pub struct Api;
          };
      }
      mk!({route: "/in", attr: inner},);
      RUST
    Noir::RustRoutesMacro.extract(source)[0].entries.map { |e| {e.path, e.generated} }.should eq [{"/ext", false}, {"/in", true}]
  end

  it "does not infer generated modules from macro comments" do
    source = <<-RUST
      macro_rules! mk {
          ($({route: $r:literal, handler: $h:ident},)*) => {
              // mod $h is documentation, not a transcriber item.
              #[routes::routes(routes(
                  $( $r => get($h::get) ),*
              ))]
              pub struct Api;
          };
      }
      mk!({route: "/x", handler: external},);
      RUST

    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.generated).should eq [false]
  end

  it "terminates on an unclosed attribute" do
    Noir::RustRoutesMacro.extract("#[routes::routes(routes(\"/a\" => get(a))\npub struct A;").should be_empty
  end

  it "ignores an attribute with no struct" do
    Noir::RustRoutesMacro.extract("#[derive(Debug)]\nstruct A;\n#[routes::routes(routes(\"/a\" => get(a)))]\nfn f() {}").should be_empty
  end

  it "preserves URL separators inside route path strings" do
    source = <<-RUST
      #[routes::routes(routes(
          "/proxy/http://service.test/items" => get(forward),
      ))]
      struct ProxyApi;
      RUST

    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.path).should eq ["/proxy/http://service.test/items"]
  end

  it "skips nested block comments between route tokens" do
    source = <<-RUST
      #[routes::routes(routes(
          "/items" /* ) outer /* ( nested */ comment */ => get(list),
      ))]
      struct ItemsApi;
      RUST

    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.handler).should eq ["list"]
  end

  it "reads raw string route keys with embedded comment markers" do
    source = <<-RUST
      #[routes::routes(routes(
          r#"/proxy/http://service.test/items"# => get(forward),
      ))]
      struct ProxyApi;
      RUST

    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.path).should eq ["/proxy/http://service.test/items"]
  end

  it "does not treat delimiters inside raw route strings as macro delimiters" do
    source = <<-RUST
      #[routes::routes(routes(r#"/api/")/items"# => get(show)))]
      struct Api;
      RUST

    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.path).should eq ["/api/\")/items"]
  end

  it "does not split raw route strings at embedded commas" do
    source = <<-RUST
      #[routes::routes(routes(r#"/quoted/"comma,segment"# => get(show)))]
      struct Api;
      RUST

    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.path).should eq ["/quoted/\"comma,segment"]
  end

  it "ignores route attributes inside source strings and comments" do
    source = <<-RUST
      let sample = r#"#[routes::routes(routes("/string" => get(fake)))]
      pub struct StringApi;"#;
      /* #[routes::routes(routes("/block" => get(fake)))]
         pub struct BlockApi; */
      // #[routes::routes(routes("/line" => get(fake)))]
      #[routes::routes(routes("/real" => get(real)))]
      struct RealApi;
      RUST

    Noir::RustRoutesMacro.extract(source).flat_map(&.entries.map(&.path)).should eq ["/real"]
  end

  it "does not let character literals hide following route attributes" do
    source = <<-RUST
      let quote = '"';
      #[routes::routes(routes("/visible" => get(show)))]
      struct VisibleApi;
      RUST
    Noir::RustRoutesMacro.extract(source).flat_map(&.entries.map(&.path)).should eq ["/visible"]
  end

  it "allows comments between route attributes and their owner" do
    source = <<-RUST
      #[routes::routes(routes("/real" => get(real)))]
      /* comments may separate an outer attribute from its struct */
      pub struct RealApi;
      RUST

    Noir::RustRoutesMacro.extract(source)[0].owner.should eq("RealApi")
  end

  it "decodes Rust escapes in ordinary route keys" do
    source = <<-'RUST'
      #[routes::routes(routes("/users/\x7bid\x7d" => get(show)))]
      struct UsersApi;
      RUST

    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.path).should eq ["/users/{id}"]
  end

  it "removes Rust string line continuations from route keys" do
    source = String.build do |io|
      io << "#[routes::routes(routes(\"/api/"
      io << '\\' << '\n'
      io << "  users\" => get(show)))]\nstruct Api;"
    end

    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.path).should eq ["/api/users"]
  end

  it "does not take a table from tag text or a comment before the real routes" do
    source = <<-RUST
      #[routes::routes(
        tag = r#"routes("/fake" => get(fake))"#,
        /* routes("/comment" => get(wrong)) */
        routes("/live" => get(real)),
      )]
      pub struct Live;
      RUST
    Noir::RustRoutesMacro.extract(source).flat_map(&.entries.map(&.path)).should eq ["/live"]
  end

  it "rejects test-only tables, including cfg placed after the table" do
    source = <<-RUST
      // 🦀
      #[routes::routes(routes("/hidden" => get(hidden)))]
      #[cfg(test)]
      struct Hidden;
      #[cfg(test)]
      mod mocks {
        #[routes::routes(routes("/mock" => get(mock)))]
        struct Mock;
      }
      #[cfg(any(test, feature = "api"))]
      #[routes::routes(routes("/live" => get(real)))]
      pub struct Live;
      RUST
    Noir::RustRoutesMacro.extract(source).map(&.owner).should eq ["Live"]
  end

  it "ignores test-only invocations and comments inside records" do
    source = <<-RUST
      macro_rules! mk {
          // 🦀
          ($({route: $r:literal, attr: $a:ident},)*) => {
              #[routes::routes(routes($( $r => get($a::get) ),*))]
              pub struct Api;
          };
      }
      #[cfg(test)]
      mk!({route: "/hidden", attr: hidden},);
      mk!(
          /* 🦀 */ {route: r#"/한글,//raw"#, /* , attr: fake */ attr: hello},
          {route: "/ok", attr: yes}, // trailing comment
      );
      RUST
    entries = Noir::RustRoutesMacro.extract(source)[0].entries
    entries.map { |e| {e.path, e.handler} }.should eq [{"/한글,//raw", "hello::get"}, {"/ok", "yes::get"}]
  end

  it "preserves byte alignment and source lines across tables and nested comments" do
    source = <<-'RUST'
      // 🦀
      #[routes::routes(routes(
          "/한글" => get(first),
          /* outer
             /* inner */ */
          "/\u{1f980}" => post(second)
      ))]
      struct One;
      #[routes::routes(routes(r#"/💡"# => get(third)))]
      struct Two;
      RUST
    entries = Noir::RustRoutesMacro.extract(source.gsub("\n", "\r\n")).flat_map(&.entries)
    entries.map { |e| {e.path, e.line} }.should eq [{"/한글", 3}, {"/🦀", 6}, {"/💡", 9}]
  end

  it "keeps the attribute budget in characters with UTF-8 comments" do
    comment = "한" * 7_000
    source = %Q(#[routes::routes(/* #{comment} */ routes("/ok" => get(show)))] struct Api;)
    Noir::RustRoutesMacro.extract(source).map(&.owner).should eq ["Api"]
  end

  it "does not join tokens across comments or report invalid keys" do
    source = <<-'RUST'
      #[routes::routes(routes(
        "/split" => ge/* comment */t(fake),
        "/bad\xff" => get(fake),
        br"/bytes" => get(fake),
        "/ok" => get(real)
      ))]
      struct Api;
      RUST
    Noir::RustRoutesMacro.extract(source)[0].entries.map(&.path).should eq ["/ok"]
  end
end
