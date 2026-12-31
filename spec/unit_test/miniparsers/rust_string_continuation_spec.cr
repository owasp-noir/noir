require "spec"
require "../../../src/miniparsers/rust_string_literal"

private def continuation_value(text : String)
  Noir::RustStringLiteral.read(text, 0, text.bytesize)
end

describe "Rust string continuation validation" do
  it "rejects a lone CR after an escaped LF" do
    continuation_value("\"/route\\\n\rnext\"").should be_nil
  end

  it "rejects a lone CR after an escaped CRLF" do
    continuation_value("\"/route\\\r\n\rnext\"").should be_nil
  end

  it "rejects a lone CR after continuation indentation" do
    continuation_value("\"/route\\\n \t\rnext\"").should be_nil
  end

  it "normalizes multiple CRLF lines in a continuation" do
    continuation_value("\"/route\\\r\n \r\n\t\r\nnext\"").should eq("/routenext")
  end

  it "decodes repeated hex escapes without changing their order" do
    continuation_value("\"#{"\\x2f\\x41" * 2000}\"").should eq("/A" * 2000)
  end

  it "decodes repeated maximum Unicode scalar escapes" do
    continuation_value("\"#{"\\u{10ffff}" * 2000}\"").should eq("\u{10ffff}" * 2000)
  end

  it "accepts a raw string with the maximum delimiter length" do
    hashes = "#" * 255
    continuation_value("r#{hashes}\"/route\"#{hashes}").should eq("/route")
  end

  it "rejects a raw string exceeding the delimiter limit" do
    hashes = "#" * 256
    continuation_value("r#{hashes}\"/route\"#{hashes}").should be_nil
  end
end
