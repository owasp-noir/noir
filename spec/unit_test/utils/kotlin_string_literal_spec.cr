require "spec"
require "../../../src/utils/kotlin_string_literal"

describe Noir::KotlinStringLiteral do
  it "reads ordinary and raw strings with Kotlin escape semantics" do
    Noir::KotlinStringLiteral.value(%("/a\\u002Fb")).should eq("/a/b")
    Noir::KotlinStringLiteral.value(%("""/a\\u002Fb""")).should eq(%(/a\\u002Fb))
    Noir::KotlinStringLiteral.value(%("/say/\\"hi\\"")).should eq(%(/say/"hi"))
  end

  it "rejects unterminated strings and literal prefixes of expressions" do
    [%(/path), %("/path), %("""/path""), %("/path".trim()), %("/a" + "/b")].each do |source|
      Noir::KotlinStringLiteral.value(source).should be_nil
    end
  end

  it "returns a byte offset after multibyte content" do
    source = %(prefix "한글" + "/x")
    literal = Noir::KotlinStringLiteral.read(source, 7).not_nil!
    literal[0].should eq("한글")
    source.byte_slice(literal[1]).should eq(%( + "/x"))
  end

  it "accepts empty strings and surrounding whitespace" do
    Noir::KotlinStringLiteral.value(%(  ""  )).should eq("")
    Noir::KotlinStringLiteral.value(%("""""")).should eq("")
  end
end
