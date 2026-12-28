require "spec"
require "../../../src/miniparsers/ruby_string_expression"

private CONSTANTS = ->(name : String) { name == "PATH" }

private def string?(expression : String) : Bool
  Noir::RubyStringExpression.string?(expression, CONSTANTS)
end

# Tells it of what the last `f(...)` of `source` is given.
private def given?(source : String) : Bool
  calls = [Noir::RubySourceIndex.parse(source).calls.reverse_each.find!(&.name.==("f"))]
  !Noir::RubyStringExpression.given(source, calls) { CONSTANTS }.empty?
end

describe Noir::RubyStringExpression do
  it "knows expressions that hold a string" do
    ["'/a'", "PATH", "(PATH)", "+'/a'", "PATH + x", "PATH.dup.freeze", "x.to_s", "ENV['A']", "ENV.fetch('A')", "x ? PATH : {}", "x || '/a'", "['/a'][0]", "%w[/a /b].first"].each { |code| string?(code).should be_true, code }
  end

  it "tells no other" do
    ["{ a: '/a' }", "nil", "GONE", "at", "at(1)", "self.at", "Hash[a: '/a']", "x ? GONE : {}", "[{ a: 1 }][0]", "@at = '/a'; @at", "CONFIG[:at]"].each { |code| string?(code).should be_false, code }
  end

  it "reads the assignments that reach a variable" do
    {
      "o = '/a'; f(o)"                             => true,
      "o = {}; o = '/a'; f(o)"                     => true,
      "o = '/a'; o = {}; f(o)"                     => false,
      "o = {}; f(o); o = '/a'"                     => false,
      "o = {}; o = '/a' if x; f(o)"                => true,
      "o = p = '/a'; f(o)"                         => true,
      "class A; o = '/a'; end; class B; f(o); end" => false,
      "o = {}; class B; o = '/a'; end; f(o)"       => false,
      "o = {}; a { o = '/a' }; f(o)"               => true,
      "o = {}; a { |o| o = '/a' }; f(o)"           => false,
      "o = {}; %w[/a].each { |o| f(o) }"           => true,
      "o = '/a'; [{}].each { |o| f(o) }"           => false,
      "[['/a', {}]].each { |n, o| f(o) }"          => false,
      "o = {}; 2.times { f(o); o = '/a' }"         => true,
      "o = {}; for o in ['/a'] do f(o) end"        => true,
    }.each { |source, known| given?(source).should eq(known), source }
  end
end
