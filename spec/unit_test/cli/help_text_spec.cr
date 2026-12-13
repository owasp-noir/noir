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
    Noir::CLI.suggestion("unrelated").should be_empty
    Noir::CLI.suggestion("x").should be_empty
  end
end
