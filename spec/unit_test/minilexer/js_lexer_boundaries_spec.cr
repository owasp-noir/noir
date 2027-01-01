require "spec"
require "../../../src/minilexers/js_lexer"

describe "JavaScript lexer source boundaries" do
  it "returns a fresh token stream on each pass over the same source" do
    ["", "x = /x/;", "한 = /x/;"].each do |source|
      lexer = Noir::JSLexer.new(source)
      first = lexer.tokenize
      expected = first.map { |token| {token.type, token.value, token.position} }
      second = lexer.tokenize
      second.map { |token| {token.type, token.value, token.position} }.should eq(expected)
      first.size.should eq(expected.size)
      second.should_not be(first)
    end
  end

  it "keeps embedded NULs in strings and scans past NULs in comments" do
    ["a", "한"].each do |prefix|
      ["// before\0after\n", "/* before\0after */"].each do |comment|
        source = "'#{prefix}\0b';#{comment}next"
        tokens = Noir::JSLexer.new(source).tokenize
        tokens.map(&.value).should eq(["#{prefix}\0b", ";", "next"])
        tokens.last.position.should eq(source.index!("next"))
      end
    end
  end

  it "decodes static template tokens and keeps escaped interpolation literal" do
    tokens = Noir::JSLexer.new(%q(app.get(`/\u0061pi/\${fixed}`, handler))).tokenize
    tokens.find!(&.type.==(:string)).value.should eq("/api/${fixed}")
    tokens = Noir::JSLexer.new(%q(app.get(`/\x61pi`, handler))).tokenize
    tokens.find!(&.type.==(:template_literal)).value.should eq("/api")
  end
  it "decodes numeric and identity escapes in quoted route tokens without moving positions" do
    ["", "한 "].each do |prefix|
      source = prefix + %q(app.get('/\x61pi/\uD83D\uDE80/\q', handler);)
      token = Noir::JSLexer.new(source).tokenize.find!(&.type.==(:string))
      token.value.should eq("/api/🚀/q")
      source[token.position].should eq('\'')
    end
    Noir::JSLexer.new(%q(app.get('/\xZZ', handler))).tokenize.none?(&.type.==(:string)).should be_true
  end
  it "locates punctuation at its source character on ASCII and Unicode input" do
    ["a", "한"].each do |prefix|
      source = prefix + "(){}[],:;.+="
      tokens = Noir::JSLexer.new(source).tokenize
      tokens.skip(1).each do |token|
        source[token.position].to_s.should eq(token.value)
      end
    end
  end

  it "locates literals at their opening delimiter despite decoded escapes" do
    source = %(한 'a\\'b' `a\\`b`; /x/)
    literals = Noir::JSLexer.new(source).tokenize.select(&.type.in?(:string, :template_literal, :regex))
    literals.map(&.position).should eq([2, 9, 17])
    literals.map { |token| source[token.position] }.should eq(['\'', '`', '/'])
  end

  it "removes escaped line continuations from the actual route value" do
    ["\n", "\r", "\r\n", "\u2028", "\u2029"].each do |ending|
      source = "app.get('/items\\#{ending}/list', handler)"
      literal = Noir::JSLexer.new(source).tokenize.find!(&.type.==(:string))
      literal.value.should eq("/items/list")
      literal.position.should eq(8)
    end
  end

  it "keeps empty and leading-escape strings aligned on both source paths" do
    {"''" => "", "'\\\\'" => "\\", "'\\''" => "'", "\"\\\"\"" => "\""}.each do |literal, value|
      ["", "/* 한 */ "].each do |prefix|
        source = prefix + literal + ";next"
        tokens = Noir::JSLexer.new(source).tokenize
        string = tokens.find!(&.type.==(:string))
        string.value.should eq(value)
        string.position.should eq(prefix.size)
        tokens.last.value.should eq("next")
        tokens.last.position.should eq(prefix.size + literal.size + 1)
      end
    end
  end

  it "recognizes a leading regex without leaking its quotes into later routes" do
    source = %(/["']/.test(value); app.get('/live', handler))
    tokens = Noir::JSLexer.new(source).tokenize
    tokens.first.type.should eq(:regex)
    tokens.select(&.type.==(:string)).map(&.value).should eq(["/live"])
  end

  it "recognizes regex operands after yield and await" do
    %w[yield await].each do |keyword|
      tokens = Noir::JSLexer.new("#{keyword} /[\"']/; app.get('/live', handler)").tokenize
      tokens[1].type.should eq(:regex)
      tokens.select(&.type.==(:string)).map(&.value).should eq(["/live"])
    end
  end

  it "keeps the Unicode sets flag attached to its regex literal" do
    tokens = Noir::JSLexer.new("const re = /[a-z]/v; next()").tokenize
    tokens.find!(&.type.==(:regex)).value.should eq("[a-z]\x00v")
    tokens.select(&.type.==(:identifier)).map(&.value).should eq(%w[re next])
  end

  it "keeps long unescaped string values and following source positions" do
    ["a", "한"].each do |unit|
      text = unit * 20_000
      tokens = Noir::JSLexer.new("'#{text}';next").tokenize
      tokens.first.value.should eq(text)
      tokens.first.position.should eq(0)
      tokens.last.position.should eq(text.size + 3)
    end
  end

  it "keeps raw nested template text and decodes escaped backticks and backslashes" do
    source = "`a${items.map(i => `x${i}`)}\\`b\\\\c`;next"
    tokens = Noir::JSLexer.new(source).tokenize
    tokens.first.value.should eq("a${items.map(i => `x${i}`)}`b\\c")
    tokens.first.position.should eq(0)
    tokens.last.value.should eq("next")
  end
end

describe "JavaScript regex payloads" do
  it "retains slashes, escapes and flags on ASCII and Unicode paths" do
    ["x", "한"].each do |part|
      source = "/[//]#{part}\\/end/dgim;next"
      tokens = Noir::JSLexer.new(source).tokenize
      tokens.first.value.should eq("[//]#{part}\\/end\x00dgim")
      tokens.last.position.should eq(source.index!("next"))
    end
  end

  it "treats a keyword after member access as a value in division" do
    tokens = Noir::JSLexer.new("obj.return / count / scale").tokenize
    tokens.count(&.type.==(:operator)).should eq(2)
    tokens.none?(&.type.==(:regex)).should be_true
  end

  it "resumes after a carriage return in an unfinished string" do
    tokens = Noir::JSLexer.new("'cut\rapp.get('/live', handler)").tokenize
    tokens.select(&.type.==(:string)).map(&.value).should eq(["cut", "/live"])
  end
end
