require "spec"
require "../../../src/miniparsers/crystal_source_index"

describe Noir::CrystalSourceIndex do
  it "keeps regex interpolation separate from trailing comments before later blocks" do
    index = Noir::CrystalSourceIndex.new(<<-'SOURCE')
      if key.match(/#{prefix}/) # trailing
        puts key
      end
      get "/next" do |env|
        show()
      end
      SOURCE
    index.lines[0].should eq %q(if key.match(/#{prefix}/))
    index.rows.should eq [1, 2, 3, 4, 5, 6]
    index.open_count.should eq 0
    index.body(3, true).should eq({"  show()", 5})
  end

  it "bounds nested blocks without indentation and retains physical line numbers" do
    index = Noir::CrystalSourceIndex.new(<<-SOURCE)
      namespace "/api" do
      get(
        "/health"
      ) do |env|
        puts "end; x"
          end
        end
      get "/other" do; show(); end
      SOURCE
    index.rows.should eq [1, 2, 5, 6, 7, 8, 8, 8]
    index.ends[0].should eq 4
    index.ends[1].should eq 3
    index.body(5, true).should eq({"  show()", 8})
    Noir::CrystalSourceIndex.literal_call(index.lines[1], ["get"]).should eq({"get", "/health"})
  end

  it "keeps wrapped subscript keys and their source rows intact" do
    index = Noir::CrystalSourceIndex.new(<<-SOURCE)
      env.params.query[
        "q2",
      ]
      show()
      SOURCE
    index.lines.should eq [%(env.params.query["q2"]), "show()"]
    index.rows.should eq [1, 4]
  end

  it "skips percent literals, heredoc content and comments" do
    index = Noir::CrystalSourceIndex.new(<<-SOURCE)
      doc = %q(get "/noise"; end)
      note = <<-TEXT
        get "/skip" do
      TEXT
      get "/ok" do; show(); end # trailing
      SOURCE
    index.lines.compact_map { |line| Noir::CrystalSourceIndex.literal_call(line, ["get"]) }.should eq [{"get", "/ok"}]
  end

  it "keeps multiline percent examples out of blocks and resumes at the closing delimiter" do
    index = Noir::CrystalSourceIndex.new(<<-SOURCE)
      # ignore %q{ and "
      doc = %q{
        get "/ghost" do
          { "예시" }
        end
      }; get "/real" do
        show()
      end
      SOURCE
    index.lines.compact_map { |line| Noir::CrystalSourceIndex.literal_call(line, ["get"]) }.should eq [{"get", "/real"}]
    index.rows.should eq [2, 6, 7, 8]
    index.body(1, true).should eq({"  show()", 7})
  end

  it "recognizes heredoc markers only in code and keeps subsequent routes" do
    index = Noir::CrystalSourceIndex.new(<<-SOURCE)
      doc = %q{
        example = <<-FAKE
      }
      text = "
        get '/ghost' do
        end
      "
      notes = {"한글", <<-FIRST, <<-SECOND}
      %q{
      FIRST
      get "/example" do
      SECOND
      get "/real" do; show(); end
      SOURCE
    index.lines.compact_map { |line| Noir::CrystalSourceIndex.literal_call(line, ["get"]) }.should eq [{"get", "/real"}]
    index.rows.last.should eq 13
  end
end
