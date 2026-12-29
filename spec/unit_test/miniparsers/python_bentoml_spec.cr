require "spec"
require "../../../src/miniparsers/python_bentoml"

describe Noir::PythonBentoML do
  it "requires a service class, skips dynamic routes and recognizes root input" do
    source = <<-PY
      from bentoml import service, api
      class Other:
          @api
          def ignored(self): pass
      @service
      class Model:
          @api
          def __call__(self, data: bytes, /): pass
          @api(route=settings.url)
          def dynamic(self): pass
      PY
    apis = Noir::PythonBentoML.new(source).apis
    apis.map(&.path).should eq ["/"]
    apis.first.keys.should be_empty
  end

  it "binds legacy API decorators only to live Service assignments" do
    source = <<-PY
      import bentoml as b
      svc = b.Service("demo")
      @svc.api(input=image, output=text, route="read")
      def classify(image): pass
      svc = other
      @svc.api(input=image, output=text)
      def shadow(image): pass
      PY
    apis = Noir::PythonBentoML.new(source).apis
    apis.map(&.path).should eq ["/read"]
    apis.first.keys.should be_empty
  end

  it "uses the prefix and method route visible at declaration time" do
    source = <<-PY
      import bentoml
      PREFIX = "/api"
      @bentoml.service(path_prefix=PREFIX)
      class Service:
          NAME = "/query"
          @bentoml.api(route=NAME)
          def run(self): pass
          @bentoml.api(route=NAME())
          def unknown(self): pass
      PY
    Noir::PythonBentoML.new(source).apis.map(&.path).should eq ["/api/query"]
  end

  it "uses Python positional separators, ignoring lookalikes in strings and comments" do
    source = <<-PY
      import bentoml as b
      @b.service
      class Model:
          @b.api
          def run(self, x=", /)"): return x
          @b.api
          def data(self, y): return ", /)"
          @b.api
          def root(self, payload, # root input
                   /): pass
      PY
    apis = Noir::PythonBentoML.new(source).apis
    apis.map(&.keys).should eq [["x"], ["y"], [] of String]
  end

  it "reads signature keys when the input spec is explicitly None" do
    source = <<-PY
      import bentoml as b
      @b.service
      class Model:
          @b.api(input_spec=None)
          def sort(self, values): pass
          @b.api(input_spec=Custom)
          def predict(self, data): pass
      PY
    Noir::PythonBentoML.new(source).apis.map(&.keys).should eq [["values"], [] of String]
  end
end
