require "../../spec_helper"
require "../../../src/minilexers/csharp_lexer"

describe Noir::CSharpLexer do
  it "keeps the masked buffer aligned with the source length" do
    src = "var v = @\"a \"\"b\"\" }\"; var r = \"\"\"raw } \"\"\"; c = '}';"
    Noir::CSharpLexer.new(src).masked.size.should eq(src.size)
  end

  describe "string masking" do
    it "counts adjacent initializer and interpolation braces as separate closers" do
      src = %q(var s = $"{{item}} {new { Id = 1 }}"; after();)
      lexer = Noir::CSharpLexer.new(src)
      lexer.statement_end(0).should eq(src.index!(';') + 1)
      lexer.in_code?(src.index!("after")).should be_true
      visible = Noir::CSharpLexer.new(src, expose_interpolations: true).masked_source
      visible.should contain("new { Id = 1 }")
      visible.should_not contain("item")
    end

    it "keeps nested interpolators, verbatim quotes and comments in one outer span" do
      src = %q(var s = $"{Format($"{Pick("}")}", /* } */ @"""text""")}"; after();)
      lexer = Noir::CSharpLexer.new(src)
      lexer.spans.should eq([{:string, src.index!('$'), src.index!(';')}])
      lexer.masked_source.should end_with("; after();")
    end

    it "respects the dollar count and nested quote fences in raw interpolations" do
      src = %q(var s = $$"""{text} {{Format("""}""", value)}} end"""; after();)
      lexer = Noir::CSharpLexer.new(src)
      lexer.spans.should eq([{:string, src.index!('$'), src.index!(';')}])
      visible = Noir::CSharpLexer.new(src, expose_interpolations: true).masked_source
      visible.should contain("Format(")
      visible.should contain("value)")
      visible.should_not contain("text")
      visible.should_not contain('}')
    end

    it "keeps incomplete nested interpolations masked through the last character" do
      src = "var s = $\"{Format($\"{unfinished"
      lexer = Noir::CSharpLexer.new(src)
      lexer.spans.should eq([{:string, src.index!('$'), src.size}])
      lexer.masked_source.rstrip.should eq("var s =")
    end

    it "blanks a `}` and `(` inside a regular string" do
      src = "var j = T(\"a } b ( c\");"
      m = Noir::CSharpLexer.new(src).masked_lines[0]
      m.count('}').should eq(0)
      m.count('(').should eq(1) # only the real T( paren survives
      m.count(')').should eq(1)
    end

    it "handles verbatim strings (doubled quote escapes, backslash literal)" do
      src = "var p = @\"C:\\temp \"\"q\"\" }x\"; ok();"
      lex = Noir::CSharpLexer.new(src)
      lex.in_code?(src.index!("}x")).should be_false
      lex.in_code?(src.index!("ok")).should be_true
    end

    it "handles interpolated strings including a nested string in a hole" do
      src = "var s = $\"id={foo(\"}\")}-end\"; after();"
      lex = Noir::CSharpLexer.new(src)
      lex.in_code?(src.index!("foo")).should be_false  # inside the interpolation
      lex.in_code?(src.index!("after")).should be_true # the literal ended correctly
    end

    it "skips nested verbatim/raw strings inside an interpolation hole" do
      # The `}` inside the nested `@"…"` / `"""…"""` must not terminate the
      # outer interpolated string early.
      verbatim = "var s = $\"x{Path(@\"a\"\"}\"\"b\")}y\"; tail();"
      Noir::CSharpLexer.new(verbatim).in_code?(verbatim.index!("tail")).should be_true

      raw = "var s = $\"x{F(\"\"\"a}\"\" }\"\"\" )}y\"; done();"
      Noir::CSharpLexer.new(raw).in_code?(raw.index!("done")).should be_true
    end

    it "handles C# 11 raw string literals with a quote fence" do
      src = "var r = \"\"\" a } \" \"\" }\"\" b \"\"\"; tail();"
      lex = Noir::CSharpLexer.new(src)
      lex.in_code?(src.index!("tail")).should be_true
      lex.masked_lines[0].count('}').should eq(0)
    end

    it "blanks a char literal so a brace char is not counted" do
      Noir::CSharpLexer.new("c = '}'; d = '\\''; e();").masked_lines[0].count('}').should eq(0)
    end

    it "handles char literals inside an interpolation hole" do
      cases = [
        "var s = $\"{Chars['{']}\"; after();",
        "var s = $\"{Chars['}']}\"; after();",
        "var s = $\"{Chars['\"']}\"; after();",
        "var s = $\"{Chars['a']}\"; after();",
        "var s = $\"{Chars['\\'']}\"; after();",
        "var s = $\"{Chars['\\\\']}\"; after();",
        "var s = $\"{Chars['\\n']}\"; after();",
        "var s = $\"{Chars['\\0']}\"; after();",
        "var s = $\"{Chars['\\x41']}\"; after();",
        "var s = $\"{Chars['\\u0041']}\"; after();",
        "var s = $@\"{Chars['{']}\"; after();",
        "var s = @$\"{Chars['{']}\"; after();",
      ]
      cases.each do |src|
        lex = Noir::CSharpLexer.new(src)
        lex.in_code?(src.index!("after")).should be_true
        lex.masked_lines[0].count('{').should eq(0)
        lex.masked_lines[0].count('}').should eq(0)
      end
    end

    it "handles comments inside an interpolation hole" do
      src1 = "var s = $\"{\n// comment with { and } and \"\nfoo()\n}\"; after();"
      lex1 = Noir::CSharpLexer.new(src1)
      lex1.in_code?(src1.index!("after")).should be_true

      src2 = "var s = $\"{ /* comment { \" } */ foo() }\"; after();"
      lex2 = Noir::CSharpLexer.new(src2)
      lex2.in_code?(src2.index!("after")).should be_true
    end
  end

  describe "#matching_delimiter" do
    it "closes a method block past a `}` inside a string" do
      src = "{ var j = T(\"a } b\"); More(); }"
      lex = Noir::CSharpLexer.new(src)
      lex.matching_delimiter(src.index!('{')).should eq(src.size - 1)
    end

    it "closes a method block past a char literal inside an interpolated string" do
      src = "{ var tag = $\"{ Chars['{'] }\"; More(); }"
      lex = Noir::CSharpLexer.new(src)
      lex.matching_delimiter(src.index!('{')).should eq(src.size - 1)
    end

    it "does not let `/*/` self-close a block comment" do
      src = "/*/ Route(\"x\") */ ok();"
      lex = Noir::CSharpLexer.new(src)
      lex.in_code?(src.index!("Route")).should be_false
      lex.in_code?(src.index!("ok")).should be_true
    end
  end

  describe "#masked_lines" do
    it "preserves CRLF inside comments and multiline strings in both views" do
      src = "// 한\r\n/* block\r\nend */ var s = @\"line\r\nend\";\r\n"
      lexer = Noir::CSharpLexer.new(src)
      lexer.masked_lines.map(&.size).should eq(src.lines.map(&.size))
      lexer.code_lines.map(&.size).should eq(src.lines.map(&.size))
      lexer.masked_source.count('\r').should eq(4)
      lexer.code_source.count('\r').should eq(4)
      Noir::CSharpLexer.new("// x\rafter();").masked_source.should end_with("\rafter();")
    end

    it "matches String#lines element count and per-line length (incl. CRLF)" do
      {"a\nb\n", "x\r\ny()\r\n", "p => Q(\"x;y\");\nN();", "only"}.each do |src|
        raw = src.lines
        ml = Noir::CSharpLexer.new(src).masked_lines
        ml.size.should eq(raw.size)
        raw.each_with_index { |l, i| ml[i].size.should eq(l.size) }
      end
    end
  end

  describe "#statement_end" do
    it "ignores a `;` inside a string literal" do
      src = "var x = T(\"a;b\"); next();"
      lex = Noir::CSharpLexer.new(src)
      src[0...lex.statement_end(0)].should eq("var x = T(\"a;b\");")
    end
  end
end
