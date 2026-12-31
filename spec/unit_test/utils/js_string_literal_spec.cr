require "spec"
require "../../../src/utils/js_string_literal"

describe Noir::JSStringLiteral do
  it "decodes escaped delimiters without activating escaped interpolation" do
    Noir::JSStringLiteral.decode(%q('/user\'s')).should eq("/user's")
    Noir::JSStringLiteral.decode(%q('/a\\b\/c')).should eq("/a\\b/c")
    Noir::JSStringLiteral.decode(%q(`\${name}`)).should eq("${name}")
    Noir::JSStringLiteral.decode(%q('trailing\')).should be_nil
  end

  it "decodes complete static literals without treating expressions as paths" do
    Noir::JSStringLiteral.decode("'/items'").should eq("/items")
    Noir::JSStringLiteral.decode(%("/한글")).should eq("/한글")
    Noir::JSStringLiteral.decode("`/items`").should eq("/items")
    Noir::JSStringLiteral.decode("''").should eq("")
    ["", "'", "'open", "'a' + 'b'", "`/${key}`"].each do |source|
      Noir::JSStringLiteral.decode(source).should be_nil
    end
  end
end
