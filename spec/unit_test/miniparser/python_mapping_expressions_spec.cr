require "spec"
require "../../../src/miniparsers/python_request_fields"

private def expression_fields(source : String)
  Noir::PythonRequestFields.extract(source, "request",
    {"args" => "query", "headers" => "header", "cookies" => "cookie", "json()" => "json"})
end

describe "Python mapping alternatives" do
  it "reads a key directly from both possible mappings" do
    expression_fields(%q((request.args if enabled else request.headers)["key"]))
      .should eq([{"key", "query"}, {"key", "header"}])
  end

  it "keeps aliases as alternatives at the read site" do
    expression_fields(<<-PYTHON).should eq([{"term", "query"}, {"term", "header"}])
      a = request.args
      b = request.headers
      (a if flag else b).get("term")
      PYTHON
  end

  it "follows nested choices across a named assignment" do
    expression_fields(<<-PYTHON).should eq([{"id", "query"}, {"id", "header"}, {"id", "cookie"}])
      options = request.args if use_query else request.headers if header else request.cookies
      options["id"]
      PYTHON
  end

  it "keeps both sides of a mapping fallback" do
    expression_fields(%q((request.args or request.headers).get("name")))
      .should eq([{"name", "query"}, {"name", "header"}])
  end

  it "reads a request mapping on the right of an unknown fallback" do
    expression_fields(%q(values = defaults or request.args; values["q"])).should eq([{"q", "query"}])
  end

  it "preserves nested fallbacks in evaluation order" do
    expression_fields(%q((request.args or request.cookies or request.headers)["key"]))
      .should eq([{"key", "query"}, {"key", "cookie"}, {"key", "header"}])
  end

  it "merges a guarded mapping with an empty fallback" do
    expression_fields(%q((enabled and request.args or {}).get("q"))).should eq([{"q", "query"}])
  end

  it "respects a truthy left operand of and" do
    expression_fields(%q((True and request.args).get("q"))).should eq([{"q", "query"}])
  end

  it "keeps an or fallback after a literal None" do
    expression_fields(%q((None or request.headers)["token"])).should eq([{"token", "header"}])
  end

  it "does not promote a dead qualified fallback" do
    expression_fields(%q((True or app.request.args).get("ghost"))).should be_empty
  end

  it "does not promote a skipped qualified and operand" do
    expression_fields(%q((False and app.request.headers)["ghost"])).should be_empty
  end

  it "does not turn an unrelated comparison into a mapping" do
    expression_fields(%q((local == app.request.args).get("ghost"))).should be_empty
  end

  it "does not treat a negated mapping as its operand" do
    expression_fields(%q((not app.request.args).get("ghost"))).should be_empty
  end

  it "retains both types for membership checks on an inline choice" do
    expression_fields(%q("flag" in (request.args if enabled else request.headers)))
      .should eq([{"flag", "query"}, {"flag", "header"}])
  end

  it "follows keys views of fallback mappings" do
    expression_fields(%q("flag" not in (request.args or request.headers).keys()))
      .should eq([{"flag", "query"}, {"flag", "header"}])
  end

  it "follows a copy of a conditional mapping" do
    expression_fields(%q(values = (request.args if flag else request.headers).copy(); values["key"]))
      .should eq([{"key", "query"}, {"key", "header"}])
  end

  it "keeps options on a dictionary conversion" do
    expression_fields(%q((request.args or request.headers).to_dict(flat=False)["key"]))
      .should eq([{"key", "query"}, {"key", "header"}])
  end

  it "does not promote the result of a conditional mapping lookup" do
    expression_fields(%q((request.args or request.headers).get("outer", {}).get("inner")))
      .should eq([{"outer", "query"}, {"outer", "header"}])
  end

  it "keeps request aliases through fallback but excludes copies of the request itself" do
    expression_fields(<<-PYTHON).should eq([{"term", "query"}])
      req = supplied or request
      req.args["term"]
      clone = (supplied or request).copy()
      clone.args["ghost"]
      PYTHON
  end

  it "recognizes an awaited mapping option with arguments" do
    expression_fields(<<-PYTHON).should eq([{"id", "json"}, {"id", "query"}])
      async def handler(request):
          return (await request.json(loads=decoder) if flag else request.args)["id"]
      PYTHON
  end

  it "deduplicates overlapping mapping choices" do
    expression_fields(%q((request.args or request.args or {}).get("q"))).should eq([{"q", "query"}])
  end

  it "retains copied bindings after reassignment" do
    expression_fields(<<-PYTHON).should eq([{"old", "query"}, {"old", "header"}])
      data = request.args
      previous = data or request.headers
      data = {}
      previous["old"]
      PYTHON
  end

  it "reads only the selected constant subexpression" do
    expression_fields(%q((request.args if enabled else request.cookies if False else request.headers)["id"]))
      .should eq([{"id", "query"}, {"id", "header"}])
  end

  it "keeps inner query reads when a fallback condition reads the request" do
    expression_fields(%q((request.args if request.cookies.get("mode") else {}).get("q"))).sort
      .should eq([{"mode", "cookie"}, {"q", "query"}])
  end

  it "ignores strings that describe mapping alternatives" do
    expression_fields(%q(text = "request.args or request.headers"; text.get("ghost"))).should be_empty
  end

  it "excludes the result of an unrelated factory" do
    expression_fields(%q(factory(request.args or request.headers).get("ghost"))).should be_empty
  end

  it "does not borrow options from another read at the same line" do
    expression_fields(%q((request.args or {}).copy(); other.get("ghost"); request.headers.get("X")))
      .should eq([{"X", "header"}])
  end

  it "allows an unknown branch to retain an unmodified request" do
    expression_fields(<<-PYTHON).should eq([{"q", "query"}])
      if enabled:
          request = other
      request.args["q"]
      PYTHON
  end

  it "isolates an elif guard assignment from preceding arms" do
    expression_fields(<<-PYTHON).should eq([{"first", "query"}, {"second", "header"}, {"final", "query"}, {"final", "header"}])
      values = request.args
      if flag:
          values["first"]
      elif (values := request.headers):
          values["second"]
      values["final"]
      PYTHON
  end

  it "keeps a distinct alias assigned on only one path" do
    expression_fields(<<-PYTHON).should eq([{"q", "query"}])
      if flag:
          values = request.args
      else:
          pass
      values.get("q")
      PYTHON
  end
end

describe "Python expression boundaries" do
  it "rejects the right side of an empty literal and" do
    expression_fields(%q(({} and request.args).get("ghost"))).should be_empty
  end

  it "excludes the right side of a nonempty literal or" do
    expression_fields(%q(({"local": 1} or request.args).get("ghost"))).should be_empty
  end

  it "does not guess whether a dictionary unpack yields any entries" do
    expression_fields(%q(({**other} or request.args).get("real"))).should eq([{"real", "query"}])
  end

  it "excludes unreachable getters after empty sequences" do
    expression_fields(<<-PYTHON).should be_empty
      [] and request.args.get("ghost")
      () and request.headers.get("ghost")
      PYTHON
  end

  it "keeps a possible right operand after an iterable unpack" do
    expression_fields(%q([*items] or request.args.get("real"))).should eq([{"real", "query"}])
  end

  it "honors zero and nonzero integer guards" do
    expression_fields(<<-PYTHON).should eq([{"term", "query"}])
      if 0:
          request.headers["dead"]
      values = request.args if 1 else request.headers
      values["term"]
      PYTHON
  end

  it "treats escaped, empty and concatenated constant strings by their value" do
    expression_fields(<<-'PYTHON').should eq([{"term", "query"}])
      "" and request.args.get("empty")
      "a" "b" or request.headers.get("nonempty")
      "\x00" and request.args.get("term")
      PYTHON
  end

  it "does not guess the truth of an interpolated string" do
    expression_fields(%q(f"{x}" or request.args.get("term"))).should eq([{"term", "query"}])
  end

  it "does not treat an alias's child as a second mapping" do
    expression_fields(%q((request.json().get("outer") or request.args)["key"]))
      .sort.should eq([{"key", "query"}, {"outer", "json"}])
  end

  it "keeps separate alternatives on the same line" do
    expression_fields(%q((request.args or request.cookies)["a"]; (request.headers or {})["b"]))
      .should eq([{"a", "query"}, {"a", "cookie"}, {"b", "header"}])
  end

  it "does not mutate the source index across different extractions" do
    syntax = Noir::PythonSourceIndex.parse(%q((request.args or request.headers)["key"]))
    {"query", "form", "query"}.each do |kind|
      Noir::PythonRequestFields.extract(syntax, "request", {"args" => kind}).should eq([{"key", kind}])
    end
  end

  it "preserves the special case of to_dict after a request copy" do
    expression_fields(%q((request.args or request.cookies).copy().to_dict(flat=False).get("q")))
      .should eq([{"q", "query"}, {"q", "cookie"}])
  end

  it "does not infer a mapping from a copy call with arguments" do
    expression_fields(%q((request.args or request.cookies).copy(local).get("ghost"))).should be_empty
  end

  it "keeps caller-provided mapping aliases local to a helper" do
    syntax = Noir::PythonSourceIndex.parse(<<-PYTHON)
      def helper(values):
          return (values or request.headers)["key"]
      PYTHON
    Noir::PythonRequestFields.extract(syntax, "request", {"headers" => "header"}, bindings: {"values" => "query"})
      .should eq([{"key", "query"}, {"key", "header"}])
  end
end

describe "Python read-only guards" do
  it "keeps reads in order while eliding redundant snapshots" do
    syntax = Noir::PythonSourceIndex.parse(<<-PYTHON)
      data = request.args
      if first:
          if second:
              data["q"]
      elif third:
          data.get("term")
      else:
          data["page"]
      PYTHON
    syntax.events.any?(&.kind.split?).should be_false
    Noir::PythonRequestFields.extract(syntax, "request", {"args" => "query"})
      .should eq([{"q", "query"}, {"term", "query"}, {"page", "query"}])
  end

  it "retains the outer write around a read-only decision" do
    expression_fields(<<-PYTHON).should eq([{"a", "header"}, {"b", "query"}])
      values = request.args
      if enabled:
          values = request.headers
          if other:
              values["a"]
      else:
          values["b"]
      PYTHON
  end

  it "retains an alias when the other arm deletes it" do
    expression_fields(<<-PYTHON).should eq([{"term", "query"}])
      values = request.args
      if enabled:
          del values
      else:
          values["term"]
      PYTHON
  end

  it "retains the effect of an assignment expression inside the guard" do
    expression_fields(<<-PYTHON).should eq([{"q", "query"}])
      if (data := request.args):
          data["q"]
      PYTHON
  end

  it "keeps an implicit mapping on the skipped path after a nested definition" do
    expression_fields(<<-PYTHON).should eq([{"term", "query"}])
      if enabled:
          def request():
              pass
      request.args["term"]
      PYTHON
  end
end
