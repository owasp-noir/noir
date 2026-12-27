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
  it "isolates handlers from decorators, neighbors and module reads" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      request.args["module"]
      @app.get(request.args["decorator"])
      def first():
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
