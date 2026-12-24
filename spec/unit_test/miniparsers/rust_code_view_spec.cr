require "spec"
require "../../../src/miniparsers/rust_code_view"

describe Noir::RustCodeView do
  it "preserves character offsets and line endings around Unicode literals" do
    source = "// 한글\r\nlet café = \"🦀\";\nfn route() {}"
    code = Noir::RustCodeView.mask_comments_and_strings(source)
    code.size.should eq(source.size)
    code.index("fn route").should eq(source.index("fn route"))
    code.count('\n').should eq(source.count('\n'))
    code.count('\r').should eq(source.count('\r'))
    code.should contain("café")
  end

  it "masks nested block comments and raw strings with embedded quotes" do
    source = %q(/* outer /* " */ tail */ r##"before "# // after"## fn live() {})
    code = Noir::RustCodeView.mask_comments_and_strings(source)
    code.strip.should eq("fn live() {}")
    code.size.should eq(source.size)
  end

  it "handles a truncated string ending in a backslash without raising" do
    source = "fn live() {} \"unfinished\\"
    code = Noir::RustCodeView.mask_comments_and_strings(source)
    code.size.should eq(source.size)
    code.strip.should eq("fn live() {}")
  end

  it "keeps lifetimes and labels visible beside character literals" do
    source = %q(fn live<'a>(s: &'a str) { 'outer: loop { let c = '"'; break 'outer; } })
    code = Noir::RustCodeView.mask_comments_and_strings(source)
    code.should contain("live<'a>")
    code.should contain("&'a str")
    code.should contain("break 'outer")
    code.should contain("}")
    code.size.should eq(source.size)
  end

  it "preserves byte offsets for tree-sitter while masking Unicode chars" do
    source = %q(let c = '🦀'; let quote = '"'; let raw = br##" } "# "##; fn live() {})
    code = Noir::RustCodeView.byte_view(source)
    code.bytesize.should eq(source.bytesize)
    code.byte_index("fn live").should eq(source.byte_index("fn live"))
    code.count('{').should eq(1)
    code.count('}').should eq(1)
    code.should_not contain("🦀")
  end

  it "masks escaped, Unicode and byte character literals" do
    source = %q(let a = '\u{7b}'; let b = b'\x7d'; let c = '\''; fn live() {})
    code = Noir::RustCodeView.byte_view(source)
    code.count('{').should eq(1)
    code.count('}').should eq(1)
    code.should_not contain("'")
    code.bytesize.should eq(source.bytesize)
  end

  it "masks C strings and raw C strings including their prefixes" do
    code = Noir::RustCodeView.byte_view(%q(c"example" cr#"more " examples"# fn live() {}))
    code.strip.should eq("fn live() {}")
  end

  it "does not mask raw identifiers" do
    source = %q(fn r#type<'a>(value: &'a str) { 'label: loop { break 'label; } })
    Noir::RustCodeView.byte_view(source).should eq(source)
  end

  it "preserves CRLF and lone CR when terminating line comments" do
    source = "// comment\rfn one() {}\r\n// comment\nfn two() {}"
    code = Noir::RustCodeView.byte_view(source)
    code.should contain("\rfn one() {}\r\n")
    code.should contain("\nfn two() {}")
    code.bytesize.should eq(source.bytesize)
  end

  it "masks unterminated comments and raw strings through the end of input" do
    ["/* unfinished *", "r##\"unfinished\"#", "\"unfinished\\"].each do |source|
      code = Noir::RustCodeView.byte_view(source)
      code.should eq(" " * source.bytesize)
    end
    incomplete_chars = "'\\u{" * 2000
    Noir::RustCodeView.byte_view(incomplete_chars).bytesize.should eq(incomplete_chars.bytesize)
  end

  it "rejects incomplete string values while accepting a complete raw literal" do
    Noir::RustCodeView.string_literal_end(%q(r##"test"#"##).to_slice, 0).should eq(13)
    Noir::RustCodeView.string_literal_end(%q(r##"test"#).to_slice, 0).should be_nil
    Noir::RustCodeView.string_literal_end("\"test\\".to_slice, 0).should be_nil
  end
end
