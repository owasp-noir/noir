require "spec"
require "../../../src/miniparsers/python_factory_call"

private def lines_of(source : String) : Array(String)
  source.split("\n")
end

describe Noir::PythonFactoryCall do
  describe ".parse_call" do
    it "reads the callee and arguments of a whole call" do
      call = Noir::PythonFactoryCall.parse_call(%(make_router("/v2", tags=["a"])))
      call.should_not be_nil
      call.not_nil!.callee.should eq("make_router")
      call.not_nil!.args.should eq(%("/v2", tags=["a"]))
    end

    it "reads a call through a module and ignores parentheses in strings" do
      call = Noir::PythonFactoryCall.parse_call("factory.build(\")(\")")
      call.not_nil!.callee.should eq("factory.build")
      call.not_nil!.args.should eq("\")(\"")
    end

    it "rejects an expression that continues past the call" do
      Noir::PythonFactoryCall.parse_call(%(make_router("/v2").router)).should be_nil
      Noir::PythonFactoryCall.parse_call("router").should be_nil
    end
  end

  describe ".function_span" do
    it "spans the body of the named function, signature excluded" do
      lines = lines_of(<<-PY)
        def other():
            pass

        def make(
            prefix: str,
        ) -> APIRouter:
            router = APIRouter(prefix=prefix)

            return router

        x = 1
        PY
      def_line, body = Noir::PythonFactoryCall.function_span(lines, "make").not_nil!
      def_line.should eq(3)
      lines[body.begin].should contain("router = APIRouter")
      lines[body.end].should eq("x = 1")
    end

    it "is nil for a function the source does not define" do
      Noir::PythonFactoryCall.function_span(lines_of("def make():\n    pass"), "other").should be_nil
    end
  end

  describe ".owned_ranges" do
    source = <<-PY
      router = APIRouter()

      def make_users(prefix):
          router = APIRouter(prefix=prefix)

          @router.get("/list")
          def users_list():
              return {}

          def helper():
              router = APIRouter()
              return router

          return router

      def make_orders(prefix):
          router = APIRouter(prefix=prefix)
          return router

      def uses_global():
          return router.routes
      PY
    lines = lines_of(source)
    covered = ->(ranges : Array(Range(Int32, Int32)), line : Int32) { ranges.any?(&.includes?(line)) }

    it "cuts nested functions that bind the name out of a function body" do
      _, body = Noir::PythonFactoryCall.function_span(lines, "make_users").not_nil!
      owned = Noir::PythonFactoryCall.owned_ranges(lines, body, "router")
      covered.call(owned, 5).should be_true   # @router.get("/list")
      covered.call(owned, 6).should be_true   # def users_list (does not bind router)
      covered.call(owned, 10).should be_false # helper's own router
      covered.call(owned, 13).should be_true  # return router
    end

    it "gives the module scope of a name without the functions that rebind it" do
      owned = Noir::PythonFactoryCall.owned_ranges(lines, 0...lines.size, "router")
      covered.call(owned, 0).should be_true   # module-level router
      covered.call(owned, 3).should be_false  # make_users' local
      covered.call(owned, 16).should be_false # make_orders' local
      covered.call(owned, 20).should be_true  # uses_global reads the module router
    end

    it "keeps the whole body when nothing rebinds the name" do
      _, body = Noir::PythonFactoryCall.function_span(lines, "make_orders").not_nil!
      Noir::PythonFactoryCall.owned_ranges(lines, body, "orders").should eq([body])
    end
  end

  describe ".rebound_in_function?" do
    it "detects an indented assignment of the name" do
      Noir::PythonFactoryCall.rebound_in_function?("def f():\n    router: APIRouter = APIRouter()", "router").should be_true
      Noir::PythonFactoryCall.rebound_in_function?("router = APIRouter()\ndef f():\n    if router == x:\n        pass", "router").should be_false
      Noir::PythonFactoryCall.rebound_in_function?("def f():\n    routers = []", "router").should be_false
    end
  end

  describe ".returned_names" do
    it "lists bare names returned in a range" do
      lines = lines_of("def f():\n    return router  # built\n    return make()\n    return api")
      Noir::PythonFactoryCall.returned_names(lines, 1...4).should eq(["router", "api"])
    end
  end
end
