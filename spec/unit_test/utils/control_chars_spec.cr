require "spec"
require "../../../src/utils/control_chars"

describe ControlChars do
  describe ".escape" do
    it "returns a clean string as the same object" do
      text = "/users"
      ControlChars.escape(text).should be(text)
    end

    it "escapes ESC as \\x1b" do
      ControlChars.escape("/x\e[2J").should eq("/x\\x1b[2J")
    end

    it "escapes newline and tab from the C0 range" do
      ControlChars.escape("a\nb\tc").should eq("a\\x0ab\\x09c")
    end

    it "zero-pads single-digit codes" do
      ControlChars.escape("\u0000\u0001x").should eq("\\x00\\x01x")
    end

    it "escapes the last C0 code, 0x1f, but leaves a space alone" do
      ControlChars.escape("\u001f ").should eq("\\x1f ")
    end

    it "escapes DEL" do
      ControlChars.escape("del\u007f").should eq("del\\x7f")
    end

    it "escapes C1 controls at both ends of the 0x80-0x9f range" do
      ControlChars.escape("c1\u009b").should eq("c1\\x9b")
      ControlChars.escape("\u0080\u009f").should eq("\\x80\\x9f")
    end

    it "keeps the 0xa0-0xbf characters that share the 0xC2 lead byte" do
      ControlChars.escape("nbsp\u00a0£").should eq("nbsp\u00a0£")
      ControlChars.escape("¿").should eq("¿")
    end

    it "keeps non-ASCII text" do
      ControlChars.escape("/한국어").should eq("/한국어")
      ControlChars.escape("/café/日本").should eq("/café/日本")
    end

    it "escapes an OSC 8 hyperlink sequence" do
      ControlChars.escape("/x\e]8;;http://evil.example\aclick")
        .should eq("/x\\x1b]8;;http://evil.example\\x07click")
    end
  end

  describe ".control?" do
    it "is true for C0, DEL and C1 characters" do
      ['\u0000', '\n', '\e', '\u001f', '\u007f', '\u0080', '\u009f'].each do |char|
        ControlChars.control?(char).should be_true
      end
    end

    it "is false for printable and non-ASCII characters" do
      [' ', 'a', '~', '\u00a0', '¿', '£', '한'].each do |char|
        ControlChars.control?(char).should be_false
      end
    end
  end

  describe ".may_contain?" do
    it "is false for plain ASCII" do
      ControlChars.may_contain?("/users").should be_false
    end

    it "is true when a control byte is present" do
      ControlChars.may_contain?("a\tb").should be_true
      ControlChars.may_contain?("del\u007f").should be_true
      ControlChars.may_contain?("c1\u009b").should be_true
    end

    it "hits on the 0xC2 lead byte even when the character is printable" do
      ControlChars.may_contain?("nbsp\u00a0").should be_true
    end

    it "is false for non-ASCII text without a 0xC2 lead byte" do
      ControlChars.may_contain?("/한국어").should be_false
    end
  end
end
