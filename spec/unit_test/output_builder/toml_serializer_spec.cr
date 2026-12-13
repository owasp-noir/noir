require "spec"
require "toml"
require "../../../src/output_builder/toml_serializer"

private class TomlTableExample
  include OutputBuilderTomlSerializer

  def render(input : String) : String
    generate_table_content(JSON.parse(input).as_h)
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
end
