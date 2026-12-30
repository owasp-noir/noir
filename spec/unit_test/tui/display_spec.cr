require "spec"
require "../../../src/tui/display"

describe Noir::TUI::Display do
  it "clips by cell width without splitting a grapheme or a control sequence into rows" do
    Noir::TUI::Display.clip("가나다", 5).should eq("가나")
    Noir::TUI::Display.clip("a\u0301bc", 1).should eq("a\u0301")
    Noir::TUI::Display.clip("a👩‍💻bc", 3).should eq("a👩‍💻")
    Noir::TUI::Display.clip("a👩‍💻bc", 2).should eq("a")
    Noir::TUI::Display.clip("abc\e[J", 12).should eq("abc\\x1b[J")
  end

  it "counts wide symbols even without an emoji presentation selector" do
    {"⚡", "☕", "✅", "⌚", "⏰", "🀄", "🃏", "🆎", "🆓"}.each do |glyph|
      Noir::TUI::Display.clip(glyph * 3, 4).should eq(glyph * 2)
      Noir::TUI::Display.clip("a#{glyph}", 2).should eq("a")
    end
    Noir::TUI::Display.clip("☆a", 2).should eq("☆a")
  end

  it "wraps a long path without dropping wide characters" do
    parts = [] of String
    Noir::TUI::Display.wrap("dir/가나다.rb:23", 5) { |part| parts << part }
    parts.should eq(["dir/", "가나", "다.rb", ":23"])
  end
end
