require "spec"
require "../../../src/miniparsers/php_calls"

describe Noir::PhpString do
  it "decodes escaped quotes and backslashes in parser literals" do
    parser = Noir::PhpBlockParser.new(%q(f('/it\'s', 'C:\\temp', "a\"b", "\$cost")), php_mode: true)
    parser.calls.first.args.map { |a| parser.literal(a.value) }.should eq(["/it's", "C:\\temp", "a\"b", "$cost"])
  end
end

describe Noir::PhpString do
  it "decodes controls only in double-quoted strings" do
    Noir::PhpString.decode(%q(\n\r\t\v\e\f), '"').should eq("\n\r\t\v\e\f")
    Noir::PhpString.decode(%q(\n\r\t), '\'').should eq(%q(\n\r\t))
    Noir::PhpString.decode(%q(\\n), '"').should eq(%q(\n))
  end
end

describe Noir::PhpString do
  it "consumes at most three octal digits with PHP byte overflow" do
    Noir::PhpString.decode(%q(/\141\12\400\7777), '"').should eq("/a\n\0" + String.new(Bytes[255]) + "7")
    Noir::PhpString.decode(%q(\141), '\'').should eq(%q(\141))
  end
end
