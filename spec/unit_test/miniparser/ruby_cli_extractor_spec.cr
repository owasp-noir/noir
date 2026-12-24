require "spec"
require "../../../src/miniparsers/ruby_cli_extractor"

describe Noir::RubyCliExtractor do
  it "binds Thor options to public commands in mixed DSL files" do
    program = Noir::RubyCliExtractor.extract(<<-RUBY).not_nil!
      class Tools < Thor
        desc("send MESSAGE", "send"); option(:to); def deliver; end
        private def hidden; end
      end
      class Build < Dry::CLI::Command
        option(:force)
      end
      RUBY
    program.inputs.map { |input| {input.command, input.name} }.should eq([{"send", ""}, {"send", "to"}, {"build", ""}, {"build", "force"}])
  end

  it "skips environment writes and tracks wrapped OptionParser declarations" do
    program = Noir::RubyCliExtractor.extract(<<-RUBY).not_nil!
      OptionParser.new do |opts|
        opts.banner = "Usage: export --file FILE"
        opts.on(
          "-f", "--file FILE"
        )
      end
      ENV['OUT'] = 'no'
      ENV['IN'] ||= 'yes'
      RUBY
    program.name.should eq("export")
    program.inputs.map(&.name).should eq(["file", "IN"])
  end
end
