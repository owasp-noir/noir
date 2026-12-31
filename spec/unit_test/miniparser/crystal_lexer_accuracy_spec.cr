require "spec"
require "../../../src/miniparsers/crystal_lexer"

describe "Crystal accuracy regressions" do
  it "excludes trailing comment positions but resumes on the next row" do
    source = "call() # get \"/ghost\"\nget \"/real\""
    Noir::CrystalLexer.code_position?(source, source.byte_index("get").not_nil!).should be_false
    Noir::CrystalLexer.code_position?(source, source.byte_index("get", source.byte_index('\n').not_nil!).not_nil!).should be_true
  end
end

describe "Crystal accuracy regressions" do
  it "excludes heredoc text from executable positions" do
    source = "note = <<-TEXT\nget \"/ghost\"\nTEXT\nget \"/real\""
    Noir::CrystalLexer.code_position?(source, source.byte_index("get").not_nil!).should be_false
    Noir::CrystalLexer.code_position?(source, source.rindex!("get")).should be_true
  end
end

describe "Crystal accuracy regressions" do
  it "masks the remainder of an unterminated multiline string" do
    lines = [] of String
    Noir::CrystalLexer.each_statement_line("note = \"unfinished\nget '/ghost' do\nend") { |line, _| lines << line }
    lines.join.should_not contain("ghost")
  end
end

describe "Crystal accuracy regressions" do
  it "masks the remainder of an unterminated percent literal" do
    lines = [] of String
    Noir::CrystalLexer.each_statement_line("note = %q{unfinished\nget '/ghost' do\nend") { |line, _| lines << line }
    lines.join.should_not contain("ghost")
  end
end

describe "Crystal accuracy regressions" do
  it "keeps slashes inside regex character classes in the literal" do
    source = %q(pattern = /[/]get "\/ghost"/; get "/real")
    Noir::CrystalLexer.code_position?(source, source.byte_index("get").not_nil!).should be_false
    Noir::CrystalLexer.code_position?(source, source.byte_index("get", source.byte_index("ghost").not_nil! + 5).not_nil!).should be_true
  end
end

describe "Crystal accuracy regressions" do
  it "classifies multiple code positions in one lexical pass" do
    source = %q(note = %q{params["fake"]}; params["real"] # params["comment"])
    offsets = source.scan(/params/).map(&.byte_begin(0))
    Noir::CrystalLexer.code_positions(source, offsets).should eq [false, true, false]
  end
end

describe "Crystal accuracy regressions" do
  it "keeps percent strings independent from prior regex character class state" do
    source = %q(pattern = /[/]/; note = %q/[data/; get "/real" do)
    offset = source.byte_index("get").not_nil!
    Noir::CrystalLexer.code_position?(source, offset).should be_true
    Noir::CrystalLexer.code_positions(source, [offset]).should eq [true]
  end
end

describe "Crystal accuracy regressions" do
  it "closes bracket-delimited percent regexes before later routes" do
    source = %q(pattern = %r[abc]; get "/real")
    Noir::CrystalLexer.code_position?(source, source.byte_index("get").not_nil!).should be_true
  end
end

describe Noir::CrystalLexer::CodeCursor do
  it "classifies ordered byte positions across comments, literals and interpolation" do
    source = %q(note = "한글 #{params["inside"]}"; params["outside"] # params["comment"])
    cursor = Noir::CrystalLexer::CodeCursor.new(source)
    offsets = source.scan(/params/).map(&.byte_begin(0))
    offsets.map { |offset| cursor.code?(offset) }.should eq [true, true, false]
    cursor.code?(source.bytesize).should be_false
  end

  it "keeps documented receivers inert and accepts the following executable receiver" do
    source = "note = <<-TEXT\nparams[\"fake\"]\nTEXT\nparams[\"real\"]"
    cursor = Noir::CrystalLexer::CodeCursor.new(source)
    offsets = source.scan(/params/).map(&.byte_begin(0))
    offsets.map { |offset| cursor.code?(offset) }.should eq [false, true]
  end
end
