require "../../spec_helper"
require "../../../src/analyzer/analyzers/python/fastapi"
require "file_utils"

private def fastapi_linked_routes(main : String, modules = {} of String => String)
  root = File.tempname("fastapi_linked")
  locator = CodeLocator.instance
  locator.clear_all
  modules.merge({"main.py" => main}).each do |name, body|
    path = File.join(root, name)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, body)
    locator.register_file(path, body)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  Analyzer::Python::FastAPI.new(options).analyze.map { |ep| "#{ep.method} #{ep.url}" }.sort!
ensure
  locator.try(&.clear_all)
  FileUtils.rm_rf(root) if root && Dir.exists?(root)
end

describe "FastAPI route bindings" do
  it "resolves a re-exported generic subclass and keeps each instance's options separate" do
    files = {
      "pkg/__init__.py" => "from .child import Routes",
      "pkg/child.py"    => <<-PY,
        from .base import Base
        class Routes(Base[Model]):
            def __init__(self, schema, **options):
                super().__init__(schema, **options)
        PY
      "pkg/base.py" => <<-PY,
        from fastapi import APIRouter
        class Base(APIRouter):
            root = "/"
            def __init__(self, schema, prefix=None, write=True):
                self.schema = schema
                prefix = str(prefix if prefix else self.schema.__name__).lower()
                prefix = self.root + prefix.strip("/")
                super().__init__(prefix=prefix)
                self.bind("", methods=["GET"])
                if write:
                    self.bind("/{id}", methods=["PUT","PATCH"])
            def bind(self, path, **kwargs):
                super().add_api_route(path, handler, **kwargs)
        PY
    }
    fastapi_linked_routes(<<-PY, files).should eq(["GET /api/item", "GET /v2", "PATCH /v2/{id}", "PUT /v2/{id}"])
      from fastapi import FastAPI
      from pkg import Routes as R
      class Item: pass
      app = FastAPI()
      first = R(Item, write=False)
      app.include_router(first, prefix="/api")
      app.include_router(R(Item, prefix="/V2/"))
      unused = R(Item, prefix="unused")
      PY
  end

  it "uses only called methods with the app passed to their own constructor" do
    fastapi_linked_routes(<<-PY).should eq(["DELETE /live"])
      from fastapi import FastAPI
      class Builder:
          def __init__(self, api):
              self.app = api
          def bind(self, path):
              self.app.add_api_route(path, handler, methods=["DELETE"])
          def unused(self):
              self.app.add_api_route("/wrong", handler)
      app = FastAPI()
      a = Builder(app)
      b = Builder(other)
      b.bind("/wrong")
      a.bind("/live")
      PY
  end

  it "follows an imported helper without calling a later shadow or an unselected branch" do
    files = {"routes.py" => <<-PY}
      def install(api, root):
          for i in range(2):
              api.add_api_route(f"{root}/{i}", handler, methods=["POST"])
      PY
    fastapi_linked_routes(<<-PY, files).should eq(["POST /api/v1/items/0", "POST /api/v1/items/1"])
      from fastapi import APIRouter, FastAPI
      from routes import install as add
      app = FastAPI()
      child = APIRouter(prefix="/v1")
      add(child, "/items")
      app.include_router(child, prefix="/api")
      if False:
          add(app, "/dead")
      add = another
      add(app, "/wrong")
      PY
  end

  it "leaves dynamic prefixes and unrelated super calls unexpanded" do
    fastapi_linked_routes(<<-PY).should be_empty
      from fastapi import APIRouter, FastAPI
      class External(Other):
          def __init__(self):
              super().add_api_route("/unrelated", handler)
      class Real(APIRouter):
          def __init__(self, prefix):
              super().__init__(prefix=prefix)
              self.add_api_route("/dynamic", handler)
      app = FastAPI()
      app.include_router(External())
      app.include_router(Real(config()))
      PY
  end
end

describe "FastAPI route bindings" do
  it "binds an explicit dataclass app, mapping keys and starred method lists" do
    files = {"pages.py" => <<-PY}
      from dataclasses import dataclass
      endings = {"normal": "", "extra": "details/"}
      @dataclass
      class Pages:
          app: FastAPI
          def path(self, name, case):
              return f"/{name}/{endings[case]}"
          def register(self, name, case, methods=("GET",)):
              self.app.add_api_route(path=self.path(name, case), endpoint=handler, methods=[*methods])
      PY
    fastapi_linked_routes(<<-PY, files).should eq(["GET /list/", "POST /items/details/", "PUT /items/details/"])
      from fastapi import FastAPI
      from pages import Pages
      app = FastAPI()
      pages = Pages(app=app)
      pages.register("list", "normal")
      pages.register("items", "extra", methods=["POST", "PUT"])
      pages.register("other", unknown)
      pages.register("other", "extra", methods=runtime)
      PY
  end

  it "uses local app factory components and known table names for default prefixes" do
    fastapi_linked_routes(<<-PY).should eq(["GET /rows/list", "GET /teams/list"])
      from fastapi import APIRouter, FastAPI
      from sqlalchemy import Table
      class Routes(APIRouter):
          def __init__(self, table, prefix=None):
              prefix = prefix if prefix else table.name
              super().__init__(prefix=f"/{prefix}")
              self.add_api_route("/list", handler)
      def setup():
          app = FastAPI()
          return app, connection
      def create():
          app, conn = setup()
          rows = Table("rows", metadata)
          app.include_router(Routes(rows))
          app.include_router(Routes(rows, prefix="teams"))
          app.include_router(Routes(dynamic))
          return app
      PY
  end

  it "keeps explicit decorator verbs on an awaited provider registration" do
    fastapi_linked_routes(<<-PY).should eq(["GET /in", "POST /in"])
      from fastapi import FastAPI
      class Provider:
          def __init__(self, path="/login"):
              self.path = path
          async def register(self, app):
              app.get(self.path)(self.read)
              app.post(self.path)(self.create)
      async def create():
          app = FastAPI()
          provider = Provider("/in")
          await provider.register(app)
          return app
      PY
  end
end
