require "spec"
require "../../../src/miniparsers/elixir_source_index"

describe Noir::ElixirSourceIndex do
  it "only reads plain and raw string sigils as static paths" do
    index = Noir::ElixirSourceIndex.parse(<<-'EX')
      get ~s(/hello)
      get ~S|/한글|
      get ~s|/users/#{id}|
      get ~r|/regex|
      EX
    index.calls.select(&.target.==("get")).map(&.literal(0)).should eq(["/hello", "/한글", nil, nil])
  end

  it "uses block ownership instead of indentation and handles inline scopes" do
    index = Noir::ElixirSourceIndex.parse(<<-EX)
      defmodule Router do
        scope "/api" do
          get "/inside", A, :index
            end
        get "/outside", B, :show
        scope "/staff", do: get("/reports", C, :index)
      end
      EX
    routes = index.calls.select(&.target.==("get"))
    routes.map(&.literal(0)).should eq(["/inside", "/outside", "/reports"])
    routes.map { |call| index.owner(call, ["scope"]).try(&.literal(0)) }.should eq(["/api", nil, "/staff"])
    routes.map(&.row).should eq([2, 4, 5])
  end

  it "excludes comments and strings, retaining keyword lists and access keys" do
    index = Noir::ElixirSourceIndex.parse(<<-EX)
      # System.get_env("IGNORE")
      example = ~s|System.get_env("IGNORE")|
      OptionParser.parse(System.argv(), switches: [verbose: :boolean, file: :string])
      System.get_env("REAL"); conn.params["token"]
      EX
    index.calls.select(&.target.==("System.get_env")).map(&.literal(0)).should eq(["REAL"])
    index.calls.first.options["switches"].keys.should eq(%w[verbose file])
    index.reads.map(&.key).should eq(["token"])
  end
end

describe "Elixir definitions" do
  it "separates a guarded function head and a bare zero-argument macro" do
    syntax = Noir::ElixirSourceIndex.parse(<<-EX)
      def show(conn, params) when is_map(params) do
        routes
      end
      EX
    syntax.head(syntax.calls.first).not_nil!.args.map(&.text).should eq(["conn", "params"])
    syntax.calls.last.target.should eq("routes")
    syntax.calls.last.owner.should eq(0)
  end
end

describe "Elixir literal values" do
  it "decodes codepoints and byte escapes once while retaining the source spelling" do
    index = Noir::ElixirSourceIndex.parse(<<-'EX')
      label "한\xC3\xA9\u0061\u{1F431}"
      label 'can\'t'
      label "a\\nb\s\t\"c"
      label ~s|x\|y|
      label ~S|x\ny|
      EX
    index.calls.map(&.literal(0)).should eq(["한éa🐱", "can't", "a\\nb \t\"c", "x|y", "x\\ny"])
    index.calls.first.value(0).should eq(%q("한\xC3\xA9\u0061\u{1F431}"))
  end

  it "ends raw sigils after paired backslashes without swallowing the next call" do
    index = Noir::ElixirSourceIndex.parse(<<-'EX')
      label ~S|#{name}end\\|
      label ~S{end\\}
      label ~S|a\\\|b|
      label ~s|end\\|
      label "after"
      EX
    index.calls.map(&.literal(0)).should eq(["\#{name}end\\\\", "end\\\\", "a\\\\|b", "end\\", "after"])
  end

  it "separates escaped markers and raw sigils from actual interpolations" do
    index = Noir::ElixirSourceIndex.parse(<<-'EX')
      label "literal\#{name}"
      label ~S|literal#{name}|
      label ~s|literal\#{name}|
      label "dynamic\\#{render(name)}"
      label ~s|dynamic#{render(name)}|
      EX
    marker = %q(literal#{name})
    index.calls.select(&.target.==("label")).map(&.literal(0)).should eq([marker, marker, marker, nil, nil])
    index.calls.select(&.target.==("render")).map(&.nested).should eq([true, true])
  end

  it "does not publish invalid UTF-8, surrogate codepoints or heredocs as simple literals" do
    index = Noir::ElixirSourceIndex.parse(<<-'EX')
      label "\xFF"
      label "\uD800"
      label "\u{110000}"
      label """
      indented
      """
      label '''
      indented
      '''
      label ~r|sample|
      EX
    index.calls.map(&.literal(0)).should eq([nil, nil, nil, nil, nil, nil])
  end
end

describe "Elixir block spans" do
  it "preserves UTF-8 source slices and visits direct declarations in order" do
    source = <<-EX
      defmodule Example do
        label "한글"
        section outer(inner()) do
          label "nested"
        end
        section :inline, do: label("마지막")
        finish()
      end
      EX
    index = Noir::ElixirSourceIndex.parse(source)
    declarations = [] of Noir::ElixirSourceIndex::Call
    index.each_child(index.calls.first) { |child| declarations << child }
    declarations.map(&.target).should eq(%w[label section section finish])
    declarations[1].body.should eq("do\n    label \"nested\"\n  end")
    declarations[2].body.should eq(%(label("마지막")))
    declarations[2].body_row.should eq(5)
    declarations[3].body.should be_empty
    children = [] of String
    index.each_child(declarations[1]) { |child| children << child.target }
    children.should eq(["label"])
  end

  it "does not borrow a matching call inside a zero-arity definition for its head" do
    index = Noir::ElixirSourceIndex.parse("def current, do: current() |> display()")
    index.head(index.calls.first).should be_nil
  end
end
