require "spec"
require "../../../src/miniparsers/python_request_fields"

private def request_fields(source : String)
  Noir::PythonRequestFields.extract(source, "request",
    {"args" => "query", "headers" => "header", "json" => "json", "json()" => "json"},
    {"get_header" => "header"})
end

describe "Python request field bindings" do
  it "captures forwarded argument types at each call site" do
    source = Noir::PythonSourceIndex.parse(<<-PYTHON)
      def handler():
          values = request.args
          parse(None, values)
          values = {}
          parse(None, values)
          parse(data=request.json)
      PYTHON
    forwarded = Noir::PythonRequestFields::Forwarded.new
    Noir::PythonRequestFields.extract(source, "request", {"args" => "query", "json" => "json"}, forwarded: forwarded)
    forwarded.should eq({0 => {1 => "query"}, 2 => {0 => "json"}})
  end

  it "keeps bindings local to a single invocation of the same parser" do
    source = Noir::PythonSourceIndex.parse(<<-PYTHON)
      def parse(values):
          return values.get("term")
      PYTHON
    attrs = {"args" => "query"}
    {"query", "json"}.each do |kind|
      fields = Noir::PythonRequestFields.extract(source, "request", attrs, bindings: {"values" => kind})
      fields.should eq([{"term", kind}])
    end
    Noir::PythonRequestFields.extract(source, "request", attrs).should be_empty
  end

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

describe "Python request mapping expressions" do
  it "does not promote a factory's nested result to the entire request" do
    request_fields(<<-PYTHON).should eq([{"profile", "json"}])
      profile = request.json().get("profile")
      return profile.get("name"), request.json().get("profile").get("email")
      PYTHON
  end

  it "does not follow unrelated calls after a JSON factory with options" do
    request_fields(<<-PYTHON).should eq([{"config", "json"}])
      config = request.json(loads=json.loads).get("config", {})
      return "debug" in config
      PYTHON
  end

  it "accepts a parenthesized request and multiline attribute access" do
    request_fields(<<-PYTHON).should eq([{"X", "header"}, {"q", "query"}])
      headers = (request).headers
      return headers["X"], (request
                            .args.get("q"))
      PYTHON
  end

  it "keeps factory options containing nested calls and closing parentheses" do
    request_fields(<<-PYTHON).should eq([{"id", "json"}])
      data = request.json(loads=decoder(")", opts.value))
      return data["id"]
      PYTHON
  end

  it "follows a shallow copy independently of the original binding" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}, {"X", "header"}])
      values = request.args
      backup = values.copy()
      values = {}
      return backup.get("q"), request.headers.copy()["X"], values.get("local")
      PYTHON
  end

  it "does not promote copied request objects or local mappings" do
    request_fields(<<-PYTHON).should be_empty
      data = request.copy()
      other = local.copy()
      return data.get("local"), data.args.get("ignored"), other.get("local")
      PYTHON
  end

  it "does not leak a JSON body marker to unrelated frameworks" do
    request_fields(%q(request.json_body)).should be_empty
  end

  it "does not treat calling a body property as reading a body" do
    Noir::PythonRequestFields.extract(%q(request.json_body()), "request", {"json_body" => "json"}).should be_empty
  end

  it "preserves the configured body fallback and prefers named JSON fields" do
    attrs = {"json_body" => "json"}
    Noir::PythonRequestFields.extract(%q(request.json_body), "request", attrs).should eq([{"body", "json"}])
    Noir::PythonRequestFields.extract(%q(request.json_body.get("id")), "request", attrs).should eq([{"id", "json"}])
  end

  it "distinguishes a plain alias from the shadowing kwargs parameter" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      options = request.args
      def inner(**options):
          return options.get("local")
      return options.get("q")
      PYTHON
  end

  it "tracks a named expression in evaluation order" do
    request_fields(<<-PYTHON).should eq([{"first", "query"}, {"next", "query"}])
      return (values := request.args).get("first"), values["next"]
      PYTHON
  end

  it "updates a named expression after its own right hand side" do
    request_fields(<<-PYTHON).should eq([{"key", "query"}])
      values = request.args
      return (values := values.get("key")), values.get("local")
      PYTHON
  end

  it "keeps conditional bindings when a short-circuit operand may be skipped" do
    request_fields(<<-PYTHON).should eq([{"q", "query"}])
      values = request.args
      enabled and (values := {})
      return values["q"]
      PYTHON
  end

  it "recognizes additional literal mapping operations" do
    request_fields(<<-PYTHON).should eq([{"name", "json"}, {"q", "query"}])
      return request.json.setdefault("name", ""), request.args.__contains__("q")
      PYTHON
  end

  it "never reads computed keys or treats string examples as factories" do
    request_fields(<<-PYTHON).should be_empty
      return request.args.get(key), request.args[f"{name}"], "x" in 'request.json().copy()'
      PYTHON
  end

  it "does not promote relative URLs to request objects" do
    source = <<-PYTHON
      req = request
      url = req.rel_url
      return url.headers.get("local"), url["ignored"], url.query.get("q")
      PYTHON
    Noir::PythonRequestFields.extract(source, "request", {"headers" => "header", "rel_url.query" => "query"}).should eq([{"q", "query"}])
  end

  it "respects request rebinding for relative URL query fields" do
    source = <<-PYTHON
      original = request.rel_url
      request = other
      return original.query["q"], request.rel_url.query["ignored"]
      PYTHON
    Noir::PythonRequestFields.extract(source, "request", {"rel_url.query" => "query"}).should eq([{"q", "query"}])
  end

  it "keeps relative URL alternatives across conditional rebinding" do
    source = <<-PYTHON
      url = self.request.rel_url
      if enabled:
          url = self.request.headers
      return url.query["q"], url.get("X")
      PYTHON
    Noir::PythonRequestFields.extract(source, "self.request", {"headers" => "header", "rel_url.query" => "query"})
      .should eq([{"q", "query"}, {"X", "header"}])
  end

  it "keeps raw and adjacent string keys but ignores bytes and formatted keys" do
    request_fields(<<-PYTHON).should eq([{"user_id", "query"}, {"검색", "query"}])
      return request.args[r"user" "_id"], request.args["검색"], request.args[B"bytes"], request.args[Fr"{key}"]
      PYTHON
  end

  it "separates literal and dynamic arguments across a single call" do
    call = Noir::PythonSourceIndex.parse(%q(send("one", value, key="two", other=dynamic))).calls.first
    call.args.map(&.literal).should eq(["one", nil, "two", nil])
    call.args.map(&.keyword).should eq([nil, nil, "key", "other"])
  end
end

describe "Python decoded request fields" do
  attrs = {"json.loads()" => "json", "get_json()" => "json", "args" => "query", "form" => "form"}

  it "requires the decoded input itself to come from the request" do
    source = <<-PYTHON
      a = json.loads(example, object_hook=request.data)
      b = json.loads("request.data")
      c = other.loads(request.data)
      d = json.loads(request.database)
      return a["hook"], b["text"], c["other"], d["prefix"]
      PYTHON
    Noir::PythonRequestFields.extract(source, "request", attrs).should be_empty
  end

  it "uses the keyword payload even when decoder options come first" do
    source = <<-PYTHON
      payload = json.loads(cls=Custom, s=(await request.get_data(cache=False)))
      return payload.get("label")
      PYTHON
    Noir::PythonRequestFields.extract(source, "request", attrs).should eq([{"label", "json"}])
  end

  it "keeps the original request alias but respects a new local receiver" do
    source = <<-PYTHON
      req = request
      request = local
      return json.loads(req.data)["real"], json.loads(request.data)["fake"]
      PYTHON
    Noir::PythonRequestFields.extract(source, "request", attrs).should eq([{"real", "json"}])
  end

  it "keeps JSON decoding opt-in" do
    request_fields(%q(json.loads(request.data)["key"])).should be_empty
  end

  it "keeps the outer key when a decoded JSON child is read" do
    source = %q(item = json.loads(request.data).get("user"); return item["name"])
    Noir::PythonRequestFields.extract(source, "request", attrs).should eq([{"user", "json"}])
  end

  it "tracks only helper calls that receive a live body at the call site" do
    syntax = Noir::PythonSourceIndex.parse(<<-PYTHON)
      data = {}
      before(data, ("internal",))
      data = request.get_json()
      during(data, ("real",))
      data = {}
      after(data, ("internal",))
      direct(request.get_json(force=True), ("other",))
      PYTHON
    helpers = [] of Noir::PythonSourceIndex::Call
    Noir::PythonRequestFields.extract(syntax, "request", attrs, json_helpers: helpers).should be_empty
    helpers.map(&.callee).should eq(%w[during direct])
  end

  it "tracks conditional helper input without retaining it across extractions" do
    syntax = Noir::PythonSourceIndex.parse(<<-PYTHON)
      data = request.form
      if enabled:
          data = request.get_json()
      project(data, ("label",))
      PYTHON
    helpers = [] of Noir::PythonSourceIndex::Call
    Noir::PythonRequestFields.extract(syntax, "request", attrs, json_helpers: helpers)
    helpers.map(&.callee).should eq(["project"])
    helpers.clear
    Noir::PythonRequestFields.extract(syntax, "unrelated", attrs, json_helpers: helpers)
    helpers.should be_empty
  end

  it "preserves keys through a conversion and ignores later reads on the result of get" do
    source = <<-PYTHON
      values = request.form.copy().to_dict(flat=False)
      child = values.get("first")
      return child.get("inner"), request.args.to_dict()["second"]
      PYTHON
    Noir::PythonRequestFields.extract(source, "request", attrs).should eq([{"first", "form"}, {"second", "query"}])
  end
end

describe "Python request literal accuracy" do
  it "decodes text escapes exactly once, preserving raw strings and unknown escapes" do
    source = <<-'PYTHON'
      return request.args["p\x61ge"], request.headers.get("X-\u0049D"), request.args["\160\141th"], request.args["\U0001F600"], request.args[r"raw\n"], request.args["\\n"], request.args["\q"]
      PYTHON
    request_fields(source).map(&.first).should eq(["page", "X-ID", "path", "😀", "raw\\n", "\\n", "\\q"])
  end

  it "recognizes spaced mapping receivers and keeps nested values separate" do
    source = <<-PYTHON
      body = (request) . json( loads=decoder )
      values = request . args . copy( ).to_dict(flat=False)
      child = body.get("item")
      return values.get("term"), child.get("ghost"), request.args.copy(other).get("wrong")
      PYTHON
    request_fields(source).should eq([{"item", "json"}, {"term", "query"}])
  end
end
