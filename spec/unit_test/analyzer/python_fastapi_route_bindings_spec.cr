require "../../spec_helper"
require "../../../src/analyzer/analyzers/python/fastapi"
require "file_utils"

private def fastapi_linked_endpoints(main : String, modules = {} of String => String)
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
  Analyzer::Python::FastAPI.new(options).analyze
ensure
  locator.try(&.clear_all)
  FileUtils.rm_rf(root) if root && Dir.exists?(root)
end

private def fastapi_linked_routes(main : String, modules = {} of String => String)
  fastapi_linked_endpoints(main, modules).map { |ep| "#{ep.method} #{ep.url}" }.sort!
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

describe "FastAPI factory registrations" do
  factory = <<-PY
    from fastapi import FastAPI, APIRouter
    class Routes(APIRouter):
        def __init__(self, prefix, read=True, write=True):
            super().__init__(prefix=prefix)
            if read:
                self.add_api_route("/items", read_items)
            if write:
                self.add_api_route("/items", save, methods=["POST"])
    def make(prefix, **options):
        app = FastAPI()
        app.include_router(Routes(prefix, **options))
        return app

    PY

  it "binds options at each call, including literal mappings and defaulted flags" do
    fastapi_linked_routes(factory + <<-PY).should eq(["GET /a/items", "GET /c/items", "POST /b/items", "POST /c/items"])
      flags = {"write": False}
      a = make("/a", **flags)
      b = make("/b", **{"read": False})
      c = make("/c")
      d = make("/d", read=False, write=False)
      PY
  end

  it "does not apply defaults through mutated options, an unknown splat or a shadow" do
    fastapi_linked_routes(factory + <<-PY).should be_empty
      flags = {"write": False}
      flags.update(config)
      make("/a", **flags)
      make("/b", **config)
      if False:
          make("/c")
      make = other
      make("/d", read=False)
      PY
  end

  it "uses caller-local flags and changes only the callee's own options" do
    calls = <<-PY
      flag = True
      def create():
          flag = False
          make("/a", write=flag)
          make("/b")
      PY
    fastapi_linked_routes(factory + calls).should eq(["GET /a/items", "GET /b/items", "POST /b/items"])
    ["options['read'] = False", "options.update(read=False)"].each do |write|
      modified = factory.sub("app = FastAPI()", "#{write}\n    app = FastAPI()")
      fastapi_linked_routes(modified + calls).should eq(["POST /b/items"])
    end
    popped = factory.sub("app = FastAPI()", "options.pop('write', None)\n    app = FastAPI()")
    fastapi_linked_routes(popped + calls).size.should eq(4)
  end

  it "does not report variadic closure placeholders as query parameters" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      import inspect
      from fastapi import FastAPI
      def make():
          async def endpoint(*args: str, **kwargs: str): pass
          endpoint.__signature__ = inspect.Signature(parameters)
          return endpoint
      app = FastAPI()
      app.add_api_route("/health", make())
      PY
    endpoints.size.should eq(1)
    endpoints.first.handler.try(&.name).should eq("endpoint")
    endpoints.first.params.should be_empty
  end

  it "keeps the exact returned handler and dependency closure for each verb" do
    files = {"deps.py" => <<-PY}
      from fastapi import Depends
      def paging():
          def page(skip: int=0, limit: int=5): pass
          return Depends(page)
      PY
    endpoints = fastapi_linked_endpoints(<<-PY, files)
      from fastapi import FastAPI, APIRouter, Header
      from deps import paging
      class Routes(APIRouter):
          def __init__(self):
              super().__init__(prefix="/items")
              self.paging = paging()
              self.bind(self.read(), methods=["GET"])
              self.bind(self.write(), methods=["PUT"])
          def bind(self, endpoint, **options):
              super().add_api_route("", endpoint, **options)
          def read(self):
              def route(page: dict = self.paging): pass
              return route
          def write(self):
              async def route(version: str = Header()): pass
              return route
      app = FastAPI()
      app.include_router(Routes())
      PY
    endpoints.size.should eq(2)
    read, write = endpoints.sort_by(&.method)
    read.handler.try(&.line).should eq(12)
    write.handler.try(&.line).should eq(15)
    read.params.map { |param| {param.name, param.param_type} }.sort!.should eq([{"limit", "query"}, {"skip", "query"}])
    write.params.map(&.param_type).should eq(["header"])
  end

  it "does not pick a closure when the factory can return something else" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, APIRouter
      class Routes(APIRouter):
          def __init__(self):
              super().__init__()
              self.add_api_route("/items", self.read())
          def read(self):
              def route(wrong: str): pass
              if mode: return other
              return route
      app = FastAPI()
      app.include_router(Routes())
      PY
    endpoints.map(&.url).should eq(["/items"])
    endpoints.first.params.should be_empty
    endpoints.first.handler.should be_nil
  end

  builder = <<-PY
    from dataclasses import dataclass, field, replace
    from fastapi import FastAPI
    @dataclass
    class Cases:
        owner: object
        roots: set
        cases: set = field(default_factory=set)
        def include(self, value):
            return {*self.cases, value}
        @property
        def list(self):
            return replace(self, cases=self.include("list"))
        @property
        def detail(self):
            return replace(self, cases=self.include("detail"))
        @property
        def reset(self):
            return replace(self, cases=set())
        def __call__(self, handler):
            for root in self.roots:
                for name in self.cases:
                    self.owner.register(handler, root, name)
            return handler
    @dataclass
    class Catalog:
        app: FastAPI = field(default_factory=FastAPI)
        @property
        def both(self):
            return Cases(self, {"one", "two"})
        def register(self, handler, root, name):
            self.app.add_api_route(f"/{root}/{name}", handler, methods=["POST"])
        def build(self):
            return configure(self.app)
    PY

  it "expands independent immutable decorator chains with reset and repeated choices" do
    endpoints = fastapi_linked_endpoints(<<-PY, {"builder.py" => builder})
      from fastapi import FastAPI
      from builder import Catalog
      app = FastAPI()
      b = Catalog(app=app)
      @b.both.list.reset.detail.detail
      def detail(q: str): pass
      @b.both.list
      def listing(page: int = 1): pass
      @b.both.unknown
      def ignored(wrong: str): pass
      PY
    endpoints.map(&.url).sort!.should eq(%w[/one/detail /one/list /two/detail /two/list])
    endpoints.each do |ep|
      ep.method.should eq("POST")
      ep.handler.try(&.path).try(&.ends_with?("main.py")).should be_true
      ep.params.map(&.name).should eq(ep.url.ends_with?("list") ? ["page"] : ["q"])
    end
  end

  it "requires a proven app field and respects a shadowed fixture provider" do
    source = <<-PY
      import pytest
      from builder import Catalog
      class Base:
          @pytest.fixture
          def catalog(self):
              return Catalog()
      class Example(Base):
          @pytest.fixture
          def app(self, catalog):
              @catalog.both.list.detail
              def items(): pass
              return catalog.build()
      PY
    fastapi_linked_routes(source, {"builder.py" => builder}).size.should eq(4)
    fastapi_linked_routes(source.sub("return Catalog()", "return other()"), {"builder.py" => builder}).should be_empty
    fastapi_linked_routes(source, {"builder.py" => builder.sub("default_factory=FastAPI", "default_factory=Other")}).should be_empty
  end
end

describe "FastAPI factory registrations" do
  it "projects a generated input model without exposing the primary key" do
    files = {"models.py" => <<-PY}
      from pydantic import create_model
      def project(source, key):
          fields = {f.name: (f.type_, ...) for f in source.__fields__.values() if f.name != key}
          return create_model(__model_name="Input", **fields)
      PY
    endpoints = fastapi_linked_endpoints(<<-PY, files)
      from fastapi import FastAPI, APIRouter
      from pydantic import BaseModel
      from models import project
      class Item(BaseModel):
          ident: int
          description: str
      class Routes(APIRouter):
          def __init__(self, schema):
              super().__init__()
              self.schema = schema
              self.key = self.key if hasattr(self, "key") else "ident"
              self.payload = project(self.schema, key=self.key)
              self.add_api_route("/items", self.create(), methods=["POST"])
          def create(self):
              def route(item: self.payload): pass
              return route
      app = FastAPI()
      app.include_router(Routes(Item))
      PY
    endpoints.size.should eq(1)
    endpoints.first.params.map { |p| {p.name, p.param_type} }.should eq([{"description", "json"}])
  end

  it "resolves a direct factory from its own file despite a same-named function in the caller" do
    files = {"handlers.py" => <<-PY}
      def make():
          async def route(search: str): pass
          return route
      PY
    endpoints = fastapi_linked_endpoints(<<-PY, files)
      from fastapi import FastAPI
      from handlers import make
      def route(incorrect: str): pass
      app = FastAPI()
      app.add_api_route("/search", endpoint=make())
      PY
    endpoints.size.should eq(1)
    endpoints.first.handler.try(&.path).try(&.ends_with?("handlers.py")).should be_true
    endpoints.first.params.map(&.name).should eq(["search"])
  end
end
