require "spec"
require "../../../src/utils/js_literal_scanner"

private def check_js_arguments(source : String, expected : String)
  input = "前(" + source + ")tail"
  scanner = Noir::JSLiteralScanner
  chars = scanner.extract_paren_content(input, 2).should_not be_nil
  bytes = scanner.extract_paren_content_at_byte(input, "前(".bytesize).should_not be_nil
  chars.content.should eq(expected)
  bytes.content.should eq(expected)
  chars.end_pos.should eq(input.size - 5)
  bytes.end_pos.should eq(input.bytesize - 5)
  scanner.find_matching_paren(input, 1).should eq(chars.end_pos)
  scanner.find_matching_paren_at_byte(input, "前".bytesize).should eq(bytes.end_pos)
end

describe "JavaScript scanner context" do
  it "keeps a regex containing a closing paren in the first argument" do
    check_js_arguments("/[)]/gi, router", "/[)]/gi, router")
  end

  it "keeps a regex after leading comments in an argument list" do
    check_js_arguments(" /* ) */ // )\n /[)]/, fn", "  \n /[)]/, fn")
  end

  it "skips comments between a keyword and its regex operand" do
    check_js_arguments("() => { return/*x*//*y*/ /[)]/v }, next", "() => { return /[)]/v }, next")
  end

  it "keeps division after a comment following an identifier" do
    check_js_arguments("value /*x*/ / divisor, next", "value  / divisor, next")
  end

  it "treats keyword property names as values before division" do
    check_js_arguments("obj.return / divisor, () => 1", "obj.return / divisor, () => 1")
    source = "f(obj.return / divisor) / scale"
    Noir::JSLiteralScanner.find_matching_paren(source, 1).should eq(source.index!(')'))
  end

  it "does not expose literal text in a regex separated from its operator by a comment" do
    source = "const re = /* note */ /[)]fake.call()/g; live()"
    visible = Noir::JSLiteralScanner.blank_literals(source)
    visible.should_not contain("fake.call")
    visible.should contain("live()")
  end

  it "keeps the slash context across a Unicode line separator" do
    ["\u2028", "\u2029"].each do |separator|
      arg = "x = #{separator}/[)]/, next"
      check_js_arguments(arg, arg)
    end
  end

  it "recovers at an unescaped carriage return in an unfinished string" do
    check_js_arguments("'cut\rnext", "'cut\rnext")
    Noir::JSLiteralScanner.blank_literals("'cut\rlive()").should contain("live()")
  end

  it "retains a CRLF continuation inside a quoted substitution" do
    src = "`x${'a\\\r\nb}c'}z`; next()"
    Noir::JSLiteralScanner.template_literal_end(src.to_slice, src.bytesize, 0).should eq(src.index!(';'))
  end

  it "preserves byte offsets, newlines and only executable template code" do
    src = "`文 ${ /* hidden() */ /[}]/.test(name) ? `x${live()}` : 'fake()' }\r\n`"
    visible = Noir::JSLiteralScanner.blank_literals(src, preserve_template_expressions: true)
    visible.bytesize.should eq(src.bytesize)
    visible.byte_index("live()").should eq(src.byte_index("live()"))
    visible.should contain(".test(name)")
    visible.should_not contain("hidden()")
    visible.should_not contain("fake()")
    visible.should contain("\r\n")
  end

  it "hides a hashbang without hiding the next statement" do
    visible = Noir::JSLiteralScanner.blank_literals("#!/usr/bin/env node fake()\nlive()")
    visible.strip.should eq("live()")
  end

  it "keeps escaped interpolation and incomplete expressions opaque" do
    src = "`\\${hidden()} ${live()} ${unfinished()"
    visible = Noir::JSLiteralScanner.blank_literals(src, preserve_template_expressions: true)
    visible.should_not contain("hidden()")
    visible.should contain("live()")
    visible.should_not contain("unfinished()")
  end
end

describe "JavaScript scanner mask invariants" do
  it "keeps a line separator after a comment from hiding the next regex or string" do
    ["\u2028", "\u2029"].each do |separator|
      check_js_arguments("// note#{separator}/[)]/, fn", "#{separator}/[)]/, fn")
      check_js_arguments("// note#{separator}')', fn", "#{separator}')', fn")
      code = "/*文#{separator} */ live()"
      Noir::JSLiteralScanner.blank_literals(code).should contain(separator)
      Noir::JSLiteralScanner.blank_comments(code).should eq("   #{separator}    live()")
    end
  end

  it "preserves character offsets across non-ASCII comments and byte offsets in masks" do
    code = "前; /* 🎈한\r\n */ fn('http://ok'); // 文"
    comments = Noir::JSLiteralScanner.blank_comments(code)
    comments.size.should eq(code.size)
    comments.index("fn").should eq(code.index("fn"))
    comments.should contain("fn('http://ok')")
    comments.should contain("\r\n")
    comments.should_not contain("🎈")
    masked = Noir::JSLiteralScanner.blank_literals(code)
    masked.byte_index("fn").should eq(code.byte_index("fn"))
    masked.bytesize.should eq(code.bytesize)
  end

  it "keeps deep nesting off the call stack and masks each template layer" do
    source = "`hidden${" * 6000 + "actual()" + "}`" * 6000
    visible = Noir::JSLiteralScanner.blank_literals(source, preserve_template_expressions: true)
    visible.strip.should eq("actual()")
    visible.bytesize.should eq(source.bytesize)
  end

  it "keeps the comment-free source when comment markers appear only in literals" do
    code = "const url = 'https://example.test'; const pattern = /[//]/"
    Noir::JSLiteralScanner.blank_comments(code).should be(code)
  end
end
