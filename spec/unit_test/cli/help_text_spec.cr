require "spec"
require "../../../src/cli/common"

describe Noir::CLI::HelpText do
  it "wraps aligned columns without counting or breaking ANSI escapes" do
    io = IO::Memory.new
    Noir::CLI::HelpText.print(io, "  \e[36mflag\e[39m  one two three four\n\nEND", 18)
    io.to_s.should eq("  \e[36mflag\e[39m  one two\n        three four\n\nEND\n")
  end

  it "stacks wide labels, reclaims continuation padding and splits long words" do
    io = IO::Memory.new
    text = "  --long-option    description\n" + " " * 37 + "\e[32mabcdefghijklmnopqrstuv\e[0m"
    Noir::CLI::HelpText.print(io, text, 16)
    io.to_s.each_line(&.gsub(/\e\[\d+m/, "").size.should(be <= 16))
    io.to_s.should start_with("  --long-option\n    description\n")
    io.to_s.gsub(/\s/, "").should eq(text.gsub(/\s/, ""))
  end

  it "preserves preformatted text when width is unavailable" do
    io = IO::Memory.new
    text = "  name     description\n\n" + "x" * 200
    Noir::CLI::HelpText.print(io, text, nil)
    io.to_s.should eq(text + "\n")
  end

  it "keeps plain multibyte words intact across narrow wraps" do
    io = IO::Memory.new
    Noir::CLI::HelpText.print(io, "  abcdefgh 한글테스트\n\nend", 5)
    io.to_s.should eq("  abc\n  def\n  gh\n  한글테\n  스트\n\nend\n")
    io.clear
    Noir::CLI::HelpText.print(io, "  a한b", 1)
    io.to_s.should eq("a\n한\nb\n")
  end

  describe ".width" do
    it "uses an explicit COLUMNS value even when help is redirected" do
      with_help_text_columns("42") do
        Noir::CLI::HelpText.width(IO::Memory.new).should eq(42)
      end
    end

    it "returns nil for a redirected stream when COLUMNS is unset" do
      with_help_text_columns(nil) do
        Noir::CLI::HelpText.width(IO::Memory.new).should be_nil
      end
    end

    ["", "0", "-1", "invalid"].each do |value|
      it "ignores COLUMNS=#{value.inspect}, which is not a positive width" do
        with_help_text_columns(value) do
          Noir::CLI::HelpText.width(IO::Memory.new).should be_nil
        end
      end
    end
  end
end

# Runs the block with COLUMNS set to `value` (or removed when nil), then puts
# back whatever the developer's shell had, deleting the key if it was absent.
private def with_help_text_columns(value : String?, &)
  original = ENV["COLUMNS"]?
  begin
    if value
      ENV["COLUMNS"] = value
    else
      ENV.delete("COLUMNS")
    end
    yield
  ensure
    if original
      ENV["COLUMNS"] = original
    else
      ENV.delete("COLUMNS")
    end
  end
end

describe "CLI command suggestions" do
  # spellchecker:off
  it "allows transpositions, missing letters and case mistakes" do
    Noir::CLI.suggestion("lsit").should contain("'list'")
    Noir::CLI.suggestion("completon").should contain("'completion'")
    Noir::CLI.suggestion("HELP").should contain("'help'")
  end

  # spellchecker:on
  it "omits ambiguous or unrelated guesses" do
    Noir::CLI.suggestion("test", %w[best rest]).should be_empty
    Noir::CLI.suggestion("test", %w[best best]).should be_empty
    Noir::CLI.suggestion("test", [] of String).should be_empty
    Noir::CLI.suggestion("unrelated").should be_empty
    Noir::CLI.suggestion("x").should be_empty
  end

  it "accepts a closer match after an earlier tie" do
    Noir::CLI.suggestion("tests", %w[rest best test]).should contain("'test'")
  end
end
