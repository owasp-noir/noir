require "spec"
require "../../../src/miniparsers/python_request_fields"

private def flow_fields(source : String)
  Noir::PythonRequestFields.extract(source, "request",
    {"args" => "query", "headers" => "header", "json()" => "json"},
    {"get_header" => "header"})
end

describe "Python request control flow" do
  it "omits reads in an inactive branch" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      if False:
          request.args["ghost"]
          request.get_header("X-Ghost")
      return request.args["real"]
      PYTHON
  end

  it "does not introduce aliases from an inactive branch" do
    flow_fields(<<-PYTHON).should be_empty
      if False:
          values = request.args
      return values.get("ghost")
      PYTHON
  end

  it "lets a definite branch replace an alias" do
    flow_fields(<<-PYTHON).should be_empty
      values = request.args
      if True:
          values = {}
      return values.get("ghost")
      PYTHON
  end

  it "evaluates literal negation without guessing unknown conditions" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      if not True:
          request.args["ghost"]
      if not False:
          request.args["real"]
      PYTHON
  end

  it "skips unreachable short-circuit operands" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      False and request.args["and_ghost"]
      True or request.args["or_ghost"]
      True and request.args["real"]
      PYTHON
  end

  it "keeps a definite short-circuit reassignment" do
    flow_fields(<<-PYTHON).should be_empty
      values = request.args
      True and (values := {})
      return values.get("ghost")
      PYTHON
  end

  it "retains both mapping alternatives of an unknown conditional expression" do
    flow_fields(<<-PYTHON).should eq([{"key", "query"}, {"key", "header"}])
      values = request.args if enabled else request.headers
      return values.get("key")
      PYTHON
  end

  it "uses only the selected constant conditional value" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args if True else request.headers
      ignored = request.args if False else {}
      return values["real"], ignored.get("ghost")
      PYTHON
  end

  it "does not read an inactive conditional expression arm" do
    flow_fields(%q(return request.args["real"] if True else request.args["ghost"]))
      .should eq([{"real", "query"}])
  end

  it "does not carry aliases across augmented rebinding" do
    flow_fields(<<-PYTHON).should be_empty
      values = request.args
      values += local
      return values.get("ghost")
      PYTHON
  end

  it "invalidates aliases overwritten by an import" do
    flow_fields(<<-PYTHON).should be_empty
      values = request.args
      import local as values
      return values.get("ghost")
      PYTHON
  end

  it "invalidates deleted aliases after evaluating delete operands" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      del values[request.args["real"]]
      del values
      return values.get("ghost")
      PYTHON
  end

  it "binds function names after evaluating their defaults" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      def values(arg=values.get("real")):
          return arg
      return values.get("ghost")
      PYTHON
  end

  it "invalidates aliases overwritten by class declarations" do
    flow_fields(<<-PYTHON).should be_empty
      values = request.args
      class values:
          pass
      return values.get("ghost")
      PYTHON
  end

  it "treats later writes as local throughout a function" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      def inner():
          values.get("ghost")
          values = {}
      return values.get("real")
      PYTHON
  end

  it "lets a nested request parameter hide the outer request" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      def handler(request):
          def inner(request):
              return request.args["ghost"]
          return request.args["real"]
      PYTHON
  end

  it "does not use class attributes as a method closure" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      class Handler:
          values = request.headers
          def get(self):
              return values["real"]
      PYTHON
  end

  it "isolates lambda parameters and preserves free variables" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      hidden = lambda values: values.get("ghost")
      free = lambda: values.get("real")
      PYTHON
  end

  it "evaluates lambda defaults in the enclosing scope" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      local = lambda values=values.get("real"): values.get("ghost")
      PYTHON
  end

  it "hides a loop target inside its body" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      for values in items:
          values.get("ghost")
      return values.get("real")
      PYTHON
  end

  it "invalidates aliases bound by a context manager" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      with open(request.args["real"]) as values:
          values.get("ghost")
      PYTHON
  end

  it "hides exception targets inside handlers" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      try:
          values.get("real")
      except Error as values:
          values.get("ghost")
      PYTHON
  end

  it "invalidates every nested destructuring target" do
    flow_fields(<<-PYTHON).should be_empty
      values = request.args
      (other, (values, tail)) = data
      return values.get("ghost")
      PYTHON
  end

  it "isolates comprehension targets without leaking them outside" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      result = [values.get("ghost") for values in items]
      return values["real"]
      PYTHON
  end

  it "keeps helper extraction within the forwarded function scope" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      def helper(values):
          def unused():
              return request.get_header("X-Ghost")
          return values["real"]
      PYTHON
    Noir::PythonRequestFields.extract(index, "request", {"args" => "query"}, {"get_header" => "header"},
      bindings: {"values" => "query"}).should eq([{"real", "query"}])
  end

  it "keeps global declarations out of the function's local bindings" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      def inner():
          global values
          values["real"]
          values = {}
      PYTHON
  end

  it "keeps nonlocal declarations bound to their enclosing scope" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      def handler(request):
          values = request.args
          def inner():
              nonlocal values
              values["real"]
              values = {}
      PYTHON
  end

  it "evaluates a comprehension's first iterable outside its local scope" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}, {"after", "query"}])
      values = request.args
      result = [values.get("ghost") for values in values.get("real")]
      return values["after"]
      PYTHON
  end

  it "isolates generator and dictionary comprehension targets" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      gen = (values.get("ghost") for values in items)
      mapping = {key: values.get("ghost") for key, values in items}
      return values["real"]
      PYTHON
  end

  it "gives same-line lambdas distinct scopes" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      local = lambda values: values.get("ghost"); free = lambda: values.get("real")
      PYTHON
  end

  it "does not promote a lambda's request parameter to a framework request" do
    flow_fields(%q(local = lambda request: request.args["ghost"])).should be_empty
  end

  it "restores independent nested loop target bindings" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      values = request.args
      for item in items:
          for values in item:
              values.get("ghost")
      return values["real"]
      PYTHON
  end

  it "does not interpret delete targets or context-manager bindings as reads" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      del request.args["deleted"]
      with manager() as request.args["assigned"]:
          request.args["real"]
      PYTHON
  end

  it "ignores inactive body attributes and helper calls" do
    source = <<-PYTHON
      if False:
          request.json_body
          helper(request.json_body, ("ghost",))
      PYTHON
    helpers = [] of Noir::PythonSourceIndex::Call
    Noir::PythonRequestFields.extract(Noir::PythonSourceIndex.parse(source), "request", {"json_body" => "json"},
      json_helpers: helpers).should be_empty
    helpers.should be_empty
  end

  it "retains an implicit request after a loop that may run zero times" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      for request in items:
          request.args["ghost"]
      return request.args["real"]
      PYTHON
  end

  it "hides conditional context-manager targets only while they are bound" do
    flow_fields(<<-PYTHON).should eq([{"manager", "query"}, {"real", "query"}])
      values = request.args
      if enabled:
          with manager(values["manager"]) as values:
              values.get("ghost")
      return values["real"]
      PYTHON
  end

  it "binds comprehension named expressions in the enclosing function" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      def handler(request):
          result = [(values := request.args) for item in items]
          return values["real"]
      PYTHON
  end

  it "evaluates an escaping named expression against comprehension locals" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      def handler(request):
          values = request.args
          result = [(copied := values) for values in items]
          return copied.get("ghost"), values["real"]
      PYTHON
  end

  it "does not promote a keyword-rest parameter to a request object" do
    flow_fields(<<-PYTHON).should be_empty
      def helper(**request):
          return request.args["ghost"]
      PYTHON
  end

  it "does not promote a positional-rest parameter to a request object" do
    flow_fields(<<-PYTHON).should be_empty
      def helper(*request):
          return request.args["ghost"]
      PYTHON
  end

  it "lets a handler request parameter replace an unrelated module binding" do
    flow_fields(<<-PYTHON).should eq([{"real", "query"}])
      request = local
      def handler(request):
          return request.args["real"]
      PYTHON
  end
end

describe "Python request scope compatibility" do
  it "reads forwarded mappings inside the selected function's comprehension" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      def helper(values):
          return [values["real"] for item in items]
      PYTHON
    Noir::PythonRequestFields.extract(index, "request", {"args" => "query"},
      bindings: {"values" => "query"}).should eq([{"real", "query"}])
  end

  it "still hides comprehension targets during forwarded extraction" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      def helper(values):
          return [values["ghost"] for values in items]
      PYTHON
    Noir::PythonRequestFields.extract(index, "request", {"args" => "query"},
      bindings: {"values" => "query"}).should be_empty
  end

  it "merges a loop's zero-iteration binding before its else body" do
    source = <<-PYTHON
      values = request.args
      for values in items:
          pass
      else:
          values["real"]
      PYTHON
    Noir::PythonRequestFields.extract(source, "request", {"args" => "query"})
      .should eq([{"real", "query"}])
  end
end
