require "spec"
require "../../../src/miniparsers/kotlin_source_mask"
require "../../../src/miniparsers/kotlin_route_extractor_ts"
require "../../../src/utils/kotlin_string_literal"

describe "Kotlin lexical precision" do
  it "ends a line comment at a carriage return" do
    Noir::KotlinSourceMask.visible("// old\rfun live() {} ").should contain("\rfun live() {}")
  end

  it "preserves carriage returns when blanking comments" do
    source = "/* 한글\r\n */ val path = \"/live\""
    masked = Noir::KotlinSourceMask.visible(source)
    masked.index('\r').should eq(source.index('\r'))
    masked.index('\n').should eq(source.index('\n'))
    masked.size.should eq(source.size)
  end

  it "preserves CRLF within raw string masks" do
    source = %(val docs = """가\r\n나"""\r\nfun live() {})
    Noir::KotlinSourceMask.visible(source).count('\r').should eq(2)
  end

  it "keeps live code after consecutive carriage-return comments" do
    source = "// first\r// second\rfun live() {}"
    Noir::KotlinSourceMask.code_only(source).should end_with("\rfun live() {}")
  end

  it "keeps comment markers within character literals hidden" do
    source = %q(val c = '/'; val star = '*'; fun live() {})
    Noir::KotlinSourceMask.visible(source).should contain("fun live() {}")
  end

  it "keeps nested raw templates aligned" do
    source = %q(val text = """가${run { "${"/*"}" }}나"""; fun live() {})
    masked = Noir::KotlinSourceMask.visible(source)
    masked.size.should eq(source.size)
    masked.should contain("fun live() {}")
    masked.should_not contain("run")
  end

  it "decodes a Kotlin backspace escape" do
    Noir::KotlinStringLiteral.value(%q("/a\bitem")).should eq("/a\bitem")
  end

  it "decodes a UTF-16 surrogate pair in a constant" do
    Noir::KotlinStringLiteral.value(%q("/\uD83D\uDE80")).should eq("/🚀")
  end

  it "decodes supplementary Unicode in annotation paths" do
    source = %q(@RestController class Api { @GetMapping("/\uD83D\uDE80") fun read() = "ok" })
    Noir::TreeSitterKotlinRouteExtractor.extract_routes(source).map(&.path).should eq(["/🚀"])
  end

  it "does not decode a Unicode escape after an escaped backslash" do
    Noir::KotlinStringLiteral.value(%q("/\\uD83D\uDE80")).should eq(%q(/\uD83D\uDE80))
  end

  it "preserves unsupported escapes in recovered Kotlin" do
    Noir::KotlinStringLiteral.value(%q("/\x2F\q")).should eq(%q(/\x2F\q))
  end

  it "keeps raw strings free of escape decoding" do
    Noir::KotlinStringLiteral.value(%q("""/\b\uD83D\uDE80""")).should eq(%q(/\b\uD83D\uDE80))
  end

  it "preserves unmatched surrogate escapes" do
    Noir::KotlinStringLiteral.value(%q("/\uD83D/\uDE80")).should eq(%q(/\uD83D/\uDE80))
  end

  it "decodes escaped quotes and dollar signs without changing template boundaries" do
    Noir::KotlinStringLiteral.value(%q("/\"\$id")).should eq(%(/"$id))
  end
end
