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
end
