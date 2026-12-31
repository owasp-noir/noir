require "spec"
require "../../../src/miniparsers/rust_code_view"
require "../../../src/miniparsers/rust_cfg"

describe "Rust lexical view reuse" do
  it "reuses a literal-free byte view" do
    source = "fn serve<'a>(request: &'a Request) { request.method() }"
    Noir::RustCodeView.byte_view(source).same?(source).should be_true
  end

  it "reuses a literal-free character view" do
    source = "fn serve<'a>(request: &'a Request) { request.method() }"
    Noir::RustCodeView.mask_comments_and_strings(source).same?(source).should be_true
  end

  it "reuses a comments-only view when markers occur only in literals" do
    source = %q(let url = "https://example.test/*path*/";)
    Noir::RustCodeView.byte_view(source, comments_only: true).same?(source).should be_true
  end

  it "reuses a comments-only view with markers inside raw strings" do
    source = %q(let url = r##"https://example.test/"#/*path*/"##;)
    Noir::RustCodeView.byte_view(source, comments_only: true).same?(source).should be_true
  end

  it "keeps byte offsets after a leading literal and a later comment" do
    source = "\"🦀\" fn serve() {} // 한글\r\nfn next() {}"
    code = Noir::RustCodeView.byte_view(source)
    code.bytesize.should eq(source.bytesize)
    code.byte_index("fn next").should eq(source.byte_index("fn next"))
    source.should contain("🦀")
    code.should_not contain("🦀")
  end

  it "keeps character offsets after a leading comment and a later literal" do
    source = "/* 한글 */ fn serve() { \"🦀\"; }\r\nfn next() {}"
    code = Noir::RustCodeView.mask_comments_and_strings(source)
    code.size.should eq(source.size)
    code.index("fn next").should eq(source.index("fn next"))
    source.should contain("한글")
    code.should_not contain("한글")
  end

  it "reuses source without cfg attributes during test module removal" do
    source = %q(fn serve() { let url = "https://example.test"; })
    Noir::RustCfg.without_test_modules(source).same?(source).should be_true
  end

  it "keeps strings intact when masking real comments after string markers" do
    source = %q("//keep" /* remove */ r#"/*keep*/"# // remove)
    code = Noir::RustCodeView.byte_view(source, comments_only: true)
    code.should contain(%q("//keep"))
    code.should contain(%q(r#"/*keep*/"#))
    code.should_not contain("remove")
    source.should contain("remove")
  end
end
