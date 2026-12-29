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

  it "expands closed option comprehensions and rejects escaped, filtered and sampled sources" do
    code = factory.sub("read=True, write=True", "read_route=True, write_route=True").sub("if read:", "if read_route:").sub("if write:", "if write_route:")
    fastapi_linked_routes(code + <<-PY).should eq(["GET /a/items", "POST /b/items"])
      class Flags:
          @staticmethod
          def names():
              return ["read"]
      flags = ["write"]
      make("/a", **{key + "_route": False for key in flags})
      names = Flags.names()
      options = {f"{r}_route": False for r in names}
      make("/b", **options)
      flags.append("read")
      make("/mutated", **{key + "_route": False for key in flags})
      make("/filtered", **{key + "_route": False for key in ["read"] if test(key)})
      make("/random", **{key + "_route": False for key in sample()})
      PY
  end

  it "uses a statically assigned inspect signature through a local alias" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from inspect import Parameter as P, Signature
      from fastapi import FastAPI, Header, Depends
      def dep(token: str = Header()): pass
      def make():
          args = [
              P("page", P.KEYWORD_ONLY, annotation=int, default=3),
              P(name="auth", kind=P.KEYWORD_ONLY, default=Depends(dep)),
          ]
          def endpoint(**kwargs): pass
          alias = endpoint
          alias.__signature__ = Signature(parameters=args)
          return endpoint
      app = FastAPI()
      app.add_api_route("/items", make())
      PY
    endpoints.first.params.map { |p| {p.name, p.param_type, p.value} }.sort!.should eq([{"page", "query", "3"}, {"token", "header", ""}])
  end

  it "resolves copied signatures only on the returned function" do
    code = <<-PY
      import inspect
      from fastapi import FastAPI
      def make():
          def original(size: int, lang: str = "en"): pass
          def wrapper(**kwargs): pass
          wrapper.__signature__ = inspect.signature(original)
          return wrapper
      app = FastAPI()
      app.add_api_route("/items", make())
      PY
    fastapi_linked_endpoints(code).first.params.map(&.name).should eq(["size", "lang"])
    fastapi_linked_endpoints(code.sub("wrapper.__", "other.__")).first.params.should be_empty
    fastapi_linked_endpoints(code.sub("wrapper.__", "if mode: wrapper.__")).first.params.should be_empty
    fastapi_linked_endpoints(code.sub("def original", "inspect = other\n    def original")).first.params.should be_empty
  end

  it "leaves ambiguous or mutated inspect parameter lists unresolved" do
    code = <<-PY
      import inspect
      from fastapi import FastAPI
      def make():
          args = [inspect.Parameter("q", inspect.Parameter.KEYWORD_ONLY, annotation=str)]
          args.extend(config)
          def endpoint(**kwargs): pass
          endpoint.__signature__ = inspect.Signature(args)
          return endpoint
      app = FastAPI()
      app.add_api_route("/items", make())
      PY
    fastapi_linked_endpoints(code).first.params.should be_empty
    fastapi_linked_endpoints(code.sub("args.extend(config)", "args[0] = other")).first.params.should be_empty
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

  page_builder = "from fastapi_pagination import Page, LimitOffsetPage, add_pagination\n" + builder.sub("class Catalog:", <<-PY).sub("methods=", "response_model=self.response(root), methods=").sub("configure(", "add_pagination(")
    class Catalog:
        left: type = Page
        right: type = LimitOffsetPage
        def response(self, root):
            kind = self.select(root)
            return kind[Row]
        def select(self, root):
            if root == "one":
                cls = self.left
            else:
                cls = self.right
            return cls
    PY
  page_consumer = <<-PY
    import pytest
    from builder import Catalog
    class Example:
        @pytest.fixture
        def catalog(self):
            return Catalog()
        @pytest.fixture
        def app(self, catalog):
            @catalog.both.list
            def items(): pass
            return catalog.build()
    PY

  it "uses the selected builder field only on apps returned with pagination" do
    file, source = page_builder, page_consumer
    endpoints = fastapi_linked_endpoints(source, {"builder.py" => file}).sort_by(&.url)
    endpoints.map { |ep| ep.params.map(&.name) }.should eq([%w[page size], %w[limit offset]])
    fastapi_linked_endpoints(source, {"builder.py" => file.sub("add_pagination(", "configure(")}).flat_map(&.params).should be_empty
  end

  it "resolves a runtime generic behind TYPE_CHECKING and clears only its page defaults" do
    file = "from wrappers import Wrap\n" + page_builder.sub("return cls", "if root == 'one':\n            cls = Wrap[cls]\n        return cls")
    wrapper = <<-PY
      from typing import TYPE_CHECKING
      from fastapi_pagination.customization import CustomizedPage, UseOptionalParams
      if TYPE_CHECKING:
          Wrap = Fake
      else:
          class Wrap:
              @classmethod
              def __class_getitem__(cls, value):
                  return CustomizedPage[value, UseOptionalParams()]
      PY
    modules = {"builder.py" => file, "wrappers.py" => wrapper}
    first, second = fastapi_linked_endpoints(page_consumer, modules).sort_by(&.url)
    first.params.map(&.name).should eq(%w[page size])
    first.params.all? { |p| p.value.empty? && p.required == false && p.schema.try(&.nullable) }.should be_true
    second.params.map(&.value).should eq(%w[50 0])
    [wrapper.sub("if TYPE_CHECKING:", "if setting:"), wrapper.sub("UseOptionalParams()", "unknown()")].each do |unknown|
      modules["wrappers.py"] = unknown
      fastapi_linked_endpoints(page_consumer, modules).sort_by(&.url).first.params.should be_empty
    end
  end

  it "applies only explicitly selected class overrides from a builder classmethod" do
    file = page_builder.sub("class Catalog:", <<-PY).sub("left: type", "_left_cls: type").sub("self.left", "self._left_cls")
      class Catalog:
          @classmethod
          def with_types(cls, **kwargs):
              return cls(**{f"_{k}_cls": v for k, v in kwargs.items() if v is not None})
      PY
    source = <<-PY
      from fastapi_pagination.cursor import CursorPage
      from fastapi_pagination.customization import CustomizedPage, UseQuotedCursor
      PY
    source += "\n" + page_consumer.sub("return Catalog()", "return Catalog.with_types(left=CustomizedPage[CursorPage, UseQuotedCursor(flag)])")
    endpoints = fastapi_linked_endpoints(source, {"builder.py" => file}).sort_by(&.url)
    endpoints.map { |ep| ep.params.map(&.name) }.should eq([%w[cursor size], %w[limit offset]])
    unknown = source.sub("UseQuotedCursor(flag)", "custom(flag)")
    fastapi_linked_endpoints(unknown, {"builder.py" => file}).sort_by(&.url).first.params.should be_empty
  end

  it "preserves the app on a model-only replacement and excludes injected fixture arguments" do
    proxy = <<-PY
      @dataclass
      class Classes:
          owner: object
          def update(self, **kwargs):
              return replace(self.owner, **{f"_{k}_cls": v for k, v in kwargs.items()})
      @dataclass
      class Catalog:
          _page_cls: type = Page
          _model_cls: type = Row
          @property
          def classes(self):
              return Classes(self)
      PY
    file = "from fastapi_pagination import Page\n" + builder.sub("@dataclass\nclass Catalog:", proxy)
    endpoints = fastapi_linked_endpoints(<<-PY, {"builder.py" => file})
      import pytest
      from fastapi import Depends
      from builder import Catalog
      @pytest.fixture
      def context(session, is_async):
          return build_context(session, is_async)
      class Example:
          @pytest.fixture
          def catalog(self):
              return Catalog()
          @pytest.fixture
          def app(self, catalog, context):
              catalog = catalog.classes.update(model=Other)
              @catalog.both.list
              def items(q: str, db=Depends(context)): pass
              return catalog.build()
      PY
    endpoints.map(&.url).sort!.should eq(%w[/one/list /two/list])
    endpoints.flat_map(&.params).map(&.name).should eq(%w[q q])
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

describe "FastAPI factory registrations" do
  it "keeps pagination dependencies scoped to the application and the response model" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI
      from fastapi_pagination import Page as Default, LimitOffsetPage, add_pagination as enable
      app = FastAPI()
      other = FastAPI()
      @app.get("/page", response_model=Default[str])
      @app.get("/offset", response_model=LimitOffsetPage[str])
      @other.get("/other", response_model=Default[str])
      def records(): pass
      @app.get("/typed")
      def typed(page: int = 7) -> Default[str]: pass
      @app.get("/ignored", response_model=None)
      def ignored() -> Default[str]: pass
      enable(app)
      PY
    endpoints.to_h { |ep| {ep.url, ep.params.map { |p| "#{p.name}=#{p.value}" }.sort!} }.should eq({
      "/page"    => %w[page=1 size=50],
      "/offset"  => %w[limit=50 offset=0],
      "/typed"   => %w[page=7 size=50],
      "/other"   => [] of String,
      "/ignored" => [] of String,
    })
  end

  it "follows pagination across nested router mounts without affecting siblings" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, APIRouter
      from fastapi_pagination import Page, add_pagination
      inner = APIRouter()
      outer = APIRouter()
      app = FastAPI()
      @inner.get("/items", response_model=Page[int])
      def items(): pass
      @app.get("/plain", response_model=Page[int])
      def plain(): pass
      outer.include_router(inner, prefix="/inner")
      app.include_router(outer, prefix="/outer")
      add_pagination(outer)
      PY
    endpoints.to_h { |ep| {ep.url, ep.params.map(&.name)} }.should eq({"/outer/inner/items" => %w[page size], "/plain" => [] of String})
  end

  it "requires an imported extension and a matching application binding" do
    code = <<-PY
      from fastapi import FastAPI
      from fastapi_pagination import Page, add_pagination
      app = FastAPI()
      @app.get("/page", response_model=Page[str])
      def listing(): pass
      add_pagination(app)
      PY
    ["add_pagination = noop", "app = FastAPI()"].each do |change|
      fastapi_linked_endpoints(code.sub("add_pagination(app)", "#{change}\nadd_pagination(app)")).flat_map(&.params).should be_empty
    end
    fastapi_linked_endpoints(code.sub("fastapi_pagination", "unrelated")).first.params.should be_empty
  end

  it "honors explicit cursor dependencies and customized page sizes" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, Depends
      from fastapi_pagination.api import pagination_ctx
      from fastapi_pagination.cursor import CursorPage
      from fastapi_pagination.customization import CustomizedPage, UseParamsFields
      Small = CustomizedPage[CursorPage, UseParamsFields(size=10)]
      app = FastAPI()
      @app.get("/items", dependencies=[Depends(pagination_ctx(Small[Row]))])
      def items(): pass
      PY
    endpoints.first.params.map { |p| {p.name, p.value, p.required} }.should eq([{"cursor", "", false}, {"size", "10", false}])
  end

  it "uses the custom page parameter model's input locations" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, Body, Header
      from pydantic import BaseModel
      from fastapi_pagination import add_pagination
      from fastapi_pagination.bases import AbstractPage, AbstractParams
      class Filters(BaseModel, AbstractParams):
          page: int = Body(1)
          size: int = Body(10)
          language: str = Header(alias="lang")
      class Results(AbstractPage[str]):
          __params_type__ = Filters
      app = FastAPI()
      @app.post("/items", response_model=Results)
      def items(): pass
      add_pagination(app)
      PY
    endpoints.first.params.map { |p| {p.name, p.param_type} }.sort!.should eq([{"lang", "header"}, {"page", "json"}, {"size", "json"}])
  end

  it "accepts conditional output options only when every branch preserves the query" do
    source = <<-PY
      from fastapi import FastAPI
      from fastapi_pagination import LimitOffsetPage, add_pagination
      from fastapi_pagination.customization import CustomizedPage
      from fastapi_pagination.links import UseLimitOffsetLinks as Body, UseLimitOffsetHeaderLinks as Header
      app = FastAPI()
      link = Body if flag else Header
      Model = CustomizedPage[LimitOffsetPage[int], link() if default else link(only_path=short)]
      @app.get("/items", response_model=Model)
      def read(): pass
      add_pagination(app)
      PY
    fastapi_linked_endpoints(source).first.params.map(&.name).should eq(%w[limit offset])
    fastapi_linked_endpoints(source.sub("else Header", "else missing")).first.params.should be_empty
    fastapi_linked_endpoints(source.sub("else link(", "else unknown(")).first.params.should be_empty
  end

  it "uses fastapi-utils cbv constructor inputs and excludes variadics and ClassVar" do
    source = <<-PY
      from fastapi import APIRouter, Query, Header
      from fastapi_utils.cbv import cbv as view
      from typing import ClassVar as Static
      router = APIRouter()
      @view(router)
      class Items:
          name: str = Query("all", alias="filter")
          ignored: Static[int] = 0
          def __init__(self, *args, region: str = Header(), **kwargs): pass
          @router.get("/items")
          def listing(self, q: str): pass
      PY
    endpoint = fastapi_linked_endpoints(source).first
    endpoint.params.map { |p| {p.name, p.param_type} }.sort!.should eq([{"filter", "query"}, {"q", "query"}, {"region", "header"}])
    fastapi_linked_endpoints(source.sub("fastapi_utils", "other")).first.params.map(&.name).should eq(["q"])
    fastapi_linked_endpoints(source.sub("@view(router)", "@view(other)")).first.params.map(&.name).should eq(["q"])
  end

  it "separates a same-named router fixture from a local router in another method" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      import pytest
      from fastapi import APIRouter
      class TestViews:
          @pytest.fixture
          def router(self):
              return APIRouter(prefix="/fixture")
          def test_a(self, router):
              class View:
                  @router.get("/items")
                  def listing(self): pass
          def test_b(self):
              router = APIRouter(prefix="/local")
              @router.get("/details")
              def details(): pass
      PY
    endpoints.map(&.url).sort!.should eq(%w[/fixture/items /local/details])
  end

  it "projects imported inherited schemas using the selected table key and resets defaults" do
    files = {"models.py" => <<-PY}
      from pydantic import BaseModel, create_model
      class Data(BaseModel):
          title: str = "generated"
      class Item(Data):
          slug: str
      def create(schema, key):
          fields = {f.name: (f.type_, ...) for f in schema.__fields__.values() if f.name != key}
          return create_model(__model_name="Input", **fields)
      PY
    code = <<-PY
      from fastapi import FastAPI, APIRouter
      from sqlalchemy import Table, Column, String
      from models import Item as Row, create
      class Routes(APIRouter):
          def __init__(self, schema, table):
              super().__init__()
              self.key = table.primary_key.columns.values()[0].name
              self.payload = create(schema, self.key)
              self.add_api_route("/items", self.create(), methods=["POST"])
          def create(self):
              def route(item: self.payload): pass
              return route
      app = FastAPI()
      table = Table("items", meta, Column("slug", String, primary_key=True))
      app.include_router(Routes(Row, table))
      PY
    decl = "class Record(Base):\n    slug = Column(String, primary_key=True)\ntable = Record"
    mapped = code.sub(/table = Table.+/, decl).sub("table.primary_key.columns.values()[0].name", "table.__table__.primary_key.columns.keys()[0]")
    [code, mapped].each do |source|
      endpoint = fastapi_linked_endpoints(source, files).first
      endpoint.params.map { |p| {p.name, p.value, p.required} }.should eq([{"title", "", true}])
      fastapi_linked_endpoints(source.sub("primary_key=True", "primary_key=flag"), files).first.params.map(&.name).should eq(["body"])
    end
    second = code.sub("primary_key=True))", "primary_key=True), Column('title', String, primary_key=True))")
    fastapi_linked_endpoints(second, files).first.params.map(&.name).should eq(["title"])
    reversed = mapped.sub("    slug = Column", "    title = Column(String, primary_key=True)\n    slug = Column")
    fastapi_linked_endpoints(reversed, files).first.params.map(&.name).should eq(["slug"])
    constraint = second.sub("Column('title', String, primary_key=True)", "PrimaryKeyConstraint('title', 'slug')")
    fastapi_linked_endpoints(constraint, files).first.params.map(&.name).should eq(["body"])
  end

  it "keeps Ormar input columns separate from metadata and unrelated constructors" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI
      import ormar as db
      class Item(db.Model):
          class Meta:
              table = "items"
          id = db.Integer(primary_key=True)
          label = db.String(max_length=128)
          factor = db.Float(nullable=True)
          ignored = other.String()
      app = FastAPI()
      @app.post("/items")
      def create(item: Item): pass
      PY
    endpoints.first.params.map { |p| {p.name, p.required} }.should eq([{"id", false}, {"label", true}, {"factor", false}])
  end
end

describe "FastAPI logging dependencies" do
  it "prefers handler and guard inputs in either order and isolates cached dependency uses" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      import logging
      from fastapi import Depends, FastAPI, Request, Security
      app = FastAPI()

      def observe(req: Request):
          logging.info(req.query_params.get("trace"))

      def validate(req: Request):
          if not req.query_params.get("trace"):
              raise ValueError()

      @app.get("/only", dependencies=[Depends(observe)])
      def only(): pass

      @app.get("/first", dependencies=[Depends(observe), Depends(validate)])
      def first(): pass

      @app.get("/last", dependencies=[Depends(validate), Depends(observe)])
      def last(): pass

      @app.get("/explicit", dependencies=[Depends(observe)])
      def explicit(trace: str): pass

      @app.get("/security", dependencies=[Security(observe)])
      def security(): pass

      @app.get("/value")
      def value(result=Depends(observe)): pass

      @app.get("/again", dependencies=[Depends(observe)])
      def again(): pass
      PY
    endpoints.size.should eq(7)
    endpoints.each do |endpoint|
      endpoint.params.map(&.name).should eq(["trace"])
      endpoint.params.first.logging_only?.should eq(endpoint.url.in?("/only", "/again"))
    end
  end

  it "distinguishes a persisted record from declared, nested and middleware inputs" do
    files = {
      "audit.py" => <<-PY,
        from models import AuditLog
        from fastapi import Depends, Request

        def check(req: Request):
            if not req.headers.get("token"):
                raise ValueError()
            return pool.session

        def make_audit():
            def save(req: Request, page: int, session=Depends(check)):
                data = {**req.query_params, **req.path_params}
                entry = AuditLog(event="read", trace=data.get("trace"))
                session.add(entry)
            return save
        PY
    }
    endpoints = fastapi_linked_endpoints(<<-PY, files)
      from fastapi import Depends, FastAPI, Request
      from audit import make_audit
      app = FastAPI()

      @app.middleware("http")
      async def middleware(req, call_next):
          print(req.headers.get("internal"))
          return await call_next(req)

      @app.get("/events", dependencies=[Depends(make_audit())])
      def events(req: Request):
          return req.headers.get("trace")
      PY
    endpoints.size.should eq(1)
    fields = endpoints.first.params.map { |param| {param.name, param.param_type, param.logging_only?} }
    fields.sort_by { |field| {field[0], field[1]} }.should eq([
      {"page", "query", false},
      {"token", "header", false},
      {"trace", "header", false},
      {"trace", "query", true},
    ])
  end
end

describe "FastAPI external column aliases" do
  filters = <<-PY
    from __future__ import annotations
    from typing import Annotated, TYPE_CHECKING
    from fastapi import Depends, Query
    from models import Item as I
    if TYPE_CHECKING:
        from sqlalchemy.sql import ColumnElement

    def make(col: ColumnElement, key=None):
        key = key or col.name
        marker = Query(alias=key, default=None) if flag else Query(alias=key)
        def read(value: str = marker): return value
        return read

    State = Annotated[str, Depends(make(I.state))]
    PY
  main = <<-PY
    from fastapi import FastAPI, Depends
    from filters import State, make
    from models import Item
    app = FastAPI()
    @app.get("/items")
    def items(state: State, owner=Depends(make(Item.owner)), custom=Depends(make(Item.custom, "client"))): pass
    PY

  it "marks matching query names while keeping explicit aliases independent" do
    fields = fastapi_linked_endpoints(main, {"filters.py" => filters}).first.params
    fields.map(&.name).sort!.should eq(%w[client owner state])
    fields.each do |field|
      field.param_type.should eq("query")
      field.tags.any? { |tag| tag.name == "conditional" && tag.tagger == "python_fastapi" }.should eq(field.name != "client")
    end
  end

  it "prefers a mapped name and stops at unknown columns on an available model" do
    model = <<-PY
      from sqlalchemy import Column, String
      class Item(Base):
          __tablename__ = "items"
          state = Column("status", String)
          owner = Column(dynamic(), String)
      PY
    fields = fastapi_linked_endpoints(main, {"filters.py" => filters, "models.py" => model}).first.params
    fields.map(&.name).sort!.should eq(%w[client status])
    fields.flat_map(&.tags).map(&.name).should_not contain("conditional")
  end

  it "does not infer through untyped arguments, unrelated markers or string transformations" do
    source = main.sub(%q(, custom=Depends(make(Item.custom, "client"))), "")
    variants = [
      filters.sub(": ColumnElement", ""),
      filters.sub("from sqlalchemy.sql", "from other"),
      filters.sub("if TYPE_CHECKING:", "if enabled:"),
      filters.sub("from fastapi import Depends, Query", "from fastapi import Depends\nfrom other import Query"),
      filters.gsub("alias=key", "alias=f'x_{key}'"),
      filters.gsub("Query", "Header"),
      filters.sub("    key = key", "    col = other\n    key = key"),
    ]
    variants.each do |modified|
      fastapi_linked_endpoints(source, {"filters.py" => modified}).first.params.should be_empty
    end
  end

  it "checks the marker and argument list on both arms before inferring a name" do
    ["Query(alias=key, **options)", "other.Query(alias=key)", "Query(validation_alias=key)"].each do |arm|
      modified = filters.sub("else Query(alias=key)", "else #{arm}")
      fields = fastapi_linked_endpoints(main, {"filters.py" => modified}).first.params
      fields.map(&.name).should eq(["client"])
    end
  end

  it "requires matching names, a known fallback and a handler argument" do
    source = <<-PY
      from fastapi import FastAPI, Depends, Security
      from filters import make
      from models import Item
      app = FastAPI()
      @app.get("/items", dependencies=[Depends(make(Item.audit))])
      def items(other=Depends(make(Item.owner)), state=Depends(make(Item.state, runtime())), token=Security(make(Item.token))): pass
      PY
    fastapi_linked_endpoints(source, {"filters.py" => filters}).first.params.should be_empty
  end
end

describe "FastAPI model and dependency inputs" do
  it "keeps the header conversion policy per use of a model" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, Header, Query
      from pydantic import BaseModel, Field
      from typing import Annotated
      class Common(BaseModel):
          if_modified_since: str
          user_id: str = Field(alias="X_Client")
          keep_me: str = Header(convert_underscores=False)
      app = FastAPI()
      @app.get("/default")
      def normal(data: Common = Header()): pass
      @app.get("/raw")
      def raw(data: Annotated[Common, Header(convert_underscores=False)]): pass
      @app.get("/query")
      def query(data: Common = Query()): pass
      PY
    endpoints.size.should eq(3)
    endpoints.each do |endpoint|
      names = endpoint.params.map(&.name).sort!
      names.should eq(["X_Client", endpoint.url == "/default" ? "if-modified-since" : "if_modified_since", "keep_me"])
      endpoint.params.map(&.param_type).uniq!.should eq([endpoint.url == "/query" ? "query" : "header"])
    end
  end

  it "replaces inherited aliases by attribute and excludes imported ClassVars" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      import typing
      from typing import Annotated, ClassVar as Static
      from fastapi import FastAPI
      from pydantic import BaseModel, Field
      class Parent(BaseModel):
          value: str = Field(alias="old")
          limit: int = Field(alias="oldLimit")
          unchanged: str
      class Child(Parent):
          value: Annotated[str, Field(validation_alias="client")]
          limit: int
          version: Static[int] = 1
          table: typing.ClassVar[str] = "items"
      app = FastAPI()
      @app.post("/items")
      def save(item: Child): pass
      PY
    endpoints.first.params.map(&.name).sort!.should eq(%w[client limit unchanged])
  end

  it "reads a verified dataclass from another module and skips its KW_ONLY sentinel" do
    files = {
      "models.py" => <<-PY,
        import dataclasses as dc
        @dc.dataclass
        class Base:
            name: str
        @dc.dataclass(kw_only=True)
        class Record(Base):
            marker: dc.KW_ONLY
            tags: list[str] = dc.field(default_factory=list)
        PY
    }
    endpoints = fastapi_linked_endpoints(<<-PY, files)
      from fastapi import FastAPI
      from models import Record
      app = FastAPI()
      @app.post("/items")
      def save(item: Record): pass
      PY
    fields = endpoints.first.params
    fields.map(&.name).sort!.should eq(%w[name tags])
    fields.find!(&.name.==("tags")).required.should be_false
  end

  it "does not expand a bare class with an unrelated decorator" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from other import dataclass
      from fastapi import FastAPI
      @dataclass
      class Item:  # (internal)
          internal: str
      app = FastAPI()
      @app.post("/items")
      def save(item: Item): pass
      PY
    endpoints.first.params.map(&.name).should eq(["body"])
  end

  it "reads an imported callable's bound signature without its constructor arguments" do
    files = {
      "filters.py" => <<-PY,
        from fastapi import Header
        class Filter:
            def __init__(self, settings: str): pass
            async def __call__(instance, x_filter: str = Header()): pass
        check = Filter("fixed")
        PY
    }
    endpoints = fastapi_linked_endpoints(<<-PY, files)
      from fastapi import FastAPI, Depends
      from filters import check as selected
      app = FastAPI()
      @app.get("/items")
      def items(result=Depends(selected)): pass
      PY
    endpoints.first.params.map(&.name).should eq(["x-filter"])
  end

  it "declines rebound and decorated callable instances" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, Depends
      class Filter:
          def __call__(self, hidden: str): pass
      class Other:
          @custom
          def __call__(self, private: str): pass
      first = Filter()
      first = replacement
      second = Other()
      app = FastAPI()
      @app.get("/items", dependencies=[Depends(first), Depends(second)])
      def items(): pass
      PY
    endpoints.first.params.should be_empty
  end

  it "scopes constructor dependencies to direct routes and deduplicates declared inputs" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, Depends, Header
      def verify(x_tenant: str = Header()): pass
      scoped = FastAPI(dependencies=[Depends(verify)])
      public = FastAPI()
      @scoped.get("/one")
      def one(x_tenant: str = Header()): pass
      @public.get("/two")
      def two(): pass
      def three(): pass
      scoped.add_api_route("/three", three, methods=["GET"])
      PY
    endpoints.size.should eq(3)
    endpoints.each do |endpoint|
      endpoint.params.map(&.name).should eq(endpoint.url == "/two" ? [] of String : ["x-tenant"])
    end
  end

  it "keeps instance lookup local to the evaluation site even across cache hits" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, Depends
      app = FastAPI()
      class Check:
          def __call__(self, limit: int): pass
      check = Check()
      @app.get("/normal")
      def normal(value=Depends(check)): pass
      def register(check):
          @app.get("/local")
          def local(value=Depends(check)): pass
      @app.get("/later")
      def later(value=Depends(late)): pass
      late = Check()
      PY
    endpoints.size.should eq(3)
    endpoints.each do |endpoint|
      endpoint.params.map(&.name).should eq(endpoint.url == "/normal" ? ["limit"] : [] of String)
    end
  end

  it "resolves named dependencies in the defining module and omits injected values" do
    files = {
      "deps.py" => <<-PY,
        from fastapi import Depends, Header
        def get_context(x_context: str = Header()): pass
        def missing(): pass
        Context = Depends(get_context)
        Empty = Depends(missing)
        PY
    }
    endpoints = fastapi_linked_endpoints(<<-PY, files)
      from fastapi import FastAPI, Depends
      from deps import Context as Config, Empty
      def get_context(wrong: int): pass
      def check(context=Config, injected=Empty): pass
      app = FastAPI(dependencies=[Depends(check)])
      @app.get("/items")
      def items(): pass
      PY
    endpoints.first.params.map(&.name).should eq(["x-context"])
  end

  it "ignores constructor markers from another library" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI
      from other import Depends
      def check(hidden: str): pass
      app = FastAPI(dependencies=[Depends(check)])
      @app.get("/items")
      def items(): pass
      PY
    endpoints.first.params.should be_empty
  end

  it "keeps nested FastAPI dependencies on their own include paths across files" do
    files = {
      "views.py" => <<-PY,
        from fastapi import APIRouter
        def check(wrong: int): pass
        leaf = APIRouter(prefix="/leaf")
        @leaf.get("/items")
        def items(): pass
        PY
      "group.py" => <<-PY,
        from fastapi import APIRouter, Cookie, Depends
        from views import leaf
        def check(locale: str = Cookie()): pass
        def query(page: int): pass
        group = APIRouter(dependencies=[Depends(query)])
        group.include_router(leaf, dependencies=[Depends(check)])
        PY
    }
    endpoints = fastapi_linked_endpoints(<<-PY, files)
      from fastapi import FastAPI, Header, Depends, Security
      from group import group
      from views import leaf
      def check(x_trace: str = Header()): pass
      def tenant(org: str): pass
      app = FastAPI(dependencies=[Depends(check)])
      app.include_router(group, prefix="/a/{org}", dependencies=[Security(tenant)])
      app.include_router(group, prefix="/b", dependencies=[Depends(tenant)])
      public = FastAPI()
      public.include_router(leaf, prefix="/c")
      PY
    endpoints.size.should eq(3)
    keys = endpoints.to_h { |ep| {ep.url, ep.params.map { |p| "#{p.param_type}:#{p.name}" }.sort!} }
    common = ["cookie:locale", "header:x-trace", "query:page"]
    keys["/a/{org}/leaf/items"].reject(&.starts_with?("path:")).should eq(common)
    keys["/b/leaf/items"].should eq((common + ["query:org"]).sort!)
    keys["/c/leaf/items"].should be_empty
  end

  it "stops FastAPI dependency inheritance at a mounted application" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import APIRouter, Depends, FastAPI
      def outer(hidden: int): pass
      def inner(visible: int): pass
      app = FastAPI(dependencies=[Depends(outer)])
      child = FastAPI(dependencies=[Depends(inner)])
      router = APIRouter()
      @router.get("/items")
      def items(): pass
      child.include_router(router)
      app.mount("/service", child)
      PY
    endpoints.map(&.url).should eq(["/service/items"])
    endpoints.first.params.map(&.name).should eq(["visible"])
  end

  it "combines FastAPI programmatic and included inputs once while ignoring unverified markers" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, APIRouter, Depends, Header
      import other
      def marker(x_code: str = Header()): pass
      def invalid(hidden: str): pass
      def handler(limit: int): pass
      app = FastAPI()
      router = APIRouter()
      router.add_api_route("/items", handler, dependencies=[Depends(marker)])
      app.include_router(router, prefix="/a", dependencies=[Depends(marker), other.Depends(invalid)])
      app.include_router(router, prefix="/b")
      PY
    endpoints.size.should eq(2)
    endpoints.each { |ep| ep.params.map(&.name).sort!.should eq(["limit", "x-code"]) }
  end

  it "selects the leftmost inherited FastAPI field unless the child overrides it" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI
      from pydantic import BaseModel, Field
      class Left(BaseModel):
          key: str = Field(alias="first")
          left: int
      class Right(BaseModel):
          key: str = Field(validation_alias="second")
          right: int
      class A(Left, Right):
          pass
      class B(Right, Left):
          pass
      class C(A):
          key: str = Field(alias="own")
      app = FastAPI()
      @app.post("/a")
      def a(item: A): pass
      @app.post("/b")
      def b(item: B): pass
      @app.post("/c")
      def c(item: C): pass
      PY
    endpoints.size.should eq(3)
    keys = {"/a" => "first", "/b" => "second", "/c" => "own"}
    endpoints.each { |ep| ep.params.map(&.name).sort!.should eq(["left", "right", keys[ep.url]].sort!) }
  end

  it "keeps inherited FastAPI aliases through a diamond and a dataclass annotation" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from dataclasses import dataclass
      from typing import ClassVar
      from fastapi import FastAPI
      from pydantic import BaseModel, Field
      class Base(BaseModel):
          key: str = Field(alias="base")
          label: str
      class Left(Base):
          pass
      class Right(Base):
          key: str = Field(alias="other")
      class Hidden(Base):
          key: ClassVar[int] = 0
      class Joined(Left, Right):
          pass
      class Removed(Hidden, Right):
          pass
      @dataclass
      class Record:
          key: str = Field(alias="record")
      @dataclass
      class Child(Record):
          key: str
      app = FastAPI()
      @app.post("/joined")
      def joined(item: Joined): pass
      @app.post("/hidden")
      def removed(item: Removed): pass
      @app.post("/child")
      def child(item: Child): pass
      PY
    endpoints.size.should eq(3)
    keys = endpoints.to_h { |ep| {ep.url, ep.params.map(&.name).sort!} }
    keys["/joined"].should eq(["base", "label"])
    keys["/hidden"].should eq(["label"])
    keys["/child"].should eq(["record"])
  end

  it "keeps a model named Request separate from FastAPI request reads" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI
      from pydantic import BaseModel
      class Request(BaseModel):
          page: int
      app = FastAPI()
      @app.post("/body")
      def save(data: Request):
          return data.page
      PY
    endpoints.first.params.map { |p| {p.name, p.param_type} }.should eq([{"page", "json"}])
  end

  it "resolves FastAPI dependency sequences at their original evaluation sites" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, Depends, Security, Header, Cookie
      app = FastAPI()
      def trace(x_tag: str = Header()): pass
      def user(sid: str = Cookie()): pass
      def page(limit: int): pass
      marker = Depends(trace)
      initial = [marker]
      extra = (Security(user),)
      items = [*initial]
      @app.get("/before", dependencies=items)
      def before(): pass
      items.extend(extra)
      items.append(Depends(page))
      @app.get("/after", dependencies=items + [*initial])
      def after(): pass
      @app.get("/again", dependencies=(*extra, marker))
      def again(): pass
      PY
    endpoints.size.should eq(3)
    names = endpoints.to_h { |ep| {ep.url, ep.params.map(&.name).sort!} }
    names["/before"].should eq(["x-tag"])
    names["/after"].should eq(["limit", "sid", "x-tag"])
    names["/again"].should eq(["sid", "x-tag"])
  end

  it "drops stale or uncertain FastAPI dependency entries but preserves independent inputs" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, Depends
      import other
      def previous(hidden: str): pass
      def current(visible: str): pass
      app = FastAPI()
      stale = [Depends(previous)]
      stale.clear()
      deleted = [Depends(previous)]
      del deleted[0]
      updated = [Depends(previous)]
      updated[0] = Depends(current)
      escaped = [Depends(previous)]
      mutate(escaped)
      choice = [Depends(previous)]
      if enabled:
          choice.append(Depends(current))
      fake = [other.Depends(previous)]
      @app.get("/items", dependencies=[*stale, *deleted, *updated, *escaped, *choice, *fake, Depends(current)])
      def items(): pass
      PY
    endpoints.first.params.map(&.name).should eq(["visible"])
  end

  it "isolates FastAPI router factory constructors by scope and include" do
    files = {
      "views.py" => <<-PY,
        from fastapi import APIRouter, Depends, Header
        def trace(x_trace: str = Header()): pass
        def private():
            deps = [Depends(trace)]
            router = APIRouter(dependencies=deps)
            @router.get("/items")
            def items(): pass
            return router
        def public(prefix):
            router = APIRouter(prefix=prefix)
            @router.get("/items")
            def items(): pass
            return router
        PY
    }
    endpoints = fastapi_linked_endpoints(<<-PY, files)
      from fastapi import FastAPI, Depends
      from views import private, public
      def trace(wrong: int): pass
      def page(limit: int): pass
      defaults = [Depends(page)]
      app = FastAPI()
      app.include_router(private(), prefix="/a", dependencies=defaults)
      app.include_router(private(), prefix="/b")
      app.include_router(public("/c"))
      PY
    endpoints.size.should eq(3)
    names = endpoints.to_h { |ep| {ep.url, ep.params.map(&.name).sort!} }
    names["/a/items"].should eq(["limit", "x-trace"])
    names["/b/items"].should eq(["x-trace"])
    names["/c/items"].should be_empty
  end

  it "resolves quoted FastAPI model references inside arrays without expanding cycles or literals" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from typing import Literal
      from fastapi import FastAPI
      from pydantic import BaseModel, Field
      class Item(BaseModel):
          count: int = Field(alias="n")
      class Group(BaseModel):
          items: list["Item"]
          child: "Item | None"
          parent: "Group"
          label: Literal["Item"]
      app = FastAPI()
      @app.post("/items")
      def save(body: Group): pass
      PY
    params = endpoints.first.params.to_h { |p| {p.name, p.schema} }
    params["items"].not_nil!.items.not_nil!.properties.not_nil!.map(&.name).should eq(["n"])
    params["child"].not_nil!.properties.not_nil!.map(&.name).should eq(["n"])
    params["parent"].should be_nil
    params["label"].not_nil!.enum_values.should eq(["Item"])
  end

  it "binds a named FastAPI marker to the function local to its app factory" do
    endpoints = fastapi_linked_endpoints(<<-PY)
      from fastapi import FastAPI, Depends, Header
      def check(wrong: int): pass
      def build_a():
          first = FastAPI()
          def check(x_name: str = Header()): pass
          marker = Depends(check)
          @first.get("/a", dependencies=[marker])
          def route(): pass
          return first
      def build_b():
          second = FastAPI()
          def check(page: int): pass
          marker = Depends(check)
          @second.get("/b", dependencies=[marker])
          def route(): pass
          return second
      PY
    endpoints.size.should eq(2)
    names = endpoints.to_h { |ep| {ep.url, ep.params.map(&.name)} }
    names["/a"].should eq(["x-name"])
    names["/b"].should eq(["page"])
  end
end
