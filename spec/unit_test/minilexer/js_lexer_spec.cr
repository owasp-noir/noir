require "spec"
require "../../../src/minilexers/js_lexer"

describe Noir::JSLexer do
  describe "initialize" do
    it "initializes with source code" do
      lexer = Noir::JSLexer.new("var x = 1;")
      lexer.should be_a(Noir::JSLexer)
    end
  end

  describe "tokenize" do
    it "tokenizes basic punctuation" do
      lexer = Noir::JSLexer.new("(){}[],:;.")
      tokens = lexer.tokenize
      tokens.map(&.type).should eq([
        :lparen, :rparen, :lbrace, :rbrace, :lbracket, :rbracket,
        :comma, :colon, :semicolon, :dot,
      ])
      tokens.map(&.value).should eq(["(", ")", "{", "}", "[", "]", ",", ":", ";", "."])
    end

    it "tokenizes operators" do
      lexer = Noir::JSLexer.new("+ =")
      tokens = lexer.tokenize
      tokens.map(&.type).should eq([:plus, :assign])
      tokens.map(&.value).should eq(["+", "="])
    end

    it "tokenizes numbers" do
      lexer = Noir::JSLexer.new("123 45.67")
      tokens = lexer.tokenize
      tokens.map(&.type).should eq([:number, :number])
      tokens.map(&.value).should eq(["123", "45.67"])
    end

    it "keeps radix literals and exponents out of the identifier stream" do
      # Reduced from bmp-js 0.1.0 lib/decoder.js, pdf-lib 1.17.1
      # src/utils/unicode.ts and @pdf-lib/upng 1.0.1 cjs/UPNG.js.
      code = "fill(0xff); push(0xef, 0xbb, 0xbf); new W(15e3); x < 1e-9"
      tokens = Noir::JSLexer.new(code).tokenize
      tokens.select { |token| token.type == :identifier }.map(&.value).should eq(%w[fill push W x])
      tokens.select { |token| token.type == :number }.map(&.value).should eq(%w[0xff 0xef 0xbb 0xbf 15e3 1e-9])
    end

    it "preserves numeric spelling and character positions after Unicode text" do
      values = %w[0XCA_FE 0b1010_0101n 0O7_1 1_000n 2.5E+3 .125 1. 1.e2 3_4.5_6e7_8]
      code = "/* 한글 */ " + values.join(" ")
      tokens = Noir::JSLexer.new(code).tokenize
      tokens.map(&.value).should eq(values)
      tokens.each do |token|
        token.type.should eq(:number)
        code[token.position, token.value.size].should eq(token.value)
      end
    end

    it "leaves property access and spread dots outside numbers" do
      tokens = Noir::JSLexer.new("1..toString() + 0xff.toString() + [...xs]").tokenize
      tokens.select { |token| token.type == :number }.map(&.value).should eq(%w[1. 0xff])
      tokens.count { |token| token.type == :dot }.should eq(5)
    end

    it "does not eat incomplete exponents, radix prefixes or separators" do
      tokens = Noir::JSLexer.new("1e+ 0x 0b2 3__4 5_ 6E").tokenize
      tokens.map(&.value).should eq(%w[1 e + 0 x 0 b2 3 __4 5 _ 6 E])
    end

    it "tokenizes strings" do
      lexer = Noir::JSLexer.new("'single' \"double\"")
      tokens = lexer.tokenize
      tokens.map(&.type).should eq([:string, :string])
      tokens.map(&.value).should eq(["single", "double"])
    end

    it "tokenizes strings with escapes" do
      lexer = Noir::JSLexer.new("'sin\\'gle' \"dou\\\"ble\"")
      tokens = lexer.tokenize
      tokens.map(&.type).should eq([:string, :string])
      tokens.map(&.value).should eq(["sin'gle", "dou\"ble"])
    end

    it "tokenizes template literals" do
      lexer = Noir::JSLexer.new("`template`")
      tokens = lexer.tokenize
      tokens.map(&.type).should eq([:template_literal])
      tokens.map(&.value).should eq(["template"])
    end

    it "tokenizes identifiers and keywords" do
      lexer = Noir::JSLexer.new("function const var let return if else for while")
      tokens = lexer.tokenize
      tokens.each do |token|
        token.type.should eq(:keyword)
      end
    end

    it "tokenizes literals" do
      lexer = Noir::JSLexer.new("true false null undefined")
      tokens = lexer.tokenize
      tokens.each do |token|
        token.type.should eq(:literal)
      end
    end

    it "tokenizes HTTP methods" do
      lexer = Noir::JSLexer.new("GET POST PUT DELETE OPTIONS HEAD PATCH QUERY")
      tokens = lexer.tokenize
      tokens.each do |token|
        token.type.should eq(:http_method)
      end
    end

    it "tokenizes standard identifiers" do
      lexer = Noir::JSLexer.new("myVar _private $special")
      tokens = lexer.tokenize
      tokens.map(&.type).should eq([:identifier, :identifier, :identifier])
    end

    it "reads the same words and offsets on ASCII and multibyte input" do
      ["/* a */", "/* 文 */"].each do |prefix|
        code = "#{prefix} const $value_2 = 0xFe; FooBar"
        tokens = Noir::JSLexer.new(code).tokenize
        words = tokens.select(&.type.in?(:identifier, :keyword, :number))
        words.map(&.value).should eq(%w[const $value_2 0xFe FooBar])
        words.map(&.position).should eq([8, 14, 25, 31])
      end
    end

    it "keeps mixed-script names intact as in geodesy 2.4.0" do
      code = "δt ṫx λ1 Δφ cosθₘ aʹ 한글값2 文字"
      tokens = Noir::JSLexer.new(code).tokenize
      tokens.map(&.value).should eq(code.split)
      tokens.each do |token|
        token.type.should eq(:identifier)
        code[token.position, token.value.size].should eq(token.value)
      end
    end

    it "accepts combining marks and joiners only within a name" do
      code = "\u0301 a\u0301 b\u200Cc d\u200De e·f Ⅳ 𐐀a"
      tokens = Noir::JSLexer.new(code).tokenize
      tokens.map(&.value).should eq(code.split)
      tokens.first.type.should eq(:unknown)
      tokens.skip(1).all? { |token| token.type == :identifier }.should be_true
    end

    it "keeps non-identifier symbols out of adjacent names" do
      tokens = Noir::JSLexer.new("π×x😀y").tokenize
      tokens.map(&.type).should eq([:identifier, :unknown, :identifier, :unknown, :identifier])
    end

    it "distinguishes private names from ordinary identifiers and keywords" do
      # @internationalized/date 3.8.2 declares #type in CalendarDate.ts.
      tokens = Noir::JSLexer.new("class C { #type; #return; #δ2; }").tokenize
      names = tokens.select { |token| token.type == :private_identifier }
      names.map(&.value).should eq(%w[#type #return #δ2])
      names.map(&.position).should eq([10, 17, 26])
      tokens.select { |token| token.type == :identifier }.map(&.value).should eq(["C"])
    end

    it "keeps a hash separate without a valid private name" do
      tokens = Noir::JSLexer.new("#1 # x #").tokenize
      tokens.map(&.type).should eq([:unknown, :number, :unknown, :identifier, :unknown])
    end

    it "ignores the semver 7.8.5 hashbang only at the start of the file" do
      code = "#!/usr/bin/env node\nconst x = '#!';"
      tokens = Noir::JSLexer.new(code).tokenize
      tokens.map(&.value).should eq(%w[const x = #! ;])
      tokens.first.position.should eq(20)
      Noir::JSLexer.new("x\n#!y").tokenize.last.value.should eq("y")
    end

    it "ends hashbangs and line comments at JavaScript line terminators" do
      ["\r", "\r\n", "\n", "\u2028", "\u2029"].each do |ending|
        code = "#!node#{ending}first // note#{ending}second"
        Noir::JSLexer.new(code).tokenize.map(&.value).should eq(%w[first second])
      end
    end

    it "keeps literal boundaries identical on byte and character input" do
      body = "const name = `a${b}`; const re = /[a-z]/i; x = 'ok';"
      ascii = Noir::JSLexer.new("/* x */" + body).tokenize
      mixed = Noir::JSLexer.new("/* 文 */" + body).tokenize
      mixed.map { |t| {t.type, t.value, t.position} }.should eq(
        ascii.map { |t| {t.type, t.value, t.position} }
      )
    end

    it "tokenizes single line comments" do
      lexer = Noir::JSLexer.new("// this is a comment\nvar x")
      tokens = lexer.tokenize
      # Comments are skipped in JSLexer, so we expect only "var x" tokens
      tokens.map(&.type).should eq([:keyword, :identifier])
      tokens.map(&.value).should eq(["var", "x"])
    end

    it "tokenizes multi-line comments" do
      lexer = Noir::JSLexer.new("/* comment */ var x")
      tokens = lexer.tokenize
      tokens.map(&.type).should eq([:keyword, :identifier])
    end

    it "tokenizes regex literals" do
      lexer = Noir::JSLexer.new("return /abc/;")
      tokens = lexer.tokenize
      tokens.map(&.type).should eq([:keyword, :regex, :semicolon])
      # Regex value includes flags after \x00
      tokens[1].value.should eq("abc\x00")
    end

    it "tokenizes regex with flags" do
      lexer = Noir::JSLexer.new("return /abc/gi;")
      tokens = lexer.tokenize
      tokens[1].type.should eq(:regex)
      tokens[1].value.should eq("abc\x00gi")
    end

    it "tokenizes regex with character classes" do
      lexer = Noir::JSLexer.new("return /[a-z]/;")
      tokens = lexer.tokenize
      tokens[1].type.should eq(:regex)
      tokens[1].value.should eq("[a-z]\x00")
    end

    it "distinguishes division from regex" do
      # 10 / 2
      lexer = Noir::JSLexer.new("10 / 2")
      tokens = lexer.tokenize
      tokens.map(&.type).should eq([:number, :operator, :number])

      # x / y
      lexer = Noir::JSLexer.new("x / y")
      tokens = lexer.tokenize
      tokens.map(&.type).should eq([:identifier, :operator, :identifier])
    end

    it "identifies regex in complex contexts" do
      cases = {
        "( /abc/ )"    => [:lparen, :regex, :rparen],
        "{ /abc/ }"    => [:lbrace, :regex, :rbrace],
        "[ /abc/ ]"    => [:lbracket, :regex, :rbracket],
        ", /abc/"      => [:comma, :regex],
        ": /abc/"      => [:colon, :regex],
        "= /abc/"      => [:assign, :regex],
        "case /abc/:"  => [:keyword, :regex, :colon],
        "typeof /abc/" => [:keyword, :regex],
      }

      cases.each do |code, expected_types|
        lexer = Noir::JSLexer.new(code)
        tokens = lexer.tokenize
        tokens.map(&.type).should eq(expected_types)
      end
    end

    it "identifies regex after operators the shared scanner accepts" do
      # The lexer used to accept only `( [ { , : ; =` plus a keyword list,
      # so `!`, the `>` of `=>`, `&&` and `||` all lexed the following `/`
      # as division.
      cases = {
        "=> /abc/"    => [:assign, :unknown, :regex],
        "! /abc/"     => [:unknown, :regex],
        "&& /abc/"    => [:unknown, :unknown, :regex],
        "|| /abc/"    => [:unknown, :unknown, :regex],
        "? /abc/"     => [:unknown, :regex],
        "return /a/g" => [:keyword, :regex],
      }

      cases.each do |code, expected_types|
        lexer = Noir::JSLexer.new(code)
        lexer.tokenize.map(&.type).should eq(expected_types)
      end
    end

    it "keeps a quote-carrying regex out of the string state" do
      # `(s) => /["']/.test(s)` — the unpaired quote inside the regex used
      # to open a string token that ran to end of file, so every route
      # below it disappeared.
      code = <<-JS
        const hasQuote = (s) => /["']/.test(s);
        app.get('/users', h);
        JS

      tokens = Noir::JSLexer.new(code).tokenize
      regex = tokens.find { |t| t.type == :regex }.should_not be_nil
      # Regex value is the pattern, then \x00, then the flags.
      regex.value.should eq("[\"']\x00")

      # The route after it still lexes as its own statement.
      tokens.select { |t| t.type == :string }.map(&.value).should eq(["/users"])
    end

    it "still treats a division that follows a value as an operator" do
      {
        "(a + b) / 2" => :rparen,
        "arr[0] / 2"  => :rbracket,
        "'a' / 2"     => :string,
        "x.y / 2"     => :identifier,
      }.each do |code, before_slash|
        tokens = Noir::JSLexer.new(code).tokenize
        slash_idx = tokens.index { |t| t.type == :operator && t.value == "/" }
        slash_idx = slash_idx.should_not be_nil
        tokens[slash_idx - 1].type.should eq(before_slash)
      end
    end

    it "keeps a template nested in a substitution as one token" do
      tokens = Noir::JSLexer.new("x(`a${b.map(i => `<li>${i}</li>`)}c`, 'z')").tokenize
      tokens.map(&.type).should eq([:identifier, :lparen, :template_literal, :comma, :string, :rparen])
      tokens[2].value.should eq("a${b.map(i => `<li>${i}</li>`)}c")
    end

    it "keeps a regex with a quote inside a substitution in the template token" do
      tokens = Noir::JSLexer.new("x(`a${ s.replace(/'/g, '') }b`, 'z')").tokenize
      tokens.map(&.type).should eq([:identifier, :lparen, :template_literal, :comma, :string, :rparen])
    end

    it "stays linear when regex scans keep failing on one long line" do
      src = "var q=" + "a=/[x" * 200_000 + "\n'z'"
      tokens = [] of Noir::JSToken
      elapsed = Time.measure { tokens = Noir::JSLexer.new(src).tokenize }
      elapsed.should be < 2.seconds
      tokens.last.value.should eq("z")
    end

    it "lexes '/' after a postfix `++` or a JSX `<` as division" do
      ["i++ / 2; 'z'", "<div>{n}</div>; 'z'"].each do |code|
        tokens = Noir::JSLexer.new(code).tokenize
        tokens.none? { |t| t.type == :regex }.should be_true
        tokens.last.type.should eq(:string)
        tokens.last.value.should eq("z")
      end
    end

    it "lexes a JSX apostrophe as prose and ends a stray string at the newline" do
      tokens = Noir::JSLexer.new("<p>We don't</p>\n'z'").tokenize
      tokens.last.type.should eq(:string)
      tokens.last.value.should eq("z")
      tokens = Noir::JSLexer.new("<p>'quoted</p>\n'z'").tokenize
      tokens.last.value.should eq("z")
      Noir::JSLexer.new("return'x'").tokenize.last.type.should eq(:string)
    end

    it "does not skip a JSX-text URL as a line comment" do
      tokens = Noir::JSLexer.new("(<p>See https://a.dev</p>)").tokenize
      tokens.last.type.should eq(:rparen)
      Noir::JSLexer.new("x // https://a.dev )").tokenize.map(&.type).should eq([:identifier])
    end
  end
end
