require "spec"
require "../../../src/miniparsers/rust_string_literal"

private def rust_literal_value(text : String)
  Noir::RustStringLiteral.read(text, 0, text.bytesize)
end

describe Noir::RustStringLiteral do
  it "takes byte positions and preserves empty literals" do
    source = "🦀\"/한글\"!"
    Noir::RustStringLiteral.read(source, 4, source.bytesize - 1).should eq("/한글")
    rust_literal_value(%q("")).should eq("")
    rust_literal_value(%q(r#""#)).should eq("")
  end

  it "preserves quotes, comment markers and backslashes in raw strings" do
    rust_literal_value(%q(r##"/a"#//\x41/*b*/"##)).should eq(%q(/a"#//\x41/*b*/))
    rust_literal_value(%q(r"/\u{41}")).should eq(%q(/\u{41}))
  end

  it "decodes ASCII, Unicode scalar escapes and escaped delimiters once" do
    rust_literal_value(%q("/\x41/\u{1_f9_80}/\u{0_04a_}")).should eq("/A/🦀/J")
    rust_literal_value(%q("a\"b\'c\n\r\t\0")).should eq("a\"b'c\n\r\t\0")
    rust_literal_value("\"\\\\x41\"").should eq("\\x41")
  end

  it "handles line continuations and normalizes CRLF in both forms" do
    rust_literal_value("\"/a\\\r\n \t\n b\\\n c\"").should eq("/abc")
    rust_literal_value("r\"a\r\nb\"").should eq("a\nb")
    rust_literal_value("\"a\r\nb\"").should eq("a\nb")
  end

  it "rejects unsupported literal types, incomplete delimiters and trailing tokens" do
    [%q(b"/b"), %q(br#"/br"#), %q(c"/c"), %q(cr"/cr"), %q("a" "b"), %q("a), %q(r##"abc"#), ""].each do |value|
      rust_literal_value(value).should be_nil
    end
  end

  it "rejects invalid escapes and scalars instead of returning partial paths" do
    %w[x x7 x80 xGG u{} u{_1} u{1234567} u{D800} u{110000} u{ff q].each do |escape|
      rust_literal_value("\"/test\\#{escape}\"").should be_nil
    end
  end
end
