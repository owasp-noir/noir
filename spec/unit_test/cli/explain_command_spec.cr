require "../../spec_helper"
require "../../../src/cli/commands/explain"

describe Noir::CLI::ExplainCommand do
  it "lists every advertised topic and gives each a runnable example" do
    io = IO::Memory.new
    Noir::CLI::ExplainCommand.print_help(io)
    Noir::CLI::Catalog::EXPLAIN_TOPICS.each do |topic|
      io.to_s.should contain(topic)
      Noir::CLI::ExplainCommand.explanation(topic).to_s.should contain("Example: noir ")
    end
  end

  it "recognizes both spellings of the format flag" do
    Noir::CLI::ExplainCommand.explanation("-f").should eq(Noir::CLI::ExplainCommand.explanation("--format"))
  end

  it "distinguishes normal query results from --fail-on-match" do
    text = Noir::CLI::ExplainCommand.explanation("exit-codes").to_s
    text.should contain("0 match, 1 no match")
    text.should contain("--fail-on-match: 3 match, 0 no match")
  end

  it "leaves unknown topics for the CLI to report" do
    Noir::CLI::ExplainCommand.explanation("unknown").should be_nil
  end
end
