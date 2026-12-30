require "spec"
require "../../../src/minilexers/scala_lexer"

describe Noir::ScalaLexer do
  describe "masked and code views" do
    it "blanks strings and nested comments while preserving length and newlines" do
      source = <<-SCALA
        // phantom("line")
        /* outer /* phantom("nested") */ still a comment */
        val doc = """
          path("phantom") { get { complete("x") } }
        """
        val c = 'x'
        path("real") { get { complete("y") } }
        SCALA

      lexer = Noir::ScalaLexer.new(source)
      masked = lexer.masked.join
      code = lexer.code.join

      masked.size.should eq(source.size)
      masked.count('\n').should eq(source.count('\n'))
      masked.should_not contain("phantom")
      masked.should_not contain("real")
      code.should_not contain("phantom")
      code.should contain("path(\"real\")")
      lexer.in_code?(source.index!("phantom")).should be_false
      lexer.in_code?(source.index!("path(\"real\")")).should be_true
    end

    it "keeps masked and code line counts aligned with the source" do
      source = "val a = 1\n/* comment\n * continued */\nval b = \"text\"\n"
      lexer = Noir::ScalaLexer.new(source)

      lexer.masked_lines.size.should eq(source.lines.size)
      lexer.code_lines.size.should eq(source.lines.size)
      lexer.masked_lines[1].should_not contain("comment")
      lexer.code_lines[3].should contain("val b")
    end

    it "keeps regular strings in the code view but blanks them structurally" do
      src = "path(\"users\")"
      lex = Noir::ScalaLexer.new(src)
      lex.code_lines[0].should eq("path(\"users\")") # routes are string args
      lex.masked_lines[0].should eq("path(       )") # blanked for brace matching
    end

    it "blanks a char literal structurally but preserves it in code view and leaves a `'symbol` as code" do
      lex = Noir::ScalaLexer.new("val c = '}'; val s = 'sym")
      lex.masked_lines[0].count('}').should eq(0) # char literal masked
      lex.code_lines[0].should contain("val c = '}'")
      lex.in_code?("val c = '}'; val s = 'sym".index!("sym")).should be_true
    end
  end

  describe "Scala token boundaries" do
    it "preserves CRLF offsets inside comments, literals and interpolation holes" do
      src = "// note\r\n/* 한글\r\n */ val a = \"\"\"abc\r\nxyz\"\"\"\r\nval b = s\"${ // }\r\n  n }\""
      lexer = Noir::ScalaLexer.new(src)
      {lexer.masked, lexer.code}.each do |view|
        view.size.should eq(src.size)
        src.chars.each_with_index do |ch, i|
          view[i].should eq(ch) if ch.in?('\r', '\n')
        end
      end
      lexer.masked_lines.map(&.size).should eq(src.lines.map(&.size))
      lexer.code_lines.map(&.size).should eq(src.lines.map(&.size))
    end

    it "consumes a full closing quote run even in a nested triple string" do
      {3, 4, 5}.each do |count|
        literal = "\"\"\"text" + "\"" * count
        {literal, "s\"${value(#{literal})} tail\""}.each do |expr|
          src = "wrap(#{expr}); after()"
          lexer = Noir::ScalaLexer.new(src)
          lexer.skip_ranges.should eq([src.index!('"')..src.index!(';') - 2])
          lexer.matching_delimiter(src.index!('(')).should eq(src.index!(';') - 1)
          lexer.code_lines.first.should end_with("); after()")
          lexer.masked_lines.first.should end_with("); after()")
        end
      end
    end

    it "keeps quotes, comment markers and delimiters inside backticked names" do
      {"`x//y`", "`/*`", "`a\"b`", "`}`", "`a(;[`", "`'c'`"}.each do |name|
        src = "wrap(#{name}(arg)); after()"
        lexer = Noir::ScalaLexer.new(src)
        lexer.code.join.should eq(src)
        lexer.spans.should be_empty
        lexer.statement_end(0).should eq(src.index!("; after") + 1)
        lexer.matching_delimiter(src.index!('(')).should eq(src.index!("; after") - 1)
      end
    end

    it "recognizes Unicode character escapes without consuming symbols or partial escapes" do
      {"'\\u007D'", "'\\uu00e9'", "'π'", "'\\''"}.each do |literal|
        lexer = Noir::ScalaLexer.new("#{literal} + 'name")
        lexer.skip_ranges.should eq([0..literal.size - 1])
        lexer.code.join.should eq("#{literal} + 'name")
      end
      {"'\\u12'", "'\\u0xyz'", "'sym"}.each do |text|
        Noir::ScalaLexer.new(text).spans.should be_empty
      end
    end

    it "handles nested interpolation and backticks with the same rules as outer code" do
      src = "s\"${s\"${`}`(n)}\"} tail\""
      lexer = Noir::ScalaLexer.new(src)
      lexer.skip_ranges.should eq([1..src.size - 1])
      lexer.masked.join.strip.should eq("{   {` `(n)} }")
      lexer.code.join.should eq(src)
    end

    it "does not recover on declarations in nested comments and triple strings" do
      src = "s\"${ /* outer /* inner */\nval fake = 1\n*/ format(\"\"\"a\n}\nclass X\n\"\"\") } tail\""
      lexer = Noir::ScalaLexer.new(src)
      lexer.skip_ranges.should eq([1..src.size - 1])
      lexer.masked.join.should contain("format(")
      lexer.code.join.should_not contain("fake")
      lexer.code.join.should_not contain("class X")
    end

    it "accepts a standalone closing brace before another triple string line" do
      src = "s\"\"\"start ${\n  f(n)\n}\ntail\"\"\" + done()"
      lexer = Noir::ScalaLexer.new(src)
      lexer.skip_ranges.should eq([1..src.index!(" + done") - 1])
      lexer.masked.join.should contain("{\n  f(n)\n}\n")
      lexer.code_lines.last.should eq("        + done()")
    end

    it "closes multiline holes at column zero after blank lines" do
      src = "s\"${value +\n" + "\n" * 1000 + "  next()\n} tail\" + done()"
      lexer = Noir::ScalaLexer.new(src)
      lexer.skip_ranges.should eq([1..src.index!(" + done") - 1])
      lexer.masked.join.should end_with("}       + done()")
      lexer.masked_lines.size.should eq(src.lines.size)
    end
  end

  describe "matching_delimiter" do
    it "matches nested parentheses, brackets, and braces" do
      source = "call([item({value})])"
      lexer = Noir::ScalaLexer.new(source)

      lexer.matching_delimiter(source.index!('(')).should eq(source.rindex!(')'))
      lexer.matching_delimiter(source.index!('[')).should eq(source.rindex!(']'))
      lexer.matching_delimiter(source.index!('{')).should eq(source.index!('}'))
    end

    it "ignores delimiters inside strings and comments" do
      source = "val text = \"{ not code }\" /* ( not code ) */ { real }"
      lexer = Noir::ScalaLexer.new(source)
      open_pos = source.rindex!('{')
      close_pos = source.rindex!('}')

      lexer.matching_delimiter(open_pos).should eq(close_pos)
      lexer.matching_delimiter(source.index!('{')).should be_nil
      lexer.matching_delimiter(source.index!('(')).should be_nil
      lexer.matching_delimiter(0).should be_nil
    end

    it "returns nil for an unbalanced delimiter" do
      lexer = Noir::ScalaLexer.new("call(value")

      lexer.matching_delimiter(lexer.masked.index!('(')).should be_nil
    end
  end

  describe "statement_end" do
    it "stops at a top-level semicolon" do
      source = "call(a; b); next"
      lexer = Noir::ScalaLexer.new(source)
      first = source.index!(';')
      second = source.index!(';', first + 1)

      lexer.statement_end(0).should eq(second + 1)
    end

    it "ignores semicolons nested in brackets and returns the source size when absent" do
      source = "call([a; b])"
      lexer = Noir::ScalaLexer.new(source)

      lexer.statement_end(0).should eq(source.size)
    end
  end

  describe "masked_lines / code_lines" do
    it "match String#lines element count and per-line length (incl. CRLF)" do
      {"a\nb\n", "x\r\ny\r\n", "p(\"q\")\nr()", "only"}.each do |src|
        raw = src.lines
        lex = Noir::ScalaLexer.new(src)
        lex.masked_lines.size.should eq(raw.size)
        lex.code_lines.size.should eq(raw.size)
        raw.each_with_index do |l, i|
          lex.masked_lines[i].size.should eq(l.size)
          lex.code_lines[i].size.should eq(l.size)
        end
      end
    end
  end

  describe "interpolation escapes" do
    it "keeps dollar-escaped quotes and comment markers inside one string" do
      {"s", "f", "raw", "custom"}.each do |prefix|
        src = "wrap(#{prefix}\"a $\"/* } ( //$\" b\"); after()"
        lexer = Noir::ScalaLexer.new(src)
        lexer.skip_ranges.should eq([src.index!('"')..src.index!("); after") - 1])
        lexer.matching_delimiter(src.index!('(')).should eq(src.index!("); after"))
        lexer.code.join.should eq(src)
        lexer.masked.join.should end_with("); after()")
      end
    end

    it "preserves nested holes between escaped quotes" do
      src = %(s"${s"$"${label(n)}$""} end")
      lexer = Noir::ScalaLexer.new(src)
      lexer.skip_ranges.should eq([1..src.size - 1])
      lexer.masked.join.should contain("{label(n)}")
      lexer.masked.count('{').should eq(2)
      lexer.masked.count('}').should eq(2)
    end

    it "allows a plain dollar or an escaped pair just before the closing quote" do
      {"\"$\"", "s\"$$\"", "s\"$$$$\"", "s\"$$$\"name$\"\""}.each do |expr|
        lexer = Noir::ScalaLexer.new("#{expr} + next()")
        lexer.skip_ranges.should eq([expr.index!('"')..expr.size - 1])
        lexer.masked.join.strip.should eq("+ next()")
      end
    end

    it "recognizes interpolation after a backslash in raw paths" do
      src = %(raw"C:\\${folder("docs")}\\$${literal}")
      lexer = Noir::ScalaLexer.new(src)
      lexer.code.join.should eq(src)
      lexer.skip_ranges.should eq([3..src.size - 1])
      lexer.masked.join.strip.should eq("{folder(      )}")
    end
  end

  describe "source line boundaries" do
    it "resumes scanning after standalone CR in a comment or an incomplete string" do
      {"// comment", "\"missing quote", "\"trailing\\\\"}.each do |text|
        src = "#{text}\rnext(42)"
        lexer = Noir::ScalaLexer.new(src)
        lexer.masked.join.should end_with("\rnext(42)")
        lexer.code.join.should end_with("\rnext(42)")
        lexer.in_code?(src.index!("next")).should be_true
      end
    end

    it "ends interpolation comments on CR, LF and CRLF" do
      {"\r", "\n", "\r\n"}.each do |newline|
        src = "s\"${ // }#{newline} value() }\""
        lexer = Noir::ScalaLexer.new(src)
        lexer.masked.join.should contain("#{newline} value() }")
        lexer.skip_ranges.should eq([1..src.size - 1])
      end
    end

    it "renders both views like String#lines regardless of which one is requested first" do
      {"", "\n", "\n\n", "\r\n\r\n", "\r\r\n", "a\r", "x\0y\nz",
       "a\nval 값 = \"🚀한글\" // π\r\n\n", "一\n" + "😀" * 1024, "/* 가 */\nabc"}.each do |src|
        lexer = Noir::ScalaLexer.new(src)
        lexer.masked_lines.should eq(lexer.masked.join.lines)
        lexer.code_lines.should eq(lexer.code.join.lines)

        other = Noir::ScalaLexer.new(src)
        other.code_lines.should eq(lexer.code_lines)
        other.masked_lines.should eq(lexer.masked_lines)
      end
    end
  end

  describe "string interpolation holes" do
    # There was no interpolation state at all: the first `"` inside `${…}`
    # closed the literal, so the hole's expression was lexed as code and the
    # next `"` re-opened a string. Nothing observable broke today (the Scala
    # analyzers key on braces, and in the simple case both stray parens
    # happened to land inside one of the two string spans), but the depth is
    # skewed the moment a paren falls on the wrong side of the split — so
    # these assert the lexer's own output rather than any endpoint count.
    it "keeps an interpolated string with a quoted hole as ONE string span" do
      src = "val x = s\"a ${cfg(\"k\")} b\""
      lex = Noir::ScalaLexer.new(src)

      lex.skip_ranges.should eq([src.index!('"')..src.size - 1])
      # `k` used to leak out of the string and be lexed as code.
      lex.in_code?(src.index!('k')).should be_false
    end

    it "keeps parenthesis depth balanced around an interpolated hole" do
      src = "foo(s\"${f(\"(\")}\")"
      lex = Noir::ScalaLexer.new(src)

      masked = lex.masked.join
      masked.count('(').should eq(2)
      masked.count(')').should eq(2)
      lex.matching_delimiter(src.index!('(')).should eq(src.rindex!(')'))
    end

    it "does not treat `${` inside a plain (non-interpolated) string as a hole" do
      src = "val x = \"${cfg(\"k\")}\""
      lex = Noir::ScalaLexer.new(src)

      # No interpolator prefix, so `"${cfg("` really is the whole literal and
      # `k` really is code — same as before, and as Scala reads it.
      lex.in_code?(src.index!('k')).should be_true
    end

    it "treats `$$` as an escaped dollar rather than the start of a hole" do
      src = "val x = s\"$${literal} tail\""
      lex = Noir::ScalaLexer.new(src)

      lex.skip_ranges.size.should eq(1)
      lex.masked.should_not contain('{')
    end

    it "tracks holes in a triple-quoted interpolated string too" do
      src = "val x = s\"\"\"a ${f(\"\"\"b\"\"\")} c\"\"\"\npath(\"real\")"
      lex = Noir::ScalaLexer.new(src)

      lex.code_lines[0].includes?("b").should be_false # inside the triple quote
      lex.code_lines[0].should contain("f(")           # code inside hole kept
      lex.code_lines[1].should eq("path(\"real\")")
      lex.masked.join.count('(').should eq(2) # f( and path(
      lex.masked.join.count(')').should eq(2)
    end

    it "leaves the short `$ident` form as plain string content" do
      src = "val u = s\"/api/$version/users\""
      lex = Noir::ScalaLexer.new(src)

      lex.code_lines[0].should eq("val u = s\"/api/$version/users\"")
      lex.skip_ranges.should eq([src.index!('"')..src.size - 1])
    end

    it "handles comments containing braces inside interpolation holes" do
      src = %(val s = s"a ${ /* } */ 1 + 2 } b" + "c")
      lex = Noir::ScalaLexer.new(src)

      lex.skip_ranges.should eq([src.index!('"')..src.index!(" b\"") + 2, src.rindex!("\"c\"")..src.size - 1])
      lex.masked.join.count('+').should eq(2)

      line_comment_src = %(val s = s"a ${ // }\n 1 } b" + "c")
      lex2 = Noir::ScalaLexer.new(line_comment_src)
      lex2.skip_ranges.should eq([line_comment_src.index!('"')..line_comment_src.index!(" b\"") + 2, line_comment_src.rindex!("\"c\"")..line_comment_src.size - 1])
    end

    it "handles char literals containing braces inside interpolation holes" do
      src = %(val s = s"a ${ '{' } b" + "c")
      lex = Noir::ScalaLexer.new(src)

      lex.skip_ranges.should eq([src.index!('"')..src.index!(" b\"") + 2, src.rindex!("\"c\"")..src.size - 1])
      lex.masked.join.count('+').should eq(1)

      src2 = %(val s = s"a ${ '}' } b" + "c")
      lex2 = Noir::ScalaLexer.new(src2)
      lex2.skip_ranges.should eq([src2.index!('"')..src2.index!(" b\"") + 2, src2.rindex!("\"c\"")..src2.size - 1])
    end

    it "handles nested string interpolators inside interpolation holes" do
      src = %(val s = s"outer ${ s"inner ${1 + 1}" } outer" + "c")
      lex = Noir::ScalaLexer.new(src)

      lex.skip_ranges.should eq([src.index!('"')..src.index!(" outer\"") + 6, src.rindex!("\"c\"")..src.size - 1])
      lex.masked.join.count('+').should eq(2)
    end

    it "handles f and raw interpolators with holes" do
      src = %(val a = f"val ${1.0}%.2f"; val b = raw"raw ${foo}")
      lex = Noir::ScalaLexer.new(src)

      lex.skip_ranges.size.should eq(2)
      lex.code_lines[0].should contain("1.0")
      lex.code_lines[0].should contain("foo")
    end

    it "keeps code visible inside interpolation holes while keeping braces balanced" do
      src = <<-SCALA
        val content = s"${avatar(u)} <b>@${StringUtil.escapeHtml(
          StringUtil.cutTail(name, 10))}</b>"
        val single = s"v ${svc.lookup(x)}"
        SCALA

      lex = Noir::ScalaLexer.new(src)
      lex.masked_lines[0].should contain("{avatar(u)}")
      lex.masked_lines[0].should contain("StringUtil.escapeHtml(")
      lex.masked_lines[1].should contain("StringUtil.cutTail(name, 10))}")
      lex.masked_lines[2].should contain("{svc.lookup(x)}")
      lex.code_lines[0].should contain("s\"${avatar(u)} <b>@${StringUtil.escapeHtml(")
      lex.code_lines[2].should contain("s\"v ${svc.lookup(x)}\"")

      # Net brace delta across the lines is 0
      brace_delta = lex.masked.count('{') - lex.masked.count('}')
      brace_delta.should eq(0)
    end

    it "bails out of an unclosed hole when reaching column 0 declarations or braces" do
      src = <<-SCALA
        class MyServlet extends ScalatraServlet {
          val bad = s"oops ${ foo(
        def route1 = get("/recovered1") { "ok" }
          val bad2 = s"oops2 ${ bar(

        def route2 = get("/recovered2") { "ok" }
          val bad3 = s"oops3 ${ baz(
        }
        SCALA

      lex = Noir::ScalaLexer.new(src)
      lex.code_lines[2].should contain("def route1 = get(\"/recovered1\")")
      lex.code_lines[5].should contain("def route2 = get(\"/recovered2\")")
      lex.masked_lines[2].should contain("def route1 = get")
      lex.masked_lines[5].should contain("def route2 = get")
      lex.masked_lines[7].strip.should eq("}")

      # The unclosed delimiters inside the bad lines are cleaned from structural view
      lex.masked_lines[1].should_not contain('{')
      lex.masked_lines[1].should_not contain('(')
      lex.masked_lines[3].should_not contain('{')
      lex.masked_lines[3].should_not contain('(')
      lex.masked_lines[6].should_not contain('{')
      lex.masked_lines[6].should_not contain('(')
    end
  end
end
