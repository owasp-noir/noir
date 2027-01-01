require "spec"
require "toml"
require "../../../src/output_builder/toml_serializer"

private class TomlTableExample
  include OutputBuilderTomlSerializer

  def render(input : String) : String
    String.build { |io| write_table_content(io, JSON::PullParser.new(input)) }
  end
end

describe OutputBuilderTomlSerializer do
  it "emits a key made of letters, digits, underscore and hyphen bare" do
    output = TomlTableExample.new.render(%({"plain-key_2": "value"}))

    output.lines.should contain(%(plain-key_2 = "value"))
    TOML.parse(output)["plain-key_2"].as_s.should eq("value")
  end

  it "quotes keys with a dot or a space so they stay single keys" do
    output = TomlTableExample.new.render(%({"config.file": "app.yml", "a b": "c", "plain": 1}))

    output.lines.should contain(%("config.file" = "app.yml"))
    output.lines.should contain(%("a b" = "c"))
    output.lines.should contain(%(plain = 1))

    document = TOML.parse(output)
    document["config.file"].as_s.should eq("app.yml")
    document["a b"].as_s.should eq("c")
    document.has_key?("config").should be_false
  end

  it "quotes a dotted key inside an inline table as well" do
    output = TomlTableExample.new.render(%({"outer": {"x.y": 42}}))

    output.lines.should contain(%(outer = { "x.y" = 42 }))

    outer = TOML.parse(output)["outer"].as_h
    outer["x.y"].as_i.should eq(42)
    outer.has_key?("x").should be_false
  end

  it "omits outer nulls and keeps nested nulls, scalars and empty collections in order" do
    output = TomlTableExample.new.render(%({"skip":null,"items":[null,1,-2.25,false,[],{"empty":null}],"obj":{}}))
    output.should eq(%(items = ["", 1, -2.25, false, [], { empty = "" }]\nobj = {  }\n))
  end

  it "round trips quoted keys and multibyte strings around control bytes" do
    key = "é.한글\"\\"
    value = "전\0\b\t\n\f\r\e\"\\\u007f후"
    output = TomlTableExample.new.render({key => value, "" => "ok"}.to_json)
    output.should contain("\\u001B")
    output.should contain("\\u007F")
    parsed = TOML.parse(output)
    parsed[key].as_s.should eq(value)
    parsed[""].as_s.should eq("ok")
  end
end
