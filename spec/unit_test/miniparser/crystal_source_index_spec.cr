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

describe Noir::CrystalSourceIndex do
  it "keeps command and word-array examples out of statements" do
    index = Noir::CrystalSourceIndex.new(<<-SOURCE)
      text = `echo # get "/fake"; end`
      echo = `echo
        get "/ghost" do
      `; get "/first" do; end
      words = %W[
        post "/skip"
      ]; post "/second" do; end
      SOURCE
    index.lines.compact_map { |line| Noir::CrystalSourceIndex.literal_call(line, %w[get post]) }
      .should eq([{"get", "/first"}, {"post", "/second"}])
    index.rows.should eq [1, 2, 4, 4, 5, 7, 7]
    index.open_count.should eq 0
  end

  it "requires a whole heredoc terminator and hides it even when it names a keyword" do
    index = Noir::CrystalSourceIndex.new(<<-SOURCE)
      get "/real" do
        x = <<-end
        end: example
        get "/fake"
        end
        show()
      end
      SOURCE
    index.rows.should eq [1, 2, 6, 7]
    index.body(0, true).should eq({"  x = <<-end\n\n\n\n  show()", 2})
    index.ends[0].should eq 3
  end

  it "matches multiple quoted and Unicode heredoc delimiters with CRLF" do
    index = Noir::CrystalSourceIndex.new(<<-SOURCE.gsub("\n", "\r\n"))
      docs = {<<-'END TEXT', <<-예시}
      END
      get "/fake"
      END TEXT
      post "/skip"
      예시
      real()
      SOURCE
    index.rows.should eq [1, 7]
    index.lines.last.should eq "real()"
  end

  it "keeps the code between consecutive multiline spans on one row" do
    index = Noir::CrystalSourceIndex.new(<<-SOURCE)
      a = "first
      last"; call(); b = %q{next
      last}; done()
      SOURCE
    index.lines.should eq ["a =", "call()", "b =", "done()"]
    index.rows.should eq [1, 2, 2, 3]
  end

  it "does not open or close blocks on labels, instance variables or predicate names" do
    index = Noir::CrystalSourceIndex.new(<<-SOURCE)
      abstract class Example
        abstract   def render
        def work
          execute(class: 1, do: 2)
          @do = if?(value)
          end?
          run do |x| render(end: x, value: @end) end
        end
      end
      SOURCE
    index.depths.should eq [0, 1, 1, 2, 2, 2, 2, 3, 2, 1, 0]
    index.body(6, true).should eq({"      render(end: x, value: @end)", 7})
    index.open_count.should eq 0
  end

  it "finds a real case expression after a quoted example" do
    index = Noir::CrystalSourceIndex.new(<<-SOURCE)
      result = "(case" + (case value
      when 1 then "one"
      end)
      SOURCE
    index.ends[0].should eq 2
  end

  it "respects escaped quotes and excludes instance variables in bare calls" do
    Noir::CrystalSourceIndex.literal_call(%q(get "/a\"b"), ["get"]).should eq({"get", %q(/a\"b)})
    Noir::CrystalSourceIndex.literal_call(%q(@get "/fake"), ["get"]).should be_nil
  end
end
