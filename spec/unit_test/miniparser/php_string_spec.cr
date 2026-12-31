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

describe Noir::PhpString do
  it "accepts one or two hex digits and preserves an empty hex escape" do
    Noir::PhpString.decode(%q(/\x61\x2f\xA!\xZ\x123), '"').should eq("/a/\n!\\xZ\u00123")
    Noir::PhpString.decode(%q(\x61), '\'').should eq(%q(\x61))
  end
end

describe Noir::PhpString do
  it "decodes Unicode scalar escapes without losing surrounding UTF-8" do
    Noir::PhpString.decode(%q(/검색/\u{1f600}/\u{61}), '"').should eq("/검색/😀/a")
    Noir::PhpString.decode(%q(\u{61}), '\'').should eq(%q(\u{61}))
  end
end

describe Noir::PhpString do
  it "rejects invalid PHP Unicode scalar escapes" do
    %w[\u{} \u{110000} \u{d800} \u{xyz} \u{61].each do |value|
      Noir::PhpString.decode(value, '"').should be_nil
    end
  end
end

describe Noir::PhpString do
  it "accepts binary string prefixes and preserves exact expression bounds" do
    parser = Noir::PhpBlockParser.new(%q(f(b'/one', B"/two", b'/a' . '/b')), php_mode: true)
    parser.calls.first.args.map { |arg| parser.literal(arg.value) }.should eq(["/one", "/two", nil])
  end
end

describe "PHP static value regressions" do
  it "rejects signed and padded Unicode escape values" do
    [%q(\u{+61}), %q(\u{ 61}), %q(\u{61_})].each do |value|
      Noir::PhpString.decode(value, '"').should be_nil
    end
  end
end

describe "PHP static value regressions" do
  it "distinguishes escaped dollars, Unicode variables and dollar punctuation" do
    Noir::PhpString.interpolated?(%q(\$name)).should be_false
    Noir::PhpString.interpolated?(%q(\\$name)).should be_true
    Noir::PhpString.interpolated?(%q({$검색})).should be_true
    Noir::PhpString.interpolated?(%q(${name})).should be_true
    Noir::PhpString.interpolated?(%q($1 $/ $)).should be_false
  end
end

describe "PHP static value regressions" do
  it "accepts static escaped dollars but rejects interpolated concatenation parts" do
    parser = Noir::PhpBlockParser.new(%q(f("/\$name" . '/x', "/$name" . '/x')), php_mode: true)
    parser.calls.first.args.map { |arg| parser.route_literal(arg.value) }.should eq(["/$name/x", nil])
  end
end

describe "PHP static value regressions" do
  it "unwraps grouped routes without accepting casts or dynamic suffixes" do
    parser = Noir::PhpBlockParser.new(%q(f((('/one')), ('/a' . '/b'), ('/x' . $id), (array) '/bad')), php_mode: true)
    parser.calls.first.args.map { |arg| parser.route_literal(arg.value) }.should eq(["/one", "/a/b", nil, nil])
  end
end

describe "PHP static value regressions" do
  it "folds binary-prefixed static route tokens" do
    parser = Noir::PhpBlockParser.new(%q(f(b'/one', B"/two" . b'/three')), php_mode: true)
    parser.calls.first.args.map { |arg| parser.route_literal(arg.value) }.should eq(["/one", "/two/three"])
  end
end

describe "PHP static value regressions" do
  it "keeps static option fields while dropping dynamic names and values" do
    parser = Noir::PhpBlockParser.new(%q(f(["$key" => '/wrong', 'fixed' => '/ok', 'url' => "/$id"])), php_mode: true)
    parser.fields(parser.calls.first.argument(0, "value")).should eq({"fixed" => "/ok"})
  end
end

describe "PHP static value regressions" do
  it "ignores interpolated list values while keeping escaped dollars" do
    parser = Noir::PhpBlockParser.new(%q(f(['GET', "$method", "\$static"])), php_mode: true)
    parser.strings(parser.calls.first.argument(0, "value")).should eq(["GET", "$static"])
  end
end

describe "PHP static value regressions" do
  it "only returns static subscript names after request calls" do
    parser = Noir::PhpBlockParser.new(%q(f()["$key"]; g()["\x70age"];), php_mode: true)
    parser.calls.map { |call| parser.key_after(call.stop) }.should eq([nil, "page"])
  end
end

describe "PHP static value regressions" do
  it "finds escaped array section names without matching dynamic keys" do
    parser = Noir::PhpBlockParser.new(%q(["$routes" => ['/bad'], "rou\x74es" => ['/ok']]), php_mode: true)
    parser.strings(parser.keyed_array("routes")).should eq(["/ok"])
  end
end

describe "PHP escaped binary endpoint text" do
  it "skips non-UTF-8 literals while keeping valid encoded byte sequences" do
    parser = Noir::PhpBlockParser.new(%q(f("/\xFF", "/\xC3\xA9")), php_mode: true)
    parser.calls.first.args.map { |arg| parser.literal(arg.value) }.should eq([nil, "/é"])
    Noir::PhpString.decode_utf8(%q(\777), '"').should be_nil
  end
end
