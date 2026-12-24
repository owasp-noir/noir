require "spec"
require "../../../src/utils/js_literal_scanner"

describe "JavaScript literal scanner boundaries" do
  it "rejects a regex that crosses any ECMAScript line terminator" do
    ["\n", "\r", "\r\n", "\u2028", "\u2029"].each do |ending|
      source = "/[x#{ending}]/; next()"
      Noir::JSLiteralScanner.regex_literal_end(source.chars, source.size, 0).should eq({3, false})
      Noir::JSLiteralScanner.regex_literal_end(source.to_slice, source.bytesize, 0).should eq({3, false})
      escaped = "/a\\#{ending}b/"
      Noir::JSLiteralScanner.regex_literal_end(escaped.chars, escaped.size, 0).should eq({3, false})
      Noir::JSLiteralScanner.regex_literal_end(escaped.to_slice, escaped.bytesize, 0).should eq({3, false})
    end
  end

  it "ends line comments before matching delimiters on the next JavaScript line" do
    ["\n", "\r", "\r\n", "\u2028", "\u2029"].each do |ending|
      source = "{// }#{ending} live() }"
      Noir::JSLiteralScanner.find_matching_brace(source, 0).should eq(source.size - 1)
      Noir::JSLiteralScanner.find_matching_brace_at_byte(source, 0).should eq(source.bytesize - 1)
      parens = "(// )#{ending} live())"
      result = Noir::JSLiteralScanner.extract_paren_content(parens, 1).should_not be_nil
      result.content.should eq("#{ending} live()")
      result.end_pos.should eq(parens.size - 1)
    end
  end

  it "ends substitution comments before the closing template delimiter" do
    ["\n", "\r", "\r\n", "\u2028", "\u2029"].each do |ending|
      source = "`x${1 // }#{ending} + 2}y`;next"
      Noir::JSLiteralScanner.template_literal_end(source.chars, source.size, 0).should eq(source.index!(';'))
      Noir::JSLiteralScanner.template_literal_end(source.to_slice, source.bytesize, 0).should eq(source.byte_index(';').not_nil!)
    end
  end

  it "does not expose a final delimiter inside an unterminated block comment" do
    ["{/* }", "{/* 文 }", "(/* )"].each do |source|
      if source.starts_with?('{')
        Noir::JSLiteralScanner.find_matching_brace(source, 0).should be_nil
        Noir::JSLiteralScanner.find_matching_brace_at_byte(source, 0).should be_nil
      else
        Noir::JSLiteralScanner.find_matching_paren(source, 0).should be_nil
      end
      Noir::JSLiteralScanner.blank_literals(source).strip.should eq(source[0].to_s)
    end
  end

  it "rejects absent, mismatched and out-of-range opening delimiters" do
    Noir::JSLiteralScanner.find_matching_brace("x}", 0).should be_nil
    Noir::JSLiteralScanner.find_matching_paren("x)", 0).should be_nil
    Noir::JSLiteralScanner.find_matching_bracket("x]", 0).should be_nil
    [-1, 2, 100].each do |offset|
      Noir::JSLiteralScanner.find_matching_brace("{}", offset).should be_nil
      Noir::JSLiteralScanner.find_matching_brace_at_byte("{}", offset).should be_nil
      Noir::JSLiteralScanner.extract_paren_content("()", offset).should be_nil
    end
  end
end
