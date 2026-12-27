require "spec"
require "../../../src/minilexers/swift_lexer"

describe "Swift lexer cache budgets" do
  it "shares equal content and resets between scans" do
    source = "let value = 1"
    first = Noir::SwiftLexer.for(source)
    Noir::SwiftLexer.for(source.dup).should be(first)
    Noir::ExtractionResultCache.clear_all
    Noir::SwiftLexer.for(source).should_not be(first)
  ensure
    Noir::ExtractionResultCache.clear_all
  end

  it "evicts old entries without returning another source's lexer" do
    source = "let oldest = 1"
    first = Noir::SwiftLexer.for(source)
    Noir::SwiftLexer::MAX_MEMO_ENTRIES.times { |i| Noir::SwiftLexer.for("let n#{i} = #{i}") }
    Noir::SwiftLexer.for(source).should_not be(first)
    Noir::SwiftLexer.for(source).code_source.should eq(source)
  ensure
    Noir::ExtractionResultCache.clear_all
  end

  it "keeps an oversized source out of the shared cache" do
    source = " " * (Noir::SwiftLexer::MAX_MEMO_BYTES + 1)
    first = Noir::SwiftLexer.for(source)
    Noir::SwiftLexer.for(source).should_not be(first)
  ensure
    Noir::ExtractionResultCache.clear_all
  end
end
