require "spec"
require "../../../src/miniparsers/crystal_lexer"

describe "Crystal accuracy regressions" do
  it "excludes trailing comment positions but resumes on the next row" do
    source = "call() # get \"/ghost\"\nget \"/real\""
    Noir::CrystalLexer.code_position?(source, source.byte_index("get").not_nil!).should be_false
    Noir::CrystalLexer.code_position?(source, source.byte_index("get", source.byte_index('\n').not_nil!).not_nil!).should be_true
  end
end
