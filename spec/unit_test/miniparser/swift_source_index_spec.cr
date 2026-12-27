require "spec"
require "../../../src/miniparsers/swift_source_index"

describe Noir::SwiftSourceIndex do
  it "keeps class modifiers out of nominal type scopes" do
    source = %q(class Controller { class func register(_ app: Application) { app.get("x", use: self.show) }; class func show(req: Request) {} })
    index = Noir::SwiftSourceIndex.new(source)
    route = index.calls.find!(&.name.==("get"))
    index.enclosing_type(route.scope).should eq("Controller")
    index.handler("self.show", route.scope).should_not be_nil
    property = %q(class Controller { class var value: Int { return 1 } })
    index = Noir::SwiftSourceIndex.new(property)
    index.enclosing_type(index.scope_at(property.index!("return"))).should eq("Controller")
  end

  it "bypasses structural caching for oversized sources" do
    source = " " * (Noir::SwiftSourceIndex::MAX_MEMO_BYTES + 1)
    first = Noir::SwiftSourceIndex.for(source)
    Noir::SwiftSourceIndex.for(source).should_not be(first)
  ensure
    Noir::ExtractionResultCache.clear_all
  end

  it "shares structural indexes across passes and clears them between scans" do
    source = %q(router.get("cached", use: show))
    first = Noir::SwiftSourceIndex.for(source)
    Noir::SwiftSourceIndex.for(source.dup).should be(first)
    first.calls.first.args.first.literal.should eq("cached")
    Noir::ExtractionResultCache.clear_all
    Noir::SwiftSourceIndex.for(source).should_not be(first)
  ensure
    Noir::ExtractionResultCache.clear_all
  end

  it "evicts old structural indexes within the entry budget" do
    source = %q(router.get("oldest"))
    first = Noir::SwiftSourceIndex.for(source)
    Noir::SwiftSourceIndex::MAX_MEMO_ENTRIES.times { |i| Noir::SwiftSourceIndex.for(%(router.get("#{i}"))) }
    Noir::SwiftSourceIndex.for(source).should_not be(first)
    Noir::SwiftSourceIndex.for(source).calls.first.args.first.literal.should eq("oldest")
  ensure
    Noir::ExtractionResultCache.clear_all
  end
  it "leaves ambiguous overloaded handlers unresolved" do
    syntax = Noir::SwiftSourceIndex.new(%q(func show(req: Request) {}; func show(value: Int) {}))
    syntax.handler("show").should be_nil
    syntax.handler("Missing.show").should be_nil
  end

  it "resolves declarations without mixing their bodies" do
    syntax = Noir::SwiftSourceIndex.new(%q(func one(req: Request) { req.query["one"] }; struct C { func two(req: Request) { req.headers["two"] } }))
    declaration = syntax.handler("C.two").not_nil!
    syntax.body(declaration.body.not_nil!)[0].should contain(%q(req.headers["two"]))
    syntax.handler("missing").should be_nil
    syntax.handler("one").not_nil!.name.should eq("one")
  end

  it "preserves aligned code buffers with nested comments and Unicode strings" do
    source = "// 한글\r\nlet value = \"메뉴\" /* outer /* inner */ end */; use(value)"
    lexer = Noir::SwiftLexer.new(source)
    lexer.code_chars.size.should eq(source.size)
    lexer.code_source.should contain("\"메뉴\"")
    lexer.code_source.should_not contain("inner")
    lexer.code_source.count('\n').should eq(1)
    Noir::SwiftSourceIndex.new(source).calls.last.arguments.should eq("value")
  end

  it "reads original argument spans with Unicode and comments intact" do
    syntax = Noir::SwiftSourceIndex.new(%q(router.get(/* ignored */ #"한글,메뉴"#, use: handler)))
    route = syntax.calls.first
    route.args.first.literal.should eq("한글,메뉴")
    route.argument("use").should eq("handler")
    route.arguments.should_not contain("ignored")
    syntax.calls.first.args.should eq(route.args)
  end

  it "keeps nested generic arguments available to independent consumers" do
    syntax = Noir::SwiftSourceIndex.new(%q(router.get("a,b", use: build(Foo<Bar, Baz>.self, "value"))))
    route = syntax.calls.first
    route.argument("use").should eq(%q(build(Foo<Bar, Baz>.self, "value")))
    syntax.calls.last.args.last.literal.should eq("value")
    route.args.first.literal.should eq("a,b")
  end

  it "decodes raw escapes only when the hash count matches" do
    Noir::SwiftSourceIndex.string_literal(%q(#"a\n\#n\#"b"#)).should eq("a\\n\n\"b")
    Noir::SwiftSourceIndex.string_literal(%q(##"\##u{1F680}"##)).should eq("🚀")
    Noir::SwiftSourceIndex.string_literal(%q(#"\##(literal)"#)).should eq(%q(\##(literal)))
  end

  it "decodes Unicode scalars and rejects invalid Unicode escapes" do
    Noir::SwiftSourceIndex.string_literal(%q("\u{D55C}\u{AE00}/\u{1F680}")).should eq("한글/🚀")
    [%q("\u{}"), %q("\u{D800}"), %q("\u{110000}"), %q("\u{xyz}"), %q("\u{123456789}")].each do |text|
      Noir::SwiftSourceIndex.string_literal(text).should be_nil
    end
  end

  it "decodes Swift escapes without treating escaped interpolation as code" do
    Noir::SwiftSourceIndex.string_literal(%q("a\tb\n\"c\\d")).should eq("a\tb\n\"c\\d")
    Noir::SwiftSourceIndex.string_literal(%q("\\(literal)")).should eq("\\(literal)")
    Noir::SwiftSourceIndex.string_literal(%q("bad\q")).should be_nil
  end

  it "rejects partial literals, interpolation and unterminated escapes" do
    [%q("a" + "b"), %q("user\(id)"), %q("bad\"), %q("""multi"""), "\"two\nlines\""].each do |text|
      Noir::SwiftSourceIndex.string_literal(text).should be_nil
    end
    Noir::SwiftSourceIndex.string_literal(%q("it's valid")).should eq("it's valid")
    Noir::SwiftSourceIndex.string_literal(%q("")).should eq("")
  end

  it "requires matching hash delimiters and skips interpolation" do
    Noir::SwiftSourceIndex::Argument.new(nil, %q(##"한글"##)).literal.should eq("한글")
    Noir::SwiftSourceIndex::Argument.new(nil, %q(#"a"# + #"b"#)).literal.should be_nil
    Noir::SwiftSourceIndex::Argument.new(nil, %q(##"bad"#)).literal.should be_nil
    Noir::SwiftSourceIndex::Argument.new(nil, %q(#"user\#(id)"#)).literal.should be_nil
  end

  it "keeps trailing closures separate from nested calls and siblings" do
    syntax = Noir::SwiftSourceIndex.new(<<-SWIFT)
      let router = Router()
      router.group("api") { group in
        group.get(
          "café,menu", handler: menu
        ); group.post("submit") { req in save(req) }
      }
      SWIFT
    group, get, post = syntax.calls[1..3]
    get.args.map(&.text).should eq([%("café,menu"), "menu"])
    get.argument("handler").should eq("menu")
    get.scope.should eq(group.body)
    post.scope.should eq(group.body)
    syntax.body(post.body.not_nil!)[0].strip.should eq("req in save(req)")
  end

  it "links a receiver across newlines, comments and trailing closures" do
    syntax = Noir::SwiftSourceIndex.new(<<-SWIFT)
      let api = app.grouped("v1")
        .grouped("users")
      api.get("a") { req in "}" }
        .post(/* comment */ "b", use: save)
      SWIFT
    syntax.calls[1].previous.should eq(0)
    syntax.calls.last.previous.should eq(2)
    syntax.calls.last.args.first.literal.should eq("b")
  end

  it "slices bodies on character boundaries with and without multibyte comments" do
    ["// comment", "// 주석"].each do |comment|
      source = "#{comment}\nfunc load() { run(42) }"
      index = Noir::SwiftSourceIndex.new(source)
      index.body(index.calls.first.body.not_nil!).should eq({" run(42) ", 2})
      index.calls.last.args.first.text.should eq("42")
    end
  end

  it "keeps plain literal decoding strict for quotes and line breaks" do
    Noir::SwiftSourceIndex.string_literal(%q("메뉴")).should eq("메뉴")
    Noir::SwiftSourceIndex.string_literal(%q("one" + "two")).should be_nil
    Noir::SwiftSourceIndex.string_literal("\"a\rb\"").should be_nil
    Noir::SwiftSourceIndex.string_literal("\"").should be_nil
  end

  it "does not truncate a qualified receiver at a long comment" do
    source = "service./*#{"x" * 500}*/app?.get(1); app!.post(2)"
    Noir::SwiftSourceIndex.new(source).calls.map(&.receiver).should eq(["service.app", "app"])
  end

  it "aligns successive calls after Unicode code points outside literals" do
    index = Noir::SwiftSourceIndex.new("let 이름 = 1\nstruct A { func run() { let 값 = 2; app.get(\"한글\") } }")
    call = index.calls.last
    call.row.should eq(1)
    call.receiver.should eq("app")
    call.args.first.literal.should eq("한글")
    index.enclosing_type(call.scope).should eq("A")
  end

  it "allows comments between generic calls and their argument lists" do
    source = "func /* sign */ routes(_ app: Application) { app.get /* path */ (\"ok\") {} }"
    calls = Noir::SwiftSourceIndex.new(source).calls
    calls.first.declaration?.should be_true
    calls.last.args.first.literal.should eq("ok")
  end

  it "stops closure header reads at sibling scopes" do
    index = Noir::SwiftSourceIndex.new(%q(a { "text" }; b { req in req }; c {}))
    index.calls.map { |call| index.closure_parameters(call.body.not_nil!) }.should eq([[] of String, ["req"], [] of String])
  end

  it "does not give bodyless requirements the next declaration's body" do
    index = Noir::SwiftSourceIndex.new("protocol Routes { func show()\n var value: String { get } }\nfunc real()\n async throws -> String\n { return value }")
    index.calls.find!(&.name.==("show")).body.should be_nil
    index.handler("real").should_not be_nil
  end

  it "keeps chain links across comments and nested unrelated calls" do
    index = Noir::SwiftSourceIndex.new("router.group(f(g())) /* gap */\n .get(\"x\") {}; other()")
    index.calls.find!(&.name.==("get")).previous.should eq(0)
    index.calls.last.previous.should be_nil
  end

  it "reuses unmasked source text when no lexical span needs replacement" do
    source = "func run() { work() }"
    lexer = Noir::SwiftLexer.new(source)
    lexer.masked_source.should be(source)
    lexer.code_source.should be(source)
  end

  it "keeps single-argument offsets through comments and Unicode" do
    source = %q( /* 한글 */ use:  { req in handle(req) })
    arg = Noir::SwiftSourceIndex.arguments(source).first
    arg.offset.should eq(source.index!('{'))
    arg.label.should eq("use")
    Noir::SwiftSourceIndex.arguments(" /* nothing */ ").should be_empty
  end

  it "preserves closure offsets in ASCII and multibyte argument lists" do
    ["menu", "메뉴"].each do |path|
      source = %(router.get("#{path}", use: { req in req }))
      call = Noir::SwiftSourceIndex.new(source).calls.first
      call.argument_body("use").should eq(source.index!('{'))
    end
  end

  it "distinguishes labels from colons inside plain route arguments" do
    args = Noir::SwiftSourceIndex.arguments("  \":id\", method:  .get  ")
    args.first.label.should be_nil
    args.last.text.should eq(".get")
    args.last.offset.should eq("  \":id\", method:  .get  ".index!('.'))
  end

  it "reads the correct line for a wrapped property after multibyte code" do
    index = Noir::SwiftSourceIndex.new("let 이름 = 0\n@Option(help: \"메뉴\")\nvar output: String")
    item = index.properties.first
    item.row.should eq(2)
    item.arguments.should eq(%q(help: "메뉴"))
  end

  it "slices code and mask independently when only one contains Unicode" do
    source = %q("한글" /* 글 */ value)
    view = Noir::SwiftLexer.new(source)
    view.code_slice(0, 4).should eq(%q("한글"))
    view.masked_slice(0, 4).should eq(%q("  "))
    view.code_slice(source.index!("value"), source.size).should eq("value")
  end

  it "shares immutable reference scans among consumers" do
    index = Noir::SwiftSourceIndex.new("let second = first\nlet third = second")
    index.references.map(&.target).should eq(["first", "second"])
    index.references.should be(index.references)
  end

  it "keeps comments and module qualifiers transparent to property wrappers" do
    index = Noir::SwiftSourceIndex.new("@ArgumentParser.Option /* field */ var name: String")
    index.properties.map { |p| {p.wrapper, p.name} }.should eq([{"Option", "name"}])
  end
end
