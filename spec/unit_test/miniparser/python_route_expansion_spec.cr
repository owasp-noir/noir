require "spec"
require "../../../src/miniparsers/python_route_expansion"

private def expanded_paths(source : String)
  index = Noir::PythonSourceIndex.parse(source)
  Noir::PythonRouteExpansion.registrations(source, index).compact_map do |call|
    next unless call.receiver == "app" && call.name.in?("add_api_route", "get")
    call.argument(0, "path").try(&.literal)
  end.sort!
end

describe Noir::PythonRouteExpansion do
  it "keeps decimal formatting, escaped path parameters and negative steps" do
    expanded_paths(<<-PY).should eq(%w[/v/-01/{id} /v/001/{id} /v/003/{id}])
      from fastapi import FastAPI
      app = FastAPI()
      START = 3
      for n in range(START, -2, -2):
          app.add_api_route(f"/v/{n:03d}/{{id}}", handler)
      PY
  end

  it "keeps the prefix and child of each iteration paired through a local helper" do
    source = <<-PY
      from fastapi import APIRouter, FastAPI
      def register(api, root="/items"):
          for n in range(2):
              api.add_api_route(f"{root}/{n:02}", read, methods=["POST"])
      app = FastAPI()
      for g in range(2):
          router = APIRouter(prefix=f"/g{g}")
          register(router)
          app.include_router(router, prefix=f"/v{g}")
      PY
    expanded_paths(source).should eq(%w[/v0/g0/items/00 /v0/g0/items/01 /v1/g1/items/00 /v1/g1/items/01])
    index = Noir::PythonSourceIndex.parse(source)
    routes = Noir::PythonRouteExpansion.registrations(source, index).select(&.name.==("add_api_route"))
    routes.size.should eq(4)
    routes.each do |route|
      route.row.should eq(3)
      route.methods.should eq(["POST"])
      route.args[1].value.should eq("read")
    end
  end

  it "separates alternative layouts and resolves keyword helper arguments" do
    expanded_paths(<<-PY).should eq(%w[/api/00 /api/01 /api/{version}/00 /api/{version}/01])
      from fastapi import FastAPI, APIRouter
      def register(api, prefix=""):
          for i in range(2):
              api.add_api_route(f"{prefix}/{i:02}", read)
      def create(mode):
          app = FastAPI()
          base = "/api/{version}" if mode.startswith("dynamic") else "/api"
          if mode == "direct":
              register(app, prefix=base)
          elif mode in ("dynamic", "dynamic-alt"):
              router = APIRouter(prefix=base)
              register(router)
              app.include_router(router)
          return app
      instance = create(runtime)
      PY
  end

  it "keeps dynamic, shadowed, interrupted and excessive ranges unresolved" do
    ["range(runtime)", "range(0)", "range(0,2,0)", "range(10000000)"].each do |expr|
      expanded_paths(<<-PY).should be_empty
        app = FastAPI()
        for n in #{expr}:
            app.add_api_route(f"/v{n:02}", read)
        PY
    end
    expanded_paths(<<-PY).should be_empty
      app = FastAPI()
      def range(n): return []
      for n in range(2):
          app.add_api_route(f"/v{n}", read)
      PY
    expanded_paths(<<-PY).should be_empty
      app = FastAPI()
      for n in range(2):
          if blocked(n):
              continue
          @app.get(f"/route/{n}")
          def get(): pass
      PY
  end
end

describe Noir::PythonRouteExpansion do
  it "skips constant paths in empty loops and keeps shadowing local" do
    expanded_paths(<<-PY).should eq(%w[/fixed/03 /items/0 /items/1])
      app = FastAPI()
      def unrelated(range): pass
      for i in range(0):
          app.add_api_route("/ghost", handler)
      for i in range(3, 0):
          @app.get("/also-empty")
          def unused(): pass
      for i in range(2):
          @app.get(f"/items/{i}")
          def read(): pass
      VERSION = 3
      @app.get(f"/fixed/{VERSION:02}")
      def fixed(): pass
      PY
  end

  it "keeps helper-specific handlers and verbs and invalidates conditional counts" do
    source = <<-PY
      from fastapi import FastAPI
      def handle(): pass
      def register(target, verb, callback):
          for i in range(2):
              target.add_api_route(f"/v{i}", callback, methods=[verb])
      app = FastAPI()
      register(app, "PATCH", handle)
      register(app, "DELETE", handle)
      count = 3
      if runtime:
          count = 4
      for i in range(count):
          app.add_api_route(f"/unknown/{i}", handle)
      PY
    index = Noir::PythonSourceIndex.parse(source)
    calls = Noir::PythonRouteExpansion.registrations(source, index)
    routes = calls.select { |call| call.name == "add_api_route" && call.args.first.literal }
    routes.size.should eq(4)
    routes.map(&.methods.first).sort!.should eq(%w[DELETE DELETE PATCH PATCH])
    routes.map(&.args[1].value).uniq!.should eq(["handle"])
  end
end
