require "spec"
require "../../../src/minilexers/swift_lexer"

describe "Swift extended regex literals" do
  it "masks regex bodies without corrupting subsequent code or scopes" do
    source = %q(let pattern = #/app.get("fake") { [}()] }/#; real())
    lexer = Noir::SwiftLexer.new(source)
    lexer.masked_source.should_not contain("app.get")
    lexer.masked_source.should contain("real()")
    lexer.masked_source.count('{').should eq(0)
    lexer.in_code?(source.index!("fake")).should be_false
  end

  it "preserves executable interpolation and multiline alignment" do
    source = "let pattern = ##/\n" + %q(value \##(Service.pattern()) { } /##; done())
    lexer = Noir::SwiftLexer.new(source)
    lexer.masked_source.should contain("Service.pattern()")
    lexer.masked_source.should contain("done()")
    lexer.masked.size.should eq(source.size)
    lexer.masked_source.count('\n').should eq(1)
  end

  it "masks complete bare regexes at expression starts without swallowing divisions" do
    source = %q(let p = /foo\/app.get("fake")/; let x = a/b/c; app.get("ok"))
    view = Noir::SwiftLexer.new(source)
    view.masked_source.scan(/app\.get/).size.should eq(1)
    view.masked_source.should contain("a/b/c")
    Noir::SwiftLexer.new("let p = /broken\napp.get()").masked_source.should contain("app.get()")
  end

  it "masks nested regexes inside string interpolations" do
    source = %q(let s = "value \(matches(#/app.get("fake")/#, /other.run()/))"; done())
    view = Noir::SwiftLexer.new(source)
    view.masked_source.should_not contain("app.get")
    view.masked_source.should_not contain("other.run")
    view.masked_source.should contain("done()")
  end

  it "skips successive comments before a bare regex" do
    source = "let r = /* note */ // pattern\n /fake()/; let x = a /* value */ /b/c"
    view = Noir::SwiftLexer.new(source)
    view.masked_source.should_not contain("fake")
    view.masked_source.should contain("/b/c")
  end

  it "masks returned regexes while retaining divisions after identifiers" do
    source = %q(func rule() { return /app.get("ghost")/ }; let a = myreturn/b/c)
    view = Noir::SwiftLexer.new(source)
    view.masked_source.should_not contain("ghost")
    view.masked_source.should contain("myreturn/b/c")
  end
end
