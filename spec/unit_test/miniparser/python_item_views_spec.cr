require "spec"
require "../../../src/miniparsers/python_request_fields"

private def item_fields(source : String)
  Noir::PythonRequestFields.extract(source, "request", {"args" => "query", "headers" => "header"})
end

describe "Python items views" do
  it "reads a positional iterable of pairs" do
    item_fields(%q(dict(request.args.items()).get("term"))).should eq([{"term", "query"}])
  end

  it "normalizes whitespace in a method call" do
    item_fields(%q(dict((request).headers.items( ))["Token"])).should eq([{"Token", "header"}])
  end

  it "follows a named view through an alias" do
    item_fields(%q(rows = request.args.items(); other = rows; dict(other)["id"])).should eq([{"id", "query"}])
  end

  it "does not read a key directly from an iterable of pairs" do
    item_fields(%q(rows = request.args.items(); "ghost" in rows)).should be_empty
  end

  it "does not expand an iterable as keyword arguments" do
    item_fields(%q(dict(**request.args.items())["ghost"])).should be_empty
  end

  it "does not treat a keyword value as a mapping" do
    item_fields(%q(dict(data=request.args.items())["ghost"])).should be_empty
  end

  it "does not use a projection of values" do
    item_fields(%q(dict(request.args.values())["ghost"])).should be_empty
  end

  it "stops at child values" do
    item_fields(%q(dict(request.args.get("child").items())["ghost"])).should eq([{"child", "query"}])
  end

  it "requires a confirmed constructor" do
    item_fields(%q(UnknownDict(request.args.items())["ghost"])).should be_empty
  end

  it "respects a rebound view" do
    item_fields(%q(rows = request.args.items(); rows = []; dict(rows)["ghost"])).should be_empty
  end

  it "keeps exclusions made before taking a view" do
    item_fields(%q(data = dict(request.args, lang=1); dict(data.items())["lang"])).should be_empty
  end

  it "follows a write through a live view" do
    item_fields(%q(data = dict(request.args); rows = data.items(); data["q"] = 1; dict(rows)["q"])).should be_empty
  end

  it "follows a clear through a live view" do
    item_fields(%q(data = dict(request.args); rows = data.items(); data.clear(); dict(rows)["q"])).should be_empty
  end

  it "preserves an already materialized copy" do
    item_fields(%q(data = dict(request.args); copy = dict(data.items()); data.clear(); copy["q"])).should eq([{"q", "query"}])
  end

  it "preserves keyword overrides" do
    item_fields(%q(data = dict(request.args.items(), local=1); data["local"]; data["q"])).should eq([{"q", "query"}])
  end
end

describe "Python handler event ranges" do
  it "isolates handlers from signatures, decorators, neighbors and module reads" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      request.args["module"]
      @app.get(request.args["decorator"])
      def first(value: request.headers["annotation"] = request.args["default"]):
          data = request.args
          return data["first"]
      def second():
          data = request.headers
          return data["second"]
      PYTHON
    attrs = {"args" => "query", "headers" => "header"}
    Noir::PythonRequestFields.extract(index, "request", attrs, events: index.function_events(2).not_nil!).should eq([{"first", "query"}])
    Noir::PythonRequestFields.extract(index, "request", attrs, events: index.function_events(5).not_nil!).should eq([{"second", "header"}])
  end

  it "does not select nested definitions as top-level handlers" do
    index = Noir::PythonSourceIndex.parse("def outer():\n    def inner(): return request.args['nested']")
    index.function_events(1).should be_nil
  end
end

private def flask_properties(source : String)
  index = Noir::PythonSourceIndex.parse(source)
  Noir::PythonRequestFields.extract(index, "request", {"headers" => "header"},
    header_properties: {"origin" => "Origin", "user_agent" => "User-Agent"})
end

describe "Python request header properties" do
  it "reads an alias only while it refers to the proxy" do
    flask_properties("req = request; req.origin; req = other; req.user_agent").should eq([{"Origin", "header"}])
  end

  it "does not double count a property and its explicit header" do
    flask_properties("request.headers.get('Origin'); request.origin").should eq([{"Origin", "header"}])
  end

  it "does not enable Flask behavior in a generic mapping" do
    item_fields("request.origin").should be_empty
  end

  [
    "request.origin = 'local'",
    "request.origin = 'local'; request.origin",
    "del request.origin",
    "request.origin()",
    "def view():\n    def unused(): return request.origin\n    return 1",
    "other.request.origin",
    "request.headers.origin",
    "def f(request): return request.origin",
    "def f():\n    request.origin\n    request = other",
    "def f():\n    return 'done'\n    request.origin",
    "def f():\n    if False: return request.origin",
  ].each do |source|
    it "skips non-request property reads in #{source}" do
      flask_properties(source).should be_empty
    end
  end
end

private def factory_fields(body : String, consumer = "fields = collect(); fields['key']")
  index = Noir::PythonSourceIndex.parse("def collect():\n    " + body.gsub("\n", "\n    "))
  attrs = {"args" => "query", "headers" => "header"}
  mappings = Noir::PythonRequestFields::Inputs.new
  mappings["collect"] = Noir::PythonRequestFields.returned_mapping(index, 0, "request", attrs, Set{"dict"})
  Noir::PythonRequestFields.extract(Noir::PythonSourceIndex.parse(consumer), "request", attrs, mapping_returns: mappings)
end

describe "Python returned request mappings" do
  it "resolves the unique return inside the factory's own scope" do
    factory_fields("fields = request.args\nreturn fields").should eq([{"key", "query"}])
  end

  it "follows a returned dictionary of pairs" do
    factory_fields("return dict(request.headers.items())").should eq([{"key", "header"}])
  end

  it "excludes overwritten keys from a returned copy" do
    factory_fields("data = dict(request.args)\ndata['key'] = 'fixed'\nreturn data",
      "fields = collect(); fields['key']; fields['remote']").should eq([{"remote", "query"}])
  end

  it "does not mix independent factory invocations" do
    factory_fields("return dict(request.args)", "a = collect(); b = collect(); a.clear(); b['key']").should eq([{"key", "query"}])
  end

  it "accepts whitespace in an empty argument list" do
    factory_fields("return request.args", "fields = collect( ); fields['key']").should eq([{"key", "query"}])
  end

  it "blocks a rebound factory name" do
    factory_fields("return request.args", "collect = other; fields = collect(); fields['key']").should be_empty
  end

  [
    "return dict(**request.args)",
    "return dict(local=request.args)",
    "return dict(*request.args)",
    "return Other(request.args)",
    "return request.args.items()",
    "return request.args.get('obj')",
    "return request",
    "return {}",
    "dict = custom\nreturn dict(request.args)",
    "if ok: return request.args\nreturn request.headers",
    "data = request.args\ndata = {}\nreturn data",
    "data = dict(request.args)\ndata.clear()\nreturn data",
  ].each do |body|
    it "does not infer a mapping for #{body}" do
      factory_fields(body).should be_empty
    end
  end
end

describe "Python source index storage" do
  it "exposes read-only event windows" do
    index = Noir::PythonSourceIndex.new("def f(): return request.origin")
    events = index.function_events(0).not_nil!
    events.read_only?.should be_true
    events.first.should eq(index.events.first)
  end

  it "keeps duplicate local writes unique and upgrades for another name" do
    index = Noir::PythonSourceIndex.new("def f(): a = 1; a = 2\ndef g(): a = 1; b = 2; a = 3")
    index.local_names(0).not_nil!.to_a.should eq(["a"])
    index.local_names(1).not_nil!.to_a.sort.should eq(["a", "b"])
  end

  it "preserves repeated unicode receiver names in a large module" do
    index = Noir::PythonSourceIndex.new("entrée.get('field')\n" * 250)
    index.reads.size.should eq(250)
    index.reads.all?(&.receiver.==("entrée")).should be_true
    index.calls.last.callee.should eq("entrée.get")
  end
end

describe "Python path overrides in mapping copies" do
  it "limits overwrites to the merged copy and the active request" do
    source = Noir::PythonSourceIndex.parse(<<-PYTHON)
      proxy = request
      merged = {**proxy.query_params, **proxy.path_params}
      merged["id"]
      merged["other"]
      request.headers.get("id")
      PYTHON
    attrs = {"query_params" => "query", "headers" => "header"}
    Noir::PythonRequestFields.extract(source, "request", attrs, path_keys: ["id"]).should eq([{"other", "query"}, {"id", "header"}])
  end

  it "keeps a possible query value when a foreign mapping is expanded last" do
    source = Noir::PythonSourceIndex.parse(%q({**request.query_params, **other.path_params}["id"]))
    attrs = {"query_params" => "query"}
    Noir::PythonRequestFields.extract(source, "request", attrs, path_keys: ["id"]).should eq([{"id", "query"}])
  end
end
