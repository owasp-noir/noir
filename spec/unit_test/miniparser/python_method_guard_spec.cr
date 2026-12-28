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
    "request.method == 'POST' or request.args['override']",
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

  {
    "verb = request.method\n    if verb == 'GET'"                                      => true,
    "verb = request.method\n    if 'POST' == verb"                                     => false,
    "verb = request.method.lower()\n    if verb.upper() == 'GET'"                      => true,
    "verb = request.method\n    if verb.lower() == 'get'"                              => true,
    "verb = request.method\n    if verb == 'get'"                                      => false,
    "verb = request.method\n    alias = verb\n    verb = 'POST'\n    if alias == verb" => false,
    "write = request.method == 'POST'\n    if write"                                   => false,
    "write = request.method == 'POST'\n    if not write"                               => true,
    "write = request.method == 'POST'\n    can = not write\n    if can"                => true,
    "verbs = ['POST', 'PUT']\n    if request.method in verbs"                          => false,
    "read = 'GET'\n    verbs = (read, 'HEAD')\n    if request.method in verbs"         => true,
    "verbs = {'GET'}\n    if request.method not in verbs"                              => false,
    "if request.method == 'POST' and enabled()"                                        => false,
    "if request.method == 'GET' or request.args['override']"                           => true,
  }.each do |code, expected|
    it "selects the reachable return for #{code.lines.last}" do
      result = specialize_method("def f():\n    #{code}: return first()\n    return second()")
      result.should contain(expected ? "first()" : "second()")
      result.should_not contain(expected ? "second()" : "first()")
    end
  end

  [
    "verb = request.args",
    "verb = unknown",
    "verb = user.method",
    "verb = request.method.strip()",
    "verb = get_method()",
    "verb, other = 'GET', 'POST'",
    "verb += 'X'",
    "del verb",
    "if enabled(): verb = 'POST'",
    "request.method = 'PUT'",
    "mutate(request)",
  ].each do |change|
    it "does not reuse the old binding after #{change}" do
      source = "def f():\n    verb = request.method\n    #{change}\n    if verb == 'GET': return first()\n    return second()"
      specialize_method(source).should eq(source)
    end
  end

  ["['GET', other]", "('GET', *other)", "['POST']\n    verbs.append('GET')", "['GET']\n    verbs[0] = 'POST'"].each do |group|
    it "keeps dynamic or changed groups intact for #{group}" do
      source = "def f():\n    verbs = #{group}\n    if request.method in verbs: return first()\n    return second()"
      specialize_method(source).should eq(source)
    end
  end

  it "does not carry assignments from a skipped suite" do
    source = <<-PY
      def f():
          verb = request.method
          if verb == "POST":
              read = verb == "GET"
          if read:
              return first()
          return second()
      PY
    result = specialize_method(source)
    result.should contain("if read:")
    result.should contain("second()")
  end

  it "preserves a right operand when it can be evaluated" do
    source = "def f():\n    verb = request.method\n    if verb == 'POST' or request.args['force']: return first()\n    return second()"
    specialize_method(source).should eq(source)
  end

  it "does not discard an unknown left operand even with a decisive right side" do
    source = "def f():\n    if request.args['force'] or request.method == 'GET': return first()\n    return second()"
    specialize_method(source).should eq(source)
  end

  it "retains an unresolved inner choice when the outer test is known" do
    source = "def f():\n    return a if request.method == 'POST' else b if enabled() else c"
    specialize_method(source).should contain("return b if enabled() else c")
  end

  it "keeps the selected multiline argument and the default on their original rows" do
    source = <<-PY
      def f():
          verb = request.method
          return request.args.get(
              "query" if verb == "GET"
              else "save", "default")
      PY
    get = specialize_method(source)
    get.lines[3].should contain("query")
    get.lines[4].should contain("default")
    get.should_not contain("save")
    post = specialize_method(source, "POST")
    post.should_not contain("query")
    post.lines[4].should contain("save")
    post.lines[4].should contain("default")
  end

  it "supports a method alias in a DRF action" do
    source = "def f(self, request):\n    verb = request.method\n    if verb == 'GET': return first()\n    return second()"
    specialize_method(source, request_argument: true).should_not contain("second()")
    specialize_method(source).should eq(source)
  end

  it "reads the previous binding on the right side of a reassignment" do
    source = "def f():\n    verb = request.method\n    verb = 'read' if verb == 'GET' else 'write'\n    return request.args[verb]"
    specialize_method(source).should contain("verb = 'read'\n")
  end

  it "removes a skipped request read inside a resolved flag" do
    source = "def f():\n    read = request.method == 'GET' or request.args['force']\n    if read: return first()\n    return second()"
    specialize_method(source).should_not contain("force")
    specialize_method(source, "POST").should eq(source)
  end
end
