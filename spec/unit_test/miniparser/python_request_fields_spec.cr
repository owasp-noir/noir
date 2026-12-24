require "spec"
require "../../../src/miniparsers/python_request_fields"

private def request_fields(source : String)
  Noir::PythonRequestFields.extract(source, "request",
    {"args" => "query", "headers" => "header", "json" => "json", "json()" => "json"},
    {"get_header" => "header"})
end

describe "Python request field bindings" do
  it "follows aliases of request mappings" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      query = request.args
      copied = query
      return copied.get("q")
      PYTHON
  end

  it "stops following a mapping after reassignment" do
    request_fields(<<-PYTHON).should eq([{"before", "query"}])
      query = request.args
      query.get("before")
      query = {}
      query.get("local")
      PYTHON
  end

  it "does not apply future bindings to earlier reads" do
    request_fields(<<-PYTHON).should eq([{"after", "query"}])
      query = {}
      query.get("local")
      query = request.args
      query.get("after")
      PYTHON
  end

  it "orders bindings and reads on the same line" do
    request_fields(%q(query = request.args; query.get("q"); query = {}; query.get("local"))).should eq([{"q", "query"}])
  end

  it "reads the right hand side before replacing its receiver" do
    request_fields(%q(query = request.args; query = query.get("q"); query.get("local"))).should eq([{"q", "query"}])
  end

  it "keeps mapping aliases in their own function" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      def first():
          query = request.args
          return query.get("q")
      def second():
          return query.get("local")
      PYTHON
  end

  it "follows inherited aliases in nested functions" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      def first():
          query = request.args
          def nested():
              return query.get("q")
          return nested()
      PYTHON
  end

  it "lets nested parameters shadow inherited aliases" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      query = request.args
      def nested(query):
          return query.get("local")
      return query.get("q")
      PYTHON
  end

  it "evaluates parameter defaults in the enclosing scope" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      query = request.args
      def nested(query=query.get("q")):
          return query.get("local")
      PYTHON
  end

  it "keeps nested reassignments out of the enclosing scope" do
    request_fields(<<-PYTHON).should eq([{"X", "header"}, {"q", "query"}])
      query = request.args
      def nested():
          query = request.headers
          return query.get("X")
      return query.get("q")
      PYTHON
  end

  it "tracks request aliases without leaking their reassignments" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}, {"X", "header"}])
      req = request
      req.args.get("q")
      req = {}
      req.args.get("local")
      request.headers.get("X")
      PYTHON
  end

  it "reads each target of a chained mapping assignment" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}, {"page", "query"}])
      first = second = request.args
      return first.get("q"), second.get("page")
      PYTHON
  end

  it "keeps copies of aliases when the original is rebound" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      query = request.args
      copied = query
      query = {}
      return copied.get("q")
      PYTHON
  end

  it "normalizes await and parenthesized mapping receivers" do
    request_fields(<<-PYTHON).should eq([{"name", "json"}, {"q", "query"}])
      payload = (await request.json())
      query = ((request.args) or ({}))
      return payload["name"], query.get("q")
      PYTHON
  end

  it "does not turn mapping writes or deletes into inputs" do
    request_fields(<<-PYTHON).should eq([{"read", "query"}])
      request.args["written"] = "value"
      del request.args["deleted"]
      return request.args["read"]
      PYTHON
  end

  it "keeps reads used to compute a mapping write" do
    request_fields(%q(request.args[request.headers["X-Key"]] = request.args["value"])).should eq([{"X-Key", "header"}, {"value", "query"}])
  end

  it "keeps augmented assignments as reads" do
    request_fields(%q(request.args["count"] += 1)).should eq([{"count", "query"}])
  end

  it "ignores destructuring targets but reads their values" do
    request_fields(%q(request.args["written"], other = request.args["read"], 0)).should eq([{"read", "query"}])
  end

  it "follows an optional mapping through a copied alias" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      query = request.args or {}
      copied = query or {}
      return (copied or {}).get("q")
      PYTHON
  end

  it "keeps possible inputs when a conditional assignment may not run" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      query = request.args
      if clear:
          query = {}
      return query.get("q")
      PYTHON
  end

  it "keeps both possible mapping types after alternative branches" do
    request_fields(<<-PYTHON).should eq([{"key", "query"}, {"key", "header"}])
      if use_query:
          values = request.args
      else:
          values = request.headers
      return values.get("key")
      PYTHON
  end

  it "keeps a mapping binding when a loop may run zero times" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      query = request.args
      for item in items:
          query = {}
      return query.get("q")
      PYTHON
  end

  it "does not report response attributes on JSON objects as a body read" do
    Noir::PythonRequestFields.extract(%q(request.json_body = {}), "request", {"json_body" => "json"}).should be_empty
  end

  it "recognizes getter keys passed by keyword" do
    request_fields(%q(request.get_header(name="X-Key"))).should eq([{"X-Key", "header"}])
  end

  it "follows mapping factories with keyword options" do
    request_fields(<<-PYTHON).should eq([{"name", "json"}])
      payload = await request.json(loads=settings.json_decoder)
      return payload["name"]
      PYTHON
  end

  it "ignores factory-shaped examples in string membership checks" do
    request_fields(<<-PYTHON).should be_empty
      example = "docs.request.json()"
      options = "docs.request.json(loads=decoder)"
      return "name" in example or "other" in options or "inline" in "docs.request.json()"
      PYTHON
  end

  it "ignores strings and comments but reads f-string expressions" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      # request.args["comment"]
      text = 'request.args["literal"]'
      return f"value: {request.args['q']}"
      PYTHON
  end
end
