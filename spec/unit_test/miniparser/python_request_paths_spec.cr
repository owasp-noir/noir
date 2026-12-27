require "spec"
require "../../../src/miniparsers/python_request_fields"

private def path_fields(source : String)
  Noir::PythonRequestFields.extract(source, "request",
    {"args" => "query", "headers" => "header", "cookies" => "cookie", "json()" => "json"},
    {"get_header" => "header"})
end

describe "Python request paths" do
  it "does not read an alias introduced only in the other arm" do
    path_fields(<<-PYTHON).should be_empty
      values = {}
      if enabled:
          values = request.args
      else:
          values.get("local")
      PYTHON
  end

  it "replaces the old mapping inside an arm" do
    path_fields(<<-PYTHON).should eq([{"token", "header"}])
      values = request.args
      if enabled:
          values = request.headers
          values["token"]
      PYTHON
  end

  it "drops a mapping overwritten on every path" do
    path_fields(<<-PYTHON).should be_empty
      values = request.args
      if enabled:
          values = {}
      else:
          values = fallback
      values.get("local")
      PYTHON
  end

  it "merges only the final binding of each path" do
    path_fields(<<-PYTHON).should eq([{"key", "query"}, {"key", "header"}])
      values = request.cookies
      if enabled:
          values = request.headers
          values = request.args
      else:
          values = request.headers
      values["key"]
      PYTHON
  end

  it "preserves the implicit reader on the skipped path" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      if enabled:
          request = other
          request.args["local"]
      request.args["term"]
      PYTHON
  end

  it "joins a nested branch before entering a sibling" do
    path_fields(<<-PYTHON).should eq([{"b", "header"}, {"b", "cookie"}, {"a", "query"}])
      values = request.args
      if outer:
          if inner:
              values = request.headers
          else:
              values = request.cookies
          values["b"]
      else:
          values["a"]
      PYTHON
  end

  it "evaluates elif tests on the unmatched path" do
    path_fields(<<-PYTHON).should eq([{"check", "query"}, {"end", "header"}, {"end", "cookie"}])
      values = request.args
      if first:
          values = request.headers
      elif values.get("check"):
          values = request.cookies
      else:
          values = {}
      values.get("end")
      PYTHON
  end

  it "does not add an unmatched path after an always-true elif" do
    path_fields(<<-PYTHON).should be_empty
      values = request.args
      if first:
          values = {}
      elif True:
          values = local
      else:
          values = request.headers
      values.get("local")
      PYTHON
  end

  it "keeps the skipped path if no elif matches" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      values = request.args
      if first:
          values = {}
      elif second:
          values = {}
      values.get("term")
      PYTHON
  end

  it "respects a branch-local import" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      values = request.args
      if enabled:
          import local as values
          values.get("local")
      values["term"]
      PYTHON
  end

  it "shadows an alias with a declaration in one arm" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      values = request.args
      if enabled:
          class values:
              pass
          values.get("local")
      else:
          values["term"]
      PYTHON
  end

  it "invalidates destructured names only inside their arm" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      values = request.args
      if enabled:
          values, other = pair
          values.get("local")
      values["term"]
      PYTHON
  end

  it "keeps a possible alias after a loop inside an arm" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      values = request.args
      if enabled:
          for item in items:
              values = {}
          values["term"]
      PYTHON
  end

  it "keeps a possible alias after a skipped boolean operand" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      values = request.args
      if enabled:
          clear and (values := {})
          values["term"]
      PYTHON
  end

  it "ignores statements after a function return" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      def handler(request):
          return request.args["term"]
          request.args["dead"]
      PYTHON
  end

  it "keeps exception constructor inputs and drops subsequent getters" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      def handler(request):
          raise ValueError(request.args["term"])
          request.get_header("dead")
      PYTHON
  end

  it "skips the rest of a loop block after continue or break" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      for item in items:
          continue
          request.args["dead"]
      for item in items:
          break
          request.args["dead"]
      request.args["term"]
      PYTHON
  end

  it "keeps finally reads on a returning path" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}, {"cleanup", "header"}])
      def handler(request):
          try:
              return request.args["term"]
              request.args["dead"]
          finally:
              request.headers["cleanup"]
      PYTHON
  end

  it "skips a false while condition's body but keeps its else" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      while False:
          request.args["dead"]
      else:
          request.args["term"]
      PYTHON
  end

  it "ignores a while loop with a negated constant" do
    path_fields(<<-PYTHON).should be_empty
      while not True:
          request.args["dead"]
      PYTHON
  end

  it "keeps reads from unknown while conditions and bodies" do
    path_fields(<<-PYTHON).should eq([{"next", "query"}, {"token", "header"}])
      while request.args.get("next"):
          request.headers["token"]
      PYTHON
  end

  it "recognizes membership through a keys view" do
    path_fields(%q("flag" in request.args.keys())).should eq([{"flag", "query"}])
  end

  it "recognizes negated membership through a keys view on a copy" do
    path_fields(%q("X-Test" not in request.headers.copy().keys())).should eq([{"X-Test", "header"}])
  end

  it "does not treat values, items or filtered views as keys" do
    path_fields(%q("x" in request.args.values() or "y" in request.args.items() or "z" in request.args.keys(1))).should be_empty
  end

  it "does not treat a tuple subscript as a literal string key" do
    path_fields(%q(request.args["tuple", 1], request.headers["one",])).should be_empty
  end

  it "retains literal reads nested inside a composite subscript" do
    path_fields(%q(request.args["tuple", request.headers["X"]])).should eq([{"X", "header"}])
  end

  it "preserves a single multiline key with comments" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      request.args[
          "term"  # a comment, with punctuation
      ]
      PYTHON
  end
end

describe "Python request branch exits" do
  it "drops the mapping of a returning arm at the join" do
    path_fields(<<-PYTHON).should eq([{"token", "header"}, {"page", "query"}])
      def handler(request):
          values = request.args
          if enabled:
              values = request.headers
              return values["token"]
          return values["page"]
      PYTHON
  end

  it "drops a raising else arm at the join" do
    path_fields(<<-PYTHON).should eq([{"message", "header"}, {"page", "query"}])
      def handler(request):
          if enabled:
              values = request.args
          else:
              values = request.headers
              raise ValueError(values["message"])
          return values["page"]
      PYTHON
  end

  it "drops statements after a complete chain of exits" do
    path_fields(<<-PYTHON).should be_empty
      def handler(request):
          if first:
              return
          elif second:
              raise Error()
          else:
              return None
          request.args["dead"]
      PYTHON
  end

  it "keeps a return inside an inner function local to it" do
    path_fields(<<-PYTHON).should eq([{"page", "query"}])
      def handler(request):
          def unused():
              return
          return request.args["page"]
      PYTHON
  end

  it "keeps the effects of an elif condition on the unmatched path" do
    path_fields(<<-PYTHON).should eq([{"a", "query"}, {"b", "header"}, {"c", "header"}])
      if first:
          values = request.args
          values["a"]
      elif (values := request.headers):
          values["b"]
      else:
          values["c"]
      PYTHON
  end

  it "continues after a skipped constant branch" do
    path_fields(<<-PYTHON).should eq([{"page", "query"}])
      def handler(request):
          if False:
              return request.headers["dead"]
          return request.args["page"]
      PYTHON
  end

  it "preserves lexical writes even when unreachable" do
    path_fields(<<-PYTHON).should be_empty
      values = request.args
      def inner():
          return values.get("local")
          values = {}
      PYTHON
  end

  it "merges a wide elif chain without changing the first two field types" do
    source = String.build do |io|
      io << "if first:\n    values = request.args\n"
      500.times { |i| io << "elif flag_#{i}:\n    values = request.headers\n" }
      io << "values.get('key')"
    end
    path_fields(source).should eq([{"key", "query"}, {"key", "header"}])
  end
end

describe "Python request path compatibility" do
  it "treats a handler body parsed by itself as one block" do
    path_fields(<<-PYTHON).should eq([{"page", "query"}])
      return request.args["page"]
      request.headers["dead"]
      PYTHON
  end

  it "preserves a direct factory return inside a guarded declaration" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      if enabled:
          def factory():
              path = "/live"
              return build(path)
      PYTHON
    index.returned_call(index.functions.first.row).try(&.name).should eq("build")
    index.assignments.first.conditional.should be_false
    index.calls.first.branch.conditional?.should be_true
  end

  it "preserves route uncertainty for assignments in an unknown arm" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      if enabled:
          alias = app
      PYTHON
    index.assignments.first.conditional.should be_true
  end

  it "resolves Unicode receivers without breaking the attribute boundary" do
    source = "원본 = 요청\nreturn 원본.args['검색'], 요청.headers['X']"
    Noir::PythonRequestFields.extract(source, "요청", {"args" => "query", "headers" => "header"})
      .should eq([{"검색", "query"}, {"X", "header"}])
  end

  it "requires a separator for qualified request names" do
    path_fields(%q(notrequest.args["local"], app.request.args["term"])).should eq([{"term", "query"}])
  end

  it "matches alias prefixes exactly" do
    path_fields(<<-PYTHON).should eq([{"term", "query"}])
      request_extra = other
      return request_extra.args["local"], request.args["term"]
      PYTHON
  end

  it "retains wrapped argument literals and skips comments" do
    path_fields(<<-PYTHON).should eq([{"page", "query"}, {"X", "header"}])
      request.args.get(
          # key
          ("page"),
          None,
      )
      request.get_header(name=("X"))
      PYTHON
  end

  it "limits branch state to the selected helper during forwarding" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      def helper(values):
          if enabled:
              def other():
                  if extra:
                      return values.get("unused")
              values = {}
              values.get("local")
          else:
              values["term"]
      PYTHON
    Noir::PythonRequestFields.extract(index, "request", {"args" => "query"}, bindings: {"values" => "query"})
      .should eq([{"term", "query"}])
  end
end
