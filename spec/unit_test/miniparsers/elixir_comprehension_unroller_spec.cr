require "spec"
require "../../../src/miniparsers/elixir_comprehension_unroller"

private alias Unroller = Noir::ElixirComprehensionUnroller

private def unrolled(source : String) : Array(String)
  Unroller.unroll(source.lines).map(&.[0].strip)
end

describe Noir::ElixirComprehensionUnroller do
  describe ".list" do
    it "reads strings, atoms, aliases, tuples, keywords and ~w sigils" do
      Unroller.list(%([{"/a", :a}, {"/b", Mod.B}])).should eq([
        [Unroller::Term.new(:string, "/a"), Unroller::Term.new(:atom, "a")],
        [Unroller::Term.new(:string, "/b"), Unroller::Term.new(:alias, "Mod.B")],
      ])
      Unroller.list(%([a: "/a"])).should eq([[Unroller::Term.new(:atom, "a"), Unroller::Term.new(:string, "/a")]])
      Unroller.list("~w(/x /y)").should eq([Unroller::Term.new(:string, "/x"), Unroller::Term.new(:string, "/y")])
      Unroller.list("~w[x]a").should eq([Unroller::Term.new(:atom, "x")])
    end

    it "rejects calls, concatenations, interpolation and variables" do
      Unroller.list("Mod.pages()").should be_nil
      Unroller.list(%([{"/a", :a}] ++ [{"/b", :b}])).should be_nil
      Unroller.list(%(["/a/\#{x}"])).should be_nil
      Unroller.list(%(["/a", path])).should be_nil
    end
  end

  describe ".unroll" do
    it "copies the body once per row with each variable replaced" do
      source = <<-EX
        for {path, action} <- [{"/about", :about}, {"/terms", :terms}] do
          get path, PageController, action
        end
        EX
      unrolled(source).should eq([%(get "/about", PageController, :about), %(get "/terms", PageController, :terms)])
    end

    it "keeps the origin line of each copied body line" do
      source = "x\nfor p <- [\"/a\", \"/b\"] do\n  get p, C, :a\nend\n"
      Unroller.unroll(source.lines).map(&.[1]).should eq([0, 2, 2])
    end

    it "interpolates, filters, reads @attr tables and Enum.each" do
      unrolled(%(for n <- ["d"] do\n  get "/r/\#{n}", C, :r\nend)).should eq([%(get "/r/d", C, :r)])
      unrolled(%(for {p, a} <- [{"/v", :v}, {"/h", :h}], a != :h do\n  get p, C, a\nend)).should eq([%(get "/v", C, :v)])
      unrolled(%(for p <- ["/i", "/o"], p in ["/i"] do\n  get p, C, :x\nend)).should eq([%(get "/i", C, :x)])
      unrolled(%(@t [\n  "/m"\n]\nfor p <- @t do\n  get p, C, :m\nend)).should eq([%(@t [), %("/m"), "]", %(get "/m", C, :m)])
      unrolled(%(Enum.each(["/e"], fn p ->\n  get p, C, :e\nend))).should eq([%(get "/e", C, :e)])
    end

    it "does not replace keyword keys, atoms, fields or other strings" do
      unrolled(%(for path <- ["/a"] do\n  get "path", C, :path, path: path, as: x.path\nend)).should eq([%(get "path", C, :path, path: "/a", as: x.path)])
    end

    it "leaves a loop it cannot read unchanged" do
      [
        %(for {p, a} <- Mod.pages() do\n  get p, C, a\nend),
        %(for {p, a} <- [{"/a", :a}], allowed?(a) do\n  get p, C, a\nend),
        %(for p <- ["/a"], q <- ["/b"] do\n  get p, C, :x\nend),
        %(for p <- ["/a"] do\n  p = p <> "/x"\n  get p, C, :x\nend),
        %(for p <- ["/a"] do\n  def f(unquote(p)), do: 1\nend),
        %(t = ["/a"]\nt = ["/b"]\nfor p <- t do\n  get p, C, :x\nend),
        %(for p <- Mod.all() do\n  for x <- ["/a"] do\n    get "/\#{x}/\#{p}", C, :x\n  end\nend),
      ].each do |source|
        unrolled(source).should eq(source.lines.map(&.strip))
      end
    end
  end
end
