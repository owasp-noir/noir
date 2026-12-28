require "spec"
require "../../../src/miniparsers/python_source_index"

describe Noir::PythonSourceIndex do
  it "indexes declarations in source order without matching quoted definitions" do
    syntax = Noir::PythonSourceIndex.new(<<-PYTHON)
      example = """
      def handle(fake): pass
      """
      async def handle(real): pass
      def handle(other): pass
      PYTHON
    syntax.first_function_row("handle").should eq(3)
    syntax.first_function_row("missing").should be_nil
    syntax.functions.first.same?(syntax.function_rows[3]).should be_true
  end

  it "shares class methods across the row and scope indexes" do
    syntax = Noir::PythonSourceIndex.new("class C:\n    def handle(self): pass")
    syntax.methods_by_scope[0].first.same?(syntax.function_rows[1]).should be_true
    syntax.classes.first.same?(syntax.class_rows[0]).should be_true
  end

  it "links stacked decorators to their definition and separates same-line calls" do
    syntax = Noir::PythonSourceIndex.parse(<<-PYTHON)
      @api.route("/a", methods=["put", # methods=["FAKE"]
          "PATCH"], options=setup())
      @api.get("/b")
      async def handle(): pass
      app.mount("/a", a); app.mount("/b", b)
      PYTHON
    syntax.calls.map(&.definition_row).should eq([3, nil, 3, nil, nil])
    syntax.calls.first.methods.should eq(%w[PUT PATCH])
    syntax.calls.last.argument(0, "path").try(&.literal).should eq("/b")
    syntax.calls.last.column.should be > 0
  end

  it "distinguishes parameters, destructuring and dictionary reads from text" do
    syntax = Noir::PythonSourceIndex.parse(<<-PYTHON)
      app, rt = fast_app()
      def serve(a, /, *, token: str = Header(alias="x"), **kwargs) -> str:
          q = app.current_request.query_params or {}
          fake = 'q["fake"]'
          return (q or {}).get("sort"), kwargs['flag']
      PYTHON
    syntax.assignments.first.targets.should eq(%w[app rt])
    syntax.assignments[1].receiver.should eq("app.current_request.query_params")
    syntax.functions.first.params.map(&.name).should eq(%w[a token **kwargs])
    syntax.functions.first.params[1].default.should eq(%q(Header(alias="x")))
    syntax.functions.first.return_type.should eq("str")
    syntax.reads.map { |read| {read.receiver, read.key} }.should eq([{"q", "sort"}, {"kwargs", "flag"}])
  end

  it "links aliased imports, wrapped constructors, nested calls and annotations" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      from django.urls import path as route
      app = (
          FastAPI()
      )
      def init(app: FastAPI):
          app.mount("/v1", Router(prefix="/other"))
      routes = [route("a/", view), route("b/", view)]
      PYTHON
    index.imports.first.target.should eq("django.urls.path")
    index.imports.first.name.should eq("route")
    index.calls.first.binding.should eq("app")
    index.functions.first.params.first.type.should eq("FastAPI")
    index.calls[2].parent.should eq(1)
    index.calls[2].keyword("prefix").should eq(%q("/other"))
    index.calls[2].binding.should be_nil
    index.calls.last.scope.should be_nil
  end
end

require "../../../src/miniparsers/python_registration_extractor"

describe Noir::PythonRegistrationExtractor do
  it "preserves app scope and constructor aliases across line breaks" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      from fastapi import FastAPI as App
      app = (
          App()
      )
      def configure(server: App):
          router = APIRouter(prefix='/v1')
      hint = 'fake = FastAPI()'
      PYTHON
    instances = Noir::PythonRegistrationExtractor.instances(index, %w[FastAPI APIRouter], "fastapi", "FastAPI")
    instances.map(&.name).should eq(%w[app router server])
    instances.map(&.module_level).should eq([true, false, false])
  end

  it "recognizes FastAPI defining modules and aliases without accepting lookalike modules" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      from fastapi.routing import APIRouter as Routes
      from fastapi.applications import FastAPI as App
      import fastapi.routing as routing
      from fastapi.other import APIRouter as Other
      app = App()
      api = Routes(prefix="/api")
      files = routing.APIRouter()
      other = Other()
      unrelated = vendor.routing.APIRouter()
      def setup(server: App): pass
      PYTHON
    instances = Noir::PythonRegistrationExtractor.instances(index, %w[FastAPI APIRouter], "fastapi", "FastAPI")
    instances.map(&.name).should eq(%w[app api files server])
    instances.map(&.constructor).should eq(%w[FastAPI APIRouter APIRouter FastAPI])
  end

  it "resolves Django aliases and leaves nested inline URL lists for their own pass" do
    source = "from django.urls import path as route"
    fragment = "[route('a/', include([route('inner/', nested)])), route('b/', other)]"
    entries = Noir::PythonRegistrationExtractor.django_mappings(fragment, source)
    entries.map(&.call.args.first.value).should eq(["'a/'", "'b/'"])
  end
end

require "../../../src/miniparsers/python_request_fields"

describe Noir::PythonRequestFields do
  it "follows event aliases and optional mappings without matching quoted examples" do
    body = <<-PYTHON
      event = app.current_event
      query = event.query_params or {}
      # event.headers['bogus']
      text = 'event.json_body'
      return query.get("sort"), (event.headers or {})["flag"], event.get_header_value(name="X")
      PYTHON
    Noir::PythonRequestFields.extract(body, "current_event", {"query_params" => "query", "headers" => "header"},
      {"get_header_value" => "header"}).should eq([{"sort", "query"}, {"flag", "header"}, {"X", "header"}])
  end
end

describe Noir::PythonSourceIndex do
  it "separates main guards and positional indices from strings and slices" do
    syntax = Noir::PythonSourceIndex.parse(<<-PYTHON)
      fake = "print(sys.argv[3])"
      if __name__ == "__main__":
          cli(parents=[parent, # comment
            other], env=sys.argv[1], args=sys.argv[2:])
      PYTHON
    syntax.main_guard?.should be_true
    syntax.calls.first.args.first.elements.should eq(%w[parent other])
    syntax.indices.map(&.key).should eq(["1"])
  end
end

describe Noir::PythonSourceIndex do
  it "indexes only a single unconditional returned call per function scope" do
    syntax = Noir::PythonSourceIndex.parse(<<-PYTHON)
      def outer(path):
          def inner():
              return helper()
          return (make(path, extra=other()))
      def ambiguous():
          if enabled:
              return temporary()
          return fallback()
      def conditional():
          if enabled:
              return make("/unstable")
      def early():
          if disabled:
              return
          return make("/unstable")
      def wrapped():
          return make("/items").routes
      def string():
          return 'return fake()'
      PYTHON
    calls = syntax.functions.map { |fn| syntax.returned_call(fn.row).try(&.name) }
    calls.should eq(["make", "helper", nil, nil, nil, nil, nil])
  end
end

describe Noir::PythonSourceIndex do
  it "tracks reachable elif and else arms without leaking the guard to later calls" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      if False:
          skip()
      elif True:
          take()
      elif configured:
          never()
      else:
          never_again()
      if enabled:
          if True:
              maybe()
      else:
          fallback()
      done()
      PYTHON
    index.calls.map(&.branch.to_s).should eq(%w[Inactive Always Inactive Inactive Conditional Conditional Always])
  end
end
