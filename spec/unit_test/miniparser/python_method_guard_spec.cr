require "spec"
require "../../../src/miniparsers/python_method_guard"

private def specialize_method(source : String, method = "GET", *, request_argument = false)
  lines = Noir::PythonMethodGuard.lines_for(source.lines, method, request_argument: request_argument)
  lines.size.should eq(source.lines.size)
  result = lines.join('\n')
  Noir::TreeSitter.parse_python(result) { |root| Noir::TreeSitter.node_has_error?(root).should be_false }
  result
end

describe Noir::PythonMethodGuard do
  it "selects literal alternatives and keeps the original row" do
    source = <<-PY
      def f():
          match request.method:
              case "POST":
                  return post()
              case "GET" | "HEAD":
                  return read()
              case _:
                  return other()
          return unreachable()
      PY
    result = specialize_method(source)
    result.lines[5].should contain("read()")
    result.should_not contain("post()")
    result.should_not contain("other()")
    result.should_not contain("unreachable()")
  end

  {
    "request.method == 'GET'"                              => true,
    "'GET' == request.method"                              => true,
    "request.method == 'get'"                              => false,
    "request.method != 'GET'"                              => false,
    "'PUT' != request.method"                              => true,
    "request.method in ['PUT', 'GET']"                     => true,
    "request.method not in {'GET', 'HEAD'}"                => false,
    "request.method.lower() in ('get',)"                   => true,
    "request.method.upper() == 'GET'"                      => true,
    "not (request.method in ('PUT', 'POST'))"              => true,
    "request.method == 'POST' or request.method == 'GET'"  => true,
    "request.method != 'POST' and request.method != 'GET'" => false,
  }.each do |test, expected|
    it "evaluates #{test} for an inline suite" do
      result = specialize_method("def f():\n    if #{test}: return first()\n    return second()")
      result.should contain(expected ? "first()" : "second()")
      result.should_not contain(expected ? "second()" : "first()")
    end
  end

  [
    "request.method in METHODS",
    "request.method in ('POST', dynamic)",
    "request.method in 'GET'",
    "'GET' in request.method",
    "request.method == 'GET' == other",
    "request.method == 'GET' and enabled()",
    "request.method == 'GET' or request.args['override']",
    "request.method == f'{verb}'",
    "other.request.method == 'GET'",
    "request.method.casefold() == 'get'",
  ].each do |test|
    it "preserves unsupported predicate #{test}" do
      source = "def f():\n    if #{test}: return first()\n    return second()"
      specialize_method(source).should eq(source)
    end
  end

  [
    "request = other",
    "request.method = 'POST'",
    "change(request)",
    "if enabled(): request = other",
    "for request in others: pass",
    "with context() as request: pass",
  ].each do |statement|
    it "stops after #{statement}" do
      source = "def f():\n    #{statement}\n    if request.method == 'GET': return first()\n    return second()"
      specialize_method(source).should eq(source)
    end
  end

  it "honors DRF's request argument while protecting a shadowed proxy" do
    source = "def f(self, request):\n    if request.method == 'GET': return first()\n    return second()"
    specialize_method(source).should eq(source)
    specialize_method(source, request_argument: true).should_not contain("second()")
    wrong = source.sub("self, request", "self, value, request")
    specialize_method(wrong, request_argument: true).should eq(wrong)
  end

  it "keeps fallthrough after a non-returning branch" do
    source = <<-PY
      def f():
          "Method dispatch"
          if request.method == "GET":
              data = request.args
          else:
              data = request.cookies
          return data["value"]
      PY
    result = specialize_method(source)
    result.should contain("data = request.args")
    result.should contain("return data")
    result.should_not contain("cookies")
  end

  it "keeps a shared tail after an unknown nested path" do
    source = <<-PY
      def f():
          if request.method == "GET":
              if enabled():
                  return first()
          else:
              return other()
          return second()
      PY
    result = specialize_method(source)
    result.should contain("first()")
    result.should contain("second()")
    result.should_not contain("other()")
  end

  it "drops unreachable reads following a direct return after a call" do
    source = <<-PY
      def f():
          if request.method == "GET":
              value = read()
              return value
          return other()
      PY
    specialize_method(source).should_not contain("other()")
  end

  it "keeps the next guard intact after a possible mutation in a selected branch" do
    source = <<-PY
      def f():
          if request.method == "GET":
              change(request)
          if request.method == "GET":
              return first()
          return second()
      PY
    result = specialize_method(source)
    result.should contain("first()")
    result.should contain("second()")
  end

  it "retains the tail when no case matches" do
    source = "def f():\n    match request.method:\n        case 'POST': return change()\n    return read()"
    result = specialize_method(source)
    result.should contain("read()")
    result.should_not contain("change()")
  end

  ["'GET' if enabled()", "verb", "Methods.GET", "'GET', 'POST'"].each do |pattern|
    it "keeps unsupported pattern #{pattern}" do
      source = "def f():\n    match request.method:\n        case #{pattern}: return first()\n    return fallback()"
      specialize_method(source).should eq(source)
    end
  end

  it "preserves UTF-8 offsets in a tuple" do
    source = <<-PY
      def f():
          return ("雪", "read" if request.method == "GET" else "write", 2)
      PY
    specialize_method(source).should contain(%q(return ("雪", "read", 2)))
  end

  it "leaves a tuple subject intact" do
    source = "def f():\n    match request.method,:\n        case 'GET': return first()\n    return second()"
    specialize_method(source).should eq(source)
  end

  it "stops before later arguments after a possible mutation" do
    source = "def f():\n    return f(change(request), a if request.method == 'GET' else b)"
    specialize_method(source).should eq(source)
  end

  it "respects expression-local shadowing" do
    ["lambda request: a if request.method == 'GET' else b", "[a if request.method == 'GET' else b for request in rows]"].each do |value|
      source = "def f():\n    return #{value}"
      specialize_method(source).should eq(source)
    end
  end
end
