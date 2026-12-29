require "spec"
require "../../../src/miniparsers/python_dependency_factory"

private def bound_dependency(source : String, call : String, caller = "")
  factory = Noir::PythonDependencyFactory
  index = Noir::PythonSourceIndex.parse(source)
  invocation = factory.invocation("Depends(#{call})").not_nil!
  factory.bind(index, index.functions.first, invocation, Noir::PythonSourceIndex.parse(caller), Int32::MAX)
end

private def dependency_aliases(call : String, marker = "Query(alias=key)", caller = "")
  bound_dependency(<<-PYTHON, call, caller).not_nil!.aliases
    def make(key="fallback"):
        def read(value: str = #{marker}): return value
        return read
    PYTHON
end

describe Noir::PythonDependencyFactory do
  it "binds a positional string" do
    dependency_aliases("make('page')").should eq({"value" => "page"})
  end

  it "binds a keyword string" do
    dependency_aliases("make(key='limit')").should eq({"value" => "limit"})
  end

  it "uses the default only when the argument is omitted" do
    dependency_aliases("make()").should eq({"value" => "fallback"})
    dependency_aliases("make(unknown)").should be_empty
  end

  it "resolves a literal in the caller" do
    dependency_aliases("make(KEY)", caller: "KEY = 'client'").should eq({"value" => "client"})
  end

  it "keeps two uses of the same factory independent" do
    dependency_aliases("make('a')")["value"].should eq("a")
    dependency_aliases("make('b')")["value"].should eq("b")
  end

  it "preserves a constant alias over a different argument" do
    dependency_aliases("make('a')", "Cookie(alias='session')")["value"].should eq("session")
  end

  it "renders both bounds from a single string" do
    bound_dependency(<<-PYTHON, "make('time')").not_nil!.aliases.should eq({"a" => "time_min", "b" => "max_time"})
      def make(key):
          def read(a: int = Query(alias=f"{key}_min"), b: int = Query(alias=f'max_{key}')):
              return a, b
          return read
      PYTHON
  end

  it "does not interpret an f-string conversion" do
    dependency_aliases("make('name')", %q(Query(alias=f"{key!r}"))).should be_empty
  end

  it "does not guess a dynamic attribute name" do
    dependency_aliases("make(Model.field)", "Query(alias=key.name)").should be_empty
  end

  it "does not report the internal parameter when the alias is unknown" do
    bound_dependency(<<-PYTHON, "make(unknown)").not_nil!.params.map(&.name).should eq(["offset"])
      def make(key):
          def read(hidden: str = Query(alias=key), offset: int = 0): pass
          return read
      PYTHON
  end

  it "uses the enclosing assignment in effect at definition time" do
    bound_dependency(<<-PYTHON, "make('a')").not_nil!.aliases["x"].should eq("before")
      def make(key):
          key = "before"
          def read(x: str = Header(alias=key)): pass
          key = "after"
          return read
      PYTHON
  end

  it "captures a local marker before later writes" do
    bound_dependency(<<-PYTHON, "make('captured')").not_nil!.aliases["x"].should eq("captured")
      def make(key):
          marker = Query(alias=key)
          key = "too_late"
          def read(x: str = marker): pass
          return read
      PYTHON
  end

  it "keeps a common alias across conditional defaults" do
    bound_dependency(<<-PYTHON, "make('override')").not_nil!.aliases["x"].should eq("override")
      def make(key):
          key = key or other.name
          marker = Query(alias=key, default=1) if enabled else Query(alias=key, default=2)
          def read(x: int = marker): pass
          return read
      PYTHON
  end

  it "does not select one of two aliases" do
    bound_dependency(<<-PYTHON, "make('a')").not_nil!.params.should be_empty
      def make(key):
          marker = Query(alias=key) if enabled else Query(alias="other")
          def read(x: str = marker): pass
          return read
      PYTHON
  end

  it "does not merge different input locations" do
    bound_dependency(<<-PYTHON, "make('a')").not_nil!.params.should be_empty
      def make(key):
          marker = Query(alias=key) if enabled else Header(alias=key)
          def read(x: str = marker): pass
          return read
      PYTHON
  end

  it "ignores a function that is never returned" do
    bound_dependency(<<-PYTHON, "make()").not_nil!.params.map(&.name).should eq(["real"])
      def make():
          def decoy(ghost: str): pass
          def read(real: str): pass
          return read
      PYTHON
  end

  it "rejects a replacement binding after the definition" do
    bound_dependency(<<-PYTHON, "make()").should be_nil
      def make():
          def read(ghost: str): pass
          read = other
          return read
      PYTHON
  end

  it "rejects ambiguous returns" do
    bound_dependency(<<-PYTHON, "make()").should be_nil
      def make():
          def read(ghost: str): pass
          if enabled: return other
          return read
      PYTHON
  end

  it "does not call the returned function" do
    bound_dependency("def make():\n    def read(x: str): pass\n    return read()", "make()").should be_nil
  end

  it "does not bind a splat as a positional argument" do
    bound_dependency("def make(key):\n    def read(x: str): pass\n    return read", "make(*args)").should be_nil
  end

  it "does not pick a factory out of a dependency expression" do
    Noir::PythonDependencyFactory.invocation("Depends(make() if enabled else other)").should be_nil
    Noir::PythonDependencyFactory.invocation("Depends(other, use_cache=make())").should be_nil
  end

  it "locates an annotated security dependency by keyword" do
    call = Noir::PythonDependencyFactory.invocation("Annotated[str, Security(dependency=mod.make('t'), scopes=['a'])]").not_nil!
    call.marker.should eq("Security")
    call.target.should eq("mod.make")
  end

  it "separates constructor arguments from method arguments" do
    call = Noir::PythonDependencyFactory.invocation("Depends(Options(['a', 'b']).bind('sort'))").not_nil!
    call.target.should eq("Options")
    call.method.should eq("bind")
    call.call.args.first.literal.should eq("sort")
  end

  it "keeps the first argument of a static factory" do
    bound_dependency(<<-PYTHON, "Owner.build('term')").not_nil!.aliases["value"].should eq("term")
      class Owner:
          @staticmethod
          def build(key):
              def read(value: str = Query(alias=key)): return value
              return read
      PYTHON
  end

  it "skips only the implicit receiver of a class factory" do
    bound_dependency(<<-PYTHON, "Owner.build('session')").not_nil!.aliases["value"].should eq("session")
      class Owner:
          @classmethod
          def build(owner, key):
              def read(value: str = Cookie(alias=key)): return value
              return read
      PYTHON
  end

  it "declines to bind an unbound instance method" do
    bound_dependency(<<-PYTHON, "Owner.build('term')").should be_nil
      class Owner:
          def build(self, key):
              def read(value: str = Query(alias=key)): return value
              return read
      PYTHON
  end
end

describe Noir::PythonDependencyFactory do
  it "shares only marker syntax between invocations and bounds retained expressions" do
    factory = Noir::PythonDependencyFactory
    cache = Noir::PythonDependencyFactory::MarkerCache.new
    make = ->(suffix : String, key : String) do
      index = Noir::PythonSourceIndex.new(<<-PY)
        def make(key):
            def read(value: str = Query(alias=key, description="#{suffix}")): pass
            return read
        PY
      invocation = factory.invocation("Depends(make('#{key}'))").not_nil!
      factory.bind(index, index.functions.first, invocation, index, Int32::MAX, markers: cache).not_nil!.aliases["value"]
    end
    make.call("same", "first").should eq("first")
    make.call("same", "second").should eq("second")
    make.call("a" * 1024, "long").should eq("long")
    cache.size.should eq(1)
    128.times { |i| make.call(i.to_s, "next").should eq("next") }
    cache.size.should eq(128)
    make.call("same", "last").should eq("last")
  end
end
