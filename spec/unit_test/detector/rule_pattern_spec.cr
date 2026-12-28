require "spec"
require "../../../src/detector/rules/pattern"

describe Noir::DetectorRules::Pattern do
  it "escapes literal markers and shares the compiled expression" do
    pattern = Noir::DetectorRules::Pattern.new(["a.b", "c++"], literal: true)
    pattern.get.matches?("a.b").should be_true
    pattern.get.matches?("axb").should be_false
    pattern.get.matches?("c++").should be_true
    pattern.get.should be(pattern.get)
  end

  it "preserves the flags and anchors of each alternative" do
    pattern = Noir::DetectorRules::Pattern.new(["(?i)^abc", "xyz$"])
    pattern.get.matches?("ABCdef").should be_true
    pattern.get.matches?("123xyz").should be_true
    pattern.get.matches?("123XYZ").should be_false
  end

  it "defers compilation until the predicate is reached" do
    pattern = Noir::DetectorRules::Pattern.new(["("])
    expect_raises(ArgumentError) { pattern.get }
  end
end
