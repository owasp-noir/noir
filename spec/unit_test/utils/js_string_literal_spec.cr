require "spec"
require "../../../src/utils/js_string_literal"

describe Noir::JSStringLiteral do
  it "decodes a bounded byte view without including neighboring source" do
    source = "before '/\\u0061/한글' after"
    start = source.byte_index('\'').not_nil!
    size = source.bytesize - start - " after".bytesize
    Noir::JSStringLiteral.decode(source.to_slice[start, size]).should eq("/a/한글")
  end

  it "copies long UTF-8 spans between escapes without changing delimiters" do
    span = "항목" * 10_000
    Noir::JSStringLiteral.decode("'#{span}\\x2f#{span}\\u0061'").should eq("#{span}/#{span}a")
  end

  it "rejects invalid UTF-8 values on ordinary and escaped paths" do
    Noir::JSStringLiteral.decode(String.new(Bytes[39, 255, 39])).should be_nil
    Noir::JSStringLiteral.decode(String.new(Bytes[39, 92, 39, 255, 39])).should be_nil
    Noir::JSStringLiteral.decode("'é'").should eq("é")
  end

  it "normalizes raw template CR and CRLF line endings to line feeds" do
    Noir::JSStringLiteral.decode("`a\rb\r\nc`").should eq("a\nb\nc")
    Noir::JSStringLiteral.decode("`a\\`b\rc`").should eq("a`b\nc")
    Noir::JSStringLiteral.decode("'a\rb'").should be_nil
  end

  it "removes Unicode line separator and paragraph separator continuations" do
    ["\u2028", "\u2029"].each do |ending|
      Noir::JSStringLiteral.decode("'/first\\#{ending}/last'").should eq("/first/last")
    end
  end

  it "removes CR and CRLF continuations without leaving carriage returns" do
    ["\r", "\r\n"].each do |ending|
      Noir::JSStringLiteral.decode("'/first\\#{ending}/last'").should eq("/first/last")
    end
  end

  it "removes escaped line feeds from quoted and template strings" do
    ["'", "`"].each do |quote|
      Noir::JSStringLiteral.decode("#{quote}/first\\\n/last#{quote}").should eq("/first/last")
    end
  end

  it "retains raw line feeds only inside template literals" do
    Noir::JSStringLiteral.decode("`/first\n/last`").should eq("/first\n/last")
    Noir::JSStringLiteral.decode("'/first\n/last'").should be_nil
    Noir::JSStringLiteral.decode("`a\\`b\nc`").should eq("a`b\nc")
  end

  it "bounds braced Unicode scalar values while allowing leading zeroes" do
    Noir::JSStringLiteral.decode(%q('/\u{1f680}/\u{000000061}')).should eq("/🚀/a")
    [%q('\u{}'), %q('\u{110000}'), %q('\u{d800}'), %q('\u{ffffffff}'), %q('\u{61')].each do |source|
      Noir::JSStringLiteral.decode(source).should be_nil
    end
  end

  it "combines surrogate pairs before constructing UTF-8 output" do
    Noir::JSStringLiteral.decode(%q('/\uD83D\uDE80')).should eq("/🚀")
    [%q('\ud800\u0061'), %q('\ud800x'), %q('\udc00\ud800')].each do |source|
      Noir::JSStringLiteral.decode(source).should be_nil
    end
  end

  it "decodes fixed width Unicode literals and rejects truncated units" do
    Noir::JSStringLiteral.decode(%q('/\uD56D\uBAA9')).should eq("/항목")
    Noir::JSStringLiteral.decode(%q('\u0061')).should eq("a")
    [%q('\u123'), %q('\uZZZZ'), %q('\ud800'), %q('\udfff')].each do |source|
      Noir::JSStringLiteral.decode(source).should be_nil
    end
  end

  it "decodes two digit hexadecimal units without swallowing the closing quote" do
    Noir::JSStringLiteral.decode(%q('/\x61\xe9')).should eq("/aé")
    [%q('\x1'), %q('\xGG'), %q('\x')].each do |source|
      Noir::JSStringLiteral.decode(source).should be_nil
    end
  end

  it "accepts a null escape without guessing legacy octal sequences" do
    Noir::JSStringLiteral.decode(%q('a\0b')).should eq("a\u0000b")
    Noir::JSStringLiteral.decode(%q('\00')).should be_nil
    Noir::JSStringLiteral.decode(%q('\07')).should be_nil
  end

  it "preserves backspace form feed and vertical tab values" do
    Noir::JSStringLiteral.decode(%q('a\bb\fc\vd')).should eq("a\bb\fc\vd")
  end

  it "decodes newline carriage return and tab escapes as their runtime values" do
    Noir::JSStringLiteral.decode(%q('a\nb\rc\td')).should eq("a\nb\rc\td")
  end

  it "retains JavaScript identity escapes without accepting unfinished numeric escapes" do
    Noir::JSStringLiteral.decode(%q('/\api\z')).should eq("/apiz")
    Noir::JSStringLiteral.decode(%q('/\é')).should eq("/é")
    [%q('\1'), %q('\8'), %q('\x'), %q('\u')].each do |source|
      Noir::JSStringLiteral.decode(source).should be_nil
    end
  end

  it "decodes escaped delimiters without activating escaped interpolation" do
    Noir::JSStringLiteral.decode(%q('/user\'s')).should eq("/user's")
    Noir::JSStringLiteral.decode(%q('/a\\b\/c')).should eq("/a\\b/c")
    Noir::JSStringLiteral.decode(%q(`\${name}`)).should eq("${name}")
    Noir::JSStringLiteral.decode(%q('trailing\')).should be_nil
  end

  it "decodes complete static literals without treating expressions as paths" do
    Noir::JSStringLiteral.decode("'/items'").should eq("/items")
    Noir::JSStringLiteral.decode(%("/한글")).should eq("/한글")
    Noir::JSStringLiteral.decode("`/items`").should eq("/items")
    Noir::JSStringLiteral.decode("''").should eq("")
    ["", "'", "'open", "'a' + 'b'", "`/${key}`"].each do |source|
      Noir::JSStringLiteral.decode(source).should be_nil
    end
  end
end
