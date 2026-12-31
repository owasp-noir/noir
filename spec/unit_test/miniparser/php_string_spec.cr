require "spec"
require "../../../src/miniparsers/php_calls"

describe Noir::PhpString do
  it "decodes escaped quotes and backslashes in parser literals" do
    parser = Noir::PhpBlockParser.new(%q(f('/it\'s', 'C:\\temp', "a\"b", "\$cost")), php_mode: true)
    parser.calls.first.args.map { |a| parser.literal(a.value) }.should eq(["/it's", "C:\\temp", "a\"b", "$cost"])
  end
end
