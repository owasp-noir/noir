require "spec"
require "../../../src/miniparsers/python_request_fields"

private def helper_fields(source : String)
  Noir::PythonRequestFields.extract(source, "request", {"args" => "query", "headers" => "header"})
end

private def call_fields(handler : String, helper : String, constants = {} of String => String)
  index = Noir::PythonSourceIndex.parse(handler)
  target = Noir::PythonSourceIndex.parse(helper)
  calls = Noir::PythonRequestFields::HelperCalls.new
  attributes = {"args" => "query", "headers" => "header", "get_json()" => "json"}
  Noir::PythonRequestFields.extract(index, "request", attributes, helper_calls: calls, constants: constants)
  fields = [] of Tuple(String, String)
  calls.each do |i, values|
    call = index.calls[i]
    next unless call.name == target.functions.first.name
    inputs = Noir::PythonRequestFields.helper_inputs(target.functions.first.params, call, values)
    fields.concat(Noir::PythonRequestFields.extract(target, "request", attributes, bindings: inputs))
  end
  fields
end

describe "Python helper inputs" do
  it "keeps a separate mapping and key at each call site" do
    call_fields(<<-PYTHON, "def read(data, key): return data[key]").should eq([{"term", "query"}, {"X-Test", "header"}])
      def view():
          values = request.args
          key = 'term'
          read(values, key)
          key = 'X-Test'
          values = request.headers
          read(key=key, data=values)
      PYTHON
  end

  it "distinguishes a configured JSON factory from its child getter" do
    call_fields(<<-PYTHON, "def read(data): return data['total']").should eq([{"total", "json"}])
      def view():
          read(request.get_json(silent=True))
          read(request.get_json().get('child'))
      PYTHON
  end

  it "seeds only visible module constants" do
    call_fields(<<-PYTHON, "def read(data, key): return data[key]", {"KEY" => "external"}).should eq([{"external", "query"}])
      def view():
          read(request.args, KEY)
      PYTHON
  end

  it "does not use a constant hidden by a handler parameter" do
    call_fields("def view(KEY): read(request.args, KEY)", "def read(data, key): return data[key]", {"KEY" => "wrong"}).should be_empty
  end

  it "does not use a helper shadowed by a parameter" do
    call_fields("def view(read): read(request.args)", "def read(data): return data['hidden']").should be_empty
  end

  it "skips inactive and nested calls" do
    call_fields(<<-PYTHON, "def read(data): return data['hidden']").should be_empty
      def view():
          if False:
              read(request.args)
          def nested():
              return read(request.args)
          return None
          read(request.headers)
      PYTHON
  end

  it "does not shift positional inputs across a splat" do
    call_fields("def view(): read(*unknown, request.args)", "def read(first, second): return second['hidden']").should be_empty
  end

  it "does not treat an ordinary helper argument as a request proxy" do
    call_fields("def view(): read({})", "def read(request): return request.args['hidden']").should be_empty
  end

  it "recognizes an explicitly forwarded request" do
    call_fields("def view(): read(request)", "def read(req): return req.args['name']").should eq([{"name", "query"}])
  end

  it "remembers the state before the caller overwrites a copy" do
    call_fields(<<-PYTHON, "def read(data): return data['before']").should eq([{"before", "query"}])
      def view():
          values = dict(request.args)
          read(values)
          values.update(before=1)
          read(values)
      PYTHON
  end
end

describe "Python dictionary mutations" do
  it "reads arguments before overwriting keys" do
    helper_fields("data = dict(request.args); data.update(a=data['a']); data['a']").should eq([{"a", "query"}])
  end

  it "updates aliases without touching the original" do
    helper_fields(<<-PYTHON).should eq([{"b", "query"}, {"a", "query"}])
      data = dict(request.args)
      alias = data
      alias.update({'a': 1}, fixed=True)
      data['a'], data['fixed'], data['b'], request.args['a']
      PYTHON
  end

  it "retains inputs on a MultiDict copy after appending values" do
    helper_fields("data = request.args.copy(); data.update(x=1); data['x']").should eq([{"x", "query"}])
  end

  it "keeps the unmatched path for a conditional update" do
    helper_fields(<<-PYTHON).should eq([{"x", "query"}])
      data = request.args.to_dict()
      if test:
          data.update(x=1)
          data.get('hidden' if False else 'x')
      data['x']
      PYTHON
  end

  it "combines two mapping origins while respecting final keywords" do
    helper_fields(<<-PYTHON).should eq([{"id", "query"}, {"id", "header"}])
      data = dict(request.args)
      data.update(request.headers, fixed=True)
      data['id'], data['fixed']
      PYTHON
  end

  it "can repopulate a cleared dict from another mapping" do
    helper_fields(<<-PYTHON).should eq([{"id", "header"}])
      data = dict(request.args)
      data.clear()
      data['gone']
      data.update(request.headers)
      data['id']
      PYTHON
  end

  it "excludes deleted fields without suppressing siblings" do
    helper_fields("data = request.args.copy(); del data['a']; data['a'], data['b']").should eq([{"b", "query"}])
  end

  it "does not infer changes from an unknown splat or unrelated object" do
    helper_fields("data = dict(request.args); other.clear(); data.update(**options); data['id']").should eq([{"id", "query"}])
  end

  it "merges a pair of writes without copying unrelated aliases" do
    source = <<-PYTHON
      first = request.args
      second = request.headers
      if test:
          first = second
          second = request.args
          first['inside']
      first['a'], second['b']
      PYTHON
    events = Noir::PythonSourceIndex.parse(source).events
    events.count(&.kind.save_group?).should eq(1)
    events.count(&.kind.join_group?).should eq(1)
    helper_fields(source).should eq([{"inside", "header"}, {"a", "header"}, {"a", "query"}, {"b", "query"}, {"b", "header"}])
  end

  it "does not leak temporary assignments into a join" do
    helper_fields(<<-PYTHON).should eq([{"id", "query"}])
      data = request.args
      if test:
          data = request.headers
          data = {}
      data.get('id')
      PYTHON
  end
end

private def qualified_calls(handler : String, approved = true)
  index = Noir::PythonSourceIndex.parse(handler)
  calls = Noir::PythonRequestFields::HelperCalls.new
  sites = Set(Int32).new if approved
  index.calls.each_with_index { |call, i| sites.try &.add(i) if call.callee == "fields.read" }
  Noir::PythonRequestFields.extract(index, "request", {"args" => "query"}, helper_sites: sites, helper_calls: calls)
  calls.keys.map { |i| index.calls[i].callee }
end

describe "Python qualified request helpers" do
  it "requires explicit resolution for an object method" do
    qualified_calls("def view(): return fields.read(request.args)", false).should be_empty
  end

  it "follows only the approved receiver" do
    qualified_calls("def view(): return fields.read(request.args), other.read(request.args)").should eq(["fields.read"])
  end

  it "ignores an unrelated local with the same member name" do
    qualified_calls("def view(read): return fields.read(request.args)").should eq(["fields.read"])
  end

  it "respects a parameter shadowing the module" do
    qualified_calls("def view(fields): return fields.read(request.args)").should be_empty
  end

  it "respects a replacement of the member" do
    qualified_calls("def view(): fields.read = local; return fields.read(request.args)").should be_empty
  end

  it "keeps a call made before the member was replaced" do
    qualified_calls("def view(): fields.read(request.args); fields.read = local").should eq(["fields.read"])
  end

  it "ignores a nested call even when it has a resolved site" do
    qualified_calls("def view():\n    def child(): return fields.read(request.args)").should be_empty
  end
end

describe "Python helper module bindings" do
  it "keeps an import across unreachable assignments" do
    index = Noir::PythonSourceIndex.parse("import fields\nif False:\n    fields = other\n    fields.read = local")
    index.unique_module_binding("fields").should be_a(Noir::PythonSourceIndex::Import)
    index.module_binds?("fields.read").should be_false
  end

  it "rejects a possible replacement" do
    index = Noir::PythonSourceIndex.parse("import fields\nif enabled:\n    fields = other\n    fields.read = local")
    index.unique_module_binding("fields").should be_nil
    index.module_binds?("fields.read").should be_true
  end
end
