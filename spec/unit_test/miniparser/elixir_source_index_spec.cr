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
