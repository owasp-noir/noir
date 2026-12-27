require "spec"
require "../../../src/miniparsers/aiohttp_app_graph"

describe "Python aiohttp graph expression scopes" do
  it "keeps module routes when a lambda closes over a module object" do
    source = <<-PYTHON
      from aiohttp import web
      app = web.Application()
      setup = lambda: app.router.add_get("/inside", handler)
      app.router.add_get("/health", handler)
      PYTHON
    syntax = Noir::PythonSourceIndex.parse(source)
    entry = Noir::AiohttpAppGraph::Source.new(syntax, Noir::PythonNameUses.new(source),
      {} of String => Tuple(String, String), {} of String => Array(String))
    graph = Noir::AiohttpAppGraph.new({"app.py" => entry}) { |_, _| }
    call = syntax.calls.last
    graph.prefixes("app.py", call, call.receiver, "app").should eq([""])
  end

  it "keeps module routes when a comprehension introduces a local target" do
    source = <<-PYTHON
      from aiohttp import web
      app = web.Application()
      result = [item.configure() for item in items]
      app.router.add_get("/health", handler)
      PYTHON
    syntax = Noir::PythonSourceIndex.parse(source)
    entry = Noir::AiohttpAppGraph::Source.new(syntax, Noir::PythonNameUses.new(source),
      {} of String => Tuple(String, String), {} of String => Array(String))
    graph = Noir::AiohttpAppGraph.new({"app.py" => entry}) { |_, _| }
    call = syntax.calls.last
    graph.prefixes("app.py", call, call.receiver, "app").should eq([""])
  end
end
