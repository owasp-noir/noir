require "../../spec_helper"
require "../../../src/miniparsers/clojure_scanner"

# `skip_char_literal` returns the offset of the literal's last byte, so the
# whole token it consumed is `source[0..result]`.
private def read_char_literal(source : String) : String
  last = Noir::ClojureScanner.skip_char_literal(source, 0, source.bytesize)
  source.byte_slice(0, last + 1)
end

describe Noir::ClojureScanner do
  describe "source masks" do
    it "masks comments while retaining strings and line offsets" do
      source = "(GET \"/live\") \\; ; GET \"/comment\"\n(GET \"/next\")"
      masked = Noir::ClojureScanner.mask_comments(source)
      masked.bytesize.should eq(source.bytesize)
      masked.lines.size.should eq(source.lines.size)
      masked.should contain("\"/live\"")
      masked.should contain("\\;")
      masked.should_not contain("/comment")
      masked.should contain("(GET \"/next\")")
    end

    it "masks strings and character literals without changing offsets" do
      source = "(GET \"/literal\") \\; ; comment\n(GET \"/live\")"
      masked = Noir::ClojureScanner.mask_code(source)
      masked.bytesize.should eq(source.bytesize)
      masked.lines.size.should eq(source.lines.size)
      masked.should_not contain("/literal")
      masked.should_not contain("/live")
      masked.should_not contain("comment")
      masked.count('\n').should eq(source.count('\n'))
    end

    it "builds both analyzer views in one pass with matching offsets" do
      source = "; comment\n(def route \"/path\") \\;"
      comments, code = Noir::ClojureScanner.mask_views(source)
      comments.should eq(Noir::ClojureScanner.mask_comments(source))
      code.should eq(Noir::ClojureScanner.mask_code(source))
      comments.bytesize.should eq(source.bytesize)
      code.bytesize.should eq(source.bytesize)
    end
  end

  describe "LineIndex" do
    it "counts lines at byte offsets and starts relative body offsets correctly" do
      source = "first\nsecond\nthird"
      index = Noir::ClojureScanner::LineIndex.new(source)
      index.line(0).should eq(1)
      index.line(5).should eq(1)
      index.line(6).should eq(2)
      index.line(source.bytesize - 1).should eq(3)
      index.line(0, 8).should eq(8)
      Noir::ClojureScanner.line_number_for(source, 6, line_index: index).should eq(2)
    end

    it "uses byte offsets for UTF-8 content" do
      source = "한글\nroute"
      index = Noir::ClojureScanner::LineIndex.new(source)
      index.line(7).should eq(2)
    end
  end

  describe "base_symbol" do
    it "removes the namespace without splitting into an intermediate array" do
      Noir::ClojureScanner.base_symbol("GET").should eq("GET")
      Noir::ClojureScanner.base_symbol("compojure.core/GET").should eq("GET")
      Noir::ClojureScanner.base_symbol("some.ns/handler/name").should eq("name")
    end
  end

  describe "extract_path_param_names" do
    it "scans Clojure route params without regex matching" do
      Noir::ClojureScanner.extract_path_param_names("/users/:id/:item-id/:id").should eq(["id", "item-id", "id"])
      Noir::ClojureScanner.extract_path_param_names("/id/:1x/:_ok/::double").should eq(["_ok", "double"])
    end
  end

  describe "skip_char_literal" do
    it "reads a single-character literal, reader-significant characters included" do
      read_char_literal("\\a rest").should eq("\\a")
      read_char_literal("\\\" rest").should eq("\\\"")
      read_char_literal("\\( rest").should eq("\\(")
      read_char_literal("\\) rest").should eq("\\)")
      read_char_literal("\\; rest").should eq("\\;")
    end

    it "ends a backslash literal at the backslash instead of escaping what follows" do
      # In a character literal `\\` *is* the backslash character; unlike a
      # string escape it does not swallow the character after it.
      read_char_literal("\\\\ rest").should eq("\\\\")
      read_char_literal("\\\\\"").should eq("\\\\")
    end

    it "reads the whole named literal, not just two characters" do
      # `\newline` must not leave `ewline` behind to be read as a symbol.
      read_char_literal("\\newline)").should eq("\\newline")
      read_char_literal("\\space]").should eq("\\space")
      read_char_literal("\\tab ").should eq("\\tab")
      read_char_literal("\\formfeed ").should eq("\\formfeed")
      read_char_literal("\\backspace ").should eq("\\backspace")
      read_char_literal("\\return ").should eq("\\return")
    end

    it "reads unicode and octal literals whole" do
      read_char_literal("\\u00e9 ").should eq("\\u00e9")
      read_char_literal("\\o101)").should eq("\\o101")
    end

    it "stops at the range limit without running past it" do
      Noir::ClojureScanner.skip_char_literal("\\", 0, 1).should eq(0)
      # `\newline` clipped to `\new` by the caller's limit.
      Noir::ClojureScanner.skip_char_literal("\\newline", 0, 4).should eq(3)
    end
  end

  describe "find_matching_delimiter" do
    it "does not count a `\\(` character literal as an open paren" do
      source = "(let [open \\(] open)"
      Noir::ClojureScanner.find_matching_delimiter(source, 0, '(', ')', source.bytesize)
        .should eq(source.bytesize - 1)
    end

    it "does not let a quote character literal open a string" do
      source = "(let [q \\\"] (str q \"x\"))"
      Noir::ClojureScanner.find_matching_delimiter(source, 0, '(', ')', source.bytesize)
        .should eq(source.bytesize - 1)
    end

    it "does not let a `\\;` character literal start a comment" do
      source = "(let [semi \\;] semi)"
      Noir::ClojureScanner.find_matching_delimiter(source, 0, '(', ')', source.bytesize)
        .should eq(source.bytesize - 1)
    end

    it "still treats a real `;` comment and a real string as opaque" do
      source = "(do ; )\n  \"( ; \")"
      Noir::ClojureScanner.find_matching_delimiter(source, 0, '(', ')', source.bytesize)
        .should eq(source.bytesize - 1)
    end
  end

  describe "first_string_literal" do
    it "skips quote character literals before looking for a route string" do
      source = "\\\" \"/live\""
      Noir::ClojureScanner.first_string_literal(source, 0, source.bytesize)[0].should eq("/live")
    end

    it "does not treat a quote character literal as a string literal" do
      source = "\\\""
      Noir::ClojureScanner.first_string_literal(source, 0, source.bytesize)[0].should be_nil
    end
  end

  describe "decode_string_literal" do
    it "decodes the supported Clojure string escapes" do
      Noir::ClojureScanner.decode_string_literal(%q("line\n\t\r\b\f"))
        .should eq("line\n\t\r\b\f")
      Noir::ClojureScanner.decode_string_literal(%q("slash\\quote\"end"))
        .should eq("slash\\quote\"end")
    end

    it "decodes unicode and octal escapes, including surrogate pairs" do
      Noir::ClojureScanner.decode_string_literal(%q("/api/\u002fitem")).should eq("/api//item")
      Noir::ClojureScanner.decode_string_literal(%q("\141\377")).should eq("a\u00FF")
      Noir::ClojureScanner.decode_string_literal(%q("\uD83D\uDE80")).should eq("🚀")
    end

    it "does not reinterpret escaped backslashes or unknown escapes" do
      Noir::ClojureScanner.decode_string_literal(%q("\\u002f \q")).should eq("\\u002f \\q")
    end
  end

  describe "skip_ws_and_comments" do
    it "skips `#_` discarded forms, stacked ones included" do
      source = %q(#_(GET "/x") #_ #_ [a] "s" #_#?(:clj y) #_sym live)
      i = Noir::ClojureScanner.skip_ws_and_comments(source, 0, source.bytesize)
      source.byte_slice(i, source.bytesize - i).should eq("live")
    end

    it "does not recurse on a long run of `#_`" do
      source = "#_" * 100_000 + " x" * 100_000 + " live"
      i = Noir::ClojureScanner.skip_ws_and_comments(source, 0, source.bytesize)
      source.byte_slice(i, source.bytesize - i).should eq("live")
    end

    it "steps a walker over only the `#` of other dispatch forms" do
      source = %q(#{"/a"})
      Noir::ClojureScanner.skip_hash(source, 0, source.bytesize).should eq(1)
    end
  end
end
