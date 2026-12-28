require "spec"
require "../../../src/miniparsers/python_request_fields"

private def key_flow(source : String)
  Noir::PythonRequestFields.extract(source, "request", {"args" => "query", "headers" => "header"})
end

describe "Python request key flow" do
  it "resolves a local key in a getter" do
    key_flow(<<-PYTHON).should eq([{"limit", "query"}])
      key = "limit"; request.args.get(key)
      PYTHON
  end

  it "copies a mapping with dict" do
    key_flow(<<-PYTHON).should eq([{"page", "query"}])
      data = dict(request.args); data.get('page')
      PYTHON
  end

  it "copies a mapping with dictionary unpacking" do
    key_flow(<<-PYTHON).should eq([{"page", "query"}])
      data = {**request.args}; data.get('page')
      PYTHON
  end

  it "binds each parallel target to its source" do
    key_flow(<<-PYTHON).should eq([{"page", "query"}, {"X-Test", "header"}])
      a, b = request.args, request.headers; a.get('page'), b.get('X-Test')
      PYTHON
  end

  it "expands both membership and subscript reads in a loop" do
    key_flow(<<-PYTHON).should eq([{"sort", "query"}, {"limit", "query"}])
      for key in ("sort", "limit"):
          if key in request.args:
              return request.args[key]
      PYTHON
  end

  it "excludes overwritten keys in a copy" do
    key_flow(<<-PYTHON).should be_empty
      values = request.args.copy()
      values["server"] = "fixed"
      values.get("server")
      PYTHON
  end

  it "resolves chained aliases before reassignment" do
    key_flow(<<-PYTHON).should eq([{"id", "query"}])
      key = 'id'; other = key; key = 'later'; request.args[other]
      PYTHON
  end

  it "resolves a named getter argument" do
    key_flow(<<-PYTHON).should eq([{"item", "query"}])
      key = 'item'; request.args.get(key=key)
      PYTHON
  end

  it "resolves membership on a keys view" do
    key_flow(<<-PYTHON).should eq([{"item", "header"}])
      key = 'item'; key not in request.headers.keys()
      PYTHON
  end

  it "keeps adjacent text literals" do
    key_flow(<<-PYTHON).should eq([{"X-Auth", "header"}])
      key = 'X-' 'Auth'; request.headers[key]
      PYTHON
  end

  it "does not emit unresolved names" do
    key_flow(<<-PYTHON).should be_empty
      request.args.get(unknown); request.args[other]; name in request.args
      PYTHON
  end

  it "drops dynamic replacements" do
    key_flow(<<-PYTHON).should be_empty
      key = 'old'; key = compute(); request.args[key]
      PYTHON
  end

  it "drops deleted names" do
    key_flow(<<-PYTHON).should be_empty
      key = 'old'; del key; request.args[key]
      PYTHON
  end

  it "does not promote string values to mappings" do
    key_flow(<<-PYTHON).should be_empty
      data = 'request.args'; data.get('ghost')
      PYTHON
  end

  it "keeps both live arm constants" do
    key_flow(<<-PYTHON).should eq([{"left", "query"}, {"right", "query"}])
      if flag:
          key = 'left'
      else:
          key = 'right'
      request.args.get(key)
      PYTHON
  end

  it "discards constants from an exiting arm" do
    key_flow(<<-PYTHON).should eq([{"first", "query"}])
      key = 'first'
      if flag:
          key = 'dead'
          return
      request.args[key]
      PYTHON
  end

  it "respects parameter shadowing" do
    key_flow(<<-PYTHON).should eq([{"outer", "header"}])
      key = 'outer'
      def inner(key):
          return request.args[key]
      request.headers[key]
      PYTHON
  end

  it "ignores bytes and formatted keys" do
    key_flow(<<-PYTHON).should be_empty
      key = b'bytes'; request.args[key]; key = f'{x}'; request.args[key]
      PYTHON
  end

  it "does not expose tuple indices" do
    key_flow(<<-PYTHON).should be_empty
      key = 'part'; request.args[key,]
      PYTHON
  end

  it "reads the local key through a mapping fallback" do
    key_flow(<<-PYTHON).should eq([{"p", "query"}, {"p", "header"}])
      key = 'p'; (request.args or request.headers).get(key)
      PYTHON
  end

  it "recognizes an inline dict constructor" do
    key_flow(<<-PYTHON).should eq([{"X-Key", "header"}])
      dict(request.headers)['X-Key']
      PYTHON
  end

  it "rejects a locally rebound dict" do
    key_flow(<<-PYTHON).should be_empty
      dict = custom; data = dict(request.args); data['ghost']
      PYTHON
  end

  it "rejects a dict parameter" do
    key_flow(<<-PYTHON).should be_empty
      def handle(dict):
          return dict(request.args).get('ghost')
      PYTHON
  end

  it "does not promote keyword values" do
    key_flow(<<-PYTHON).should be_empty
      dict(data=request.args).get('ghost')
      PYTHON
  end

  it "does not promote a nested getter result" do
    key_flow(<<-PYTHON).should eq([{"outer", "query"}])
      data = dict(request.args.get('outer')); data.get('ghost')
      PYTHON
  end

  it "rejects multiple positional sources" do
    key_flow(<<-PYTHON).should be_empty
      dict(request.args, other).get('ghost')
      PYTHON
  end

  it "honors constructor overrides" do
    key_flow(<<-PYTHON).should eq([{"free", "query"}])
      data = dict(request.args, fixed=1); data['fixed'], data['free']
      PYTHON
  end

  it "recognizes keyword unpacking" do
    key_flow(<<-PYTHON).should eq([{"page", "query"}])
      dict(**request.args).get('page')
      PYTHON
  end

  it "does not promote a plain dictionary value" do
    key_flow(<<-PYTHON).should be_empty
      data = {'v': request.args}; data['ghost']
      PYTHON
  end

  it "keeps both unpacked sources" do
    key_flow(<<-PYTHON).should eq([{"id", "query"}, {"id", "header"}])
      data = {**request.args, **request.headers}; data['id']
      PYTHON
  end

  it "ignores keys replaced after unpacking" do
    key_flow(<<-PYTHON).should eq([{"q", "query"}])
      data = {**request.args, 'fixed': 1}; data['fixed'], data['q']
      PYTHON
  end

  it "keeps keys unpacked after explicit pairs" do
    key_flow(<<-PYTHON).should eq([{"q", "query"}])
      data = {'q': 1, **request.args}; data['q']
      PYTHON
  end

  it "reads through an inline unpacking" do
    key_flow(<<-PYTHON).should eq([{"id", "query"}])
      {**request.args}.get('id')
      PYTHON
  end

  it "resolves aliases before swapping" do
    key_flow(<<-PYTHON).should eq([{"one", "header"}, {"two", "query"}])
      a = request.args; b = request.headers; a, b = b, a; a['one'], b['two']
      PYTHON
  end

  it "handles parenthesized targets and list sources" do
    key_flow(<<-PYTHON).should eq([{"key", "header"}])
      (a, b) = [request.args, request.headers]; b['key']
      PYTHON
  end

  it "keeps keys and mappings in the same unpacking" do
    key_flow(<<-PYTHON).should eq([{"id", "query"}])
      a, key = request.args, 'id'; a[key]
      PYTHON
  end

  it "invalidates mismatched targets" do
    key_flow(<<-PYTHON).should be_empty
      a = request.args; a, b = (local,); a['ghost']
      PYTHON
  end

  it "does not shift starred targets" do
    key_flow(<<-PYTHON).should be_empty
      a, *b = request.args, request.headers; b['ghost']
      PYTHON
  end

  it "deduplicates list loop keys" do
    key_flow(<<-PYTHON).should eq([{"id", "query"}, {"lang", "query"}])
      for k in ['id', 'id', 'lang']:
          request.args.get(k)
      PYTHON
  end

  it "keeps loop targets separate from outer keys" do
    key_flow(<<-PYTHON).should eq([{"a", "query"}, {"b", "query"}])
      key = 'outside'
      for key in ('a', 'b'):
          request.args[key]
      PYTHON
  end

  it "ignores a dynamic iterable" do
    key_flow(<<-PYTHON).should be_empty
      for key in fields:
          request.args.get(key)
      PYTHON
  end

  it "does not infer keys from tuple targets" do
    key_flow(<<-PYTHON).should be_empty
      for k, v in [('a', 'b')]:
          request.args.get(k)
      PYTHON
  end

  it "keeps independent keys and the original mapping" do
    key_flow(<<-PYTHON).should eq([{"y", "query"}, {"x", "query"}])
      data = request.args.copy(); data['x'] = 1; data['x'], data['y'], request.args['x']
      PYTHON
  end

  it "keeps reads before a write" do
    key_flow(<<-PYTHON).should eq([{"x", "query"}])
      data = request.args.copy(); data['x'] = data.get('x'); data['x']
      PYTHON
  end

  it "preserves a key replaced on just one branch" do
    key_flow(<<-PYTHON).should eq([{"x", "query"}])
      data = request.args.copy()
      if flag:
          data['x'] = 1
      data['x']
      PYTHON
  end

  it "updates aliases of a copy" do
    key_flow(<<-PYTHON).should be_empty
      data = request.args.copy(); other = data; other['x'] = 1; data['x']
      PYTHON
  end

  it "keeps a second copy independent" do
    key_flow(<<-PYTHON).should eq([{"x", "query"}])
      data = request.args.copy(); other = data.copy(); other['x'] = 1; data['x']
      PYTHON
  end

  it "does not leak a write into a new binding" do
    key_flow(<<-PYTHON).should eq([{"x", "header"}])
      data = request.args.copy(); data['x'] = 1; data = request.headers; data['x']
      PYTHON
  end

  it "does not suppress a dynamic write" do
    key_flow(<<-PYTHON).should eq([{"x", "query"}])
      data = request.args.copy(); data[k] = 1; data['x']
      PYTHON
  end

  it "excludes writes on converted mappings" do
    key_flow(<<-PYTHON).should eq([{"y", "query"}])
      data = request.args.to_dict(); data['x'] = 1; data['x'], data['y']
      PYTHON
  end
end

describe "Python binding snapshots" do
  it "uses one saved binding while an arm sees only its new value" do
    source = <<-PYTHON
      data = request.headers
      if enabled:
          data = request.args
          data.get("inside")
      data.get("outside")
      PYTHON
    events = Noir::PythonSourceIndex.parse(source).events
    events.count(&.kind.save_binding?).should eq(1)
    events.count(&.kind.join_binding?).should eq(1)
    events.any?(&.kind.split?).should be_false
    key_flow(source).should eq([{"inside", "query"}, {"outside", "query"}, {"outside", "header"}])
  end

  it "restores the unmatched arm before an else read" do
    key_flow(<<-PYTHON).should eq([{"fallback", "header"}])
      data = request.headers
      if enabled:
          data = request.args
      else:
          data["fallback"]
      PYTHON
  end

  it "does not merge an exiting assignment into the live path" do
    key_flow(<<-PYTHON).should eq([{"live", "query"}])
      data = request.args
      if enabled:
          data = request.headers
          return
      data.get("live")
      PYTHON
  end

  it "joins nested writes without overwriting an outer snapshot" do
    key_flow(<<-PYTHON).sort.should eq([{"after", "header"}, {"after", "query"}, {"inside", "header"}])
      data = request.args
      if enabled:
          data = request.headers
          if disabled:
              data = {}
          data.get("inside")
      data.get("after")
      PYTHON
  end

  it "excludes a field definitely replaced in both branches" do
    key_flow(<<-PYTHON).should be_empty
      data = request.args.copy()
      if enabled:
          data["internal"] = 1
      else:
          data["internal"] = 2
      data.get("internal")
      PYTHON
  end

  it "keeps key identifiers out of the literal index" do
    index = Noir::PythonSourceIndex.parse(%q(request.args.get(key); request.args["literal"]))
    index.reads.map(&.key).should eq(["literal"])
  end

  it "bounds an oversized loop without inventing a partial key list" do
    many = (1..65).map { |i| "'k#{i}'" }.join(", ")
    key_flow("for k in [#{many}]:\n    request.args[k]").should be_empty
  end
end

private def resolved_keys(source : String)
  index = Noir::PythonSourceIndex.parse(source)
  globals = {"NAME" => "limit", "keys.ID" => "id", "PREFIX" => "outer_"}
  fn = Noir::PythonRequestKeys.helper("def named(part):\n    return PREFIX + part", {"PREFIX" => "inner_"})
  helpers = Noir::PythonRequestKeys::Functions.new { |name| fn if name.in?("named", "keys.named") }
  Noir::PythonRequestFields.extract(index, "request", {"args" => "query", "headers" => "header"},
    constants: globals, key_functions: helpers)
end

describe Noir::PythonRequestKeys do
  {
    "request.args[keys.ID]"                                => "id",
    "request.args.get(key=keys.ID)"                        => "id",
    "keys.ID in request.args"                              => "id",
    "key = NAME; request.args.get(key)"                    => "limit",
    "request.args['pre_' + NAME]"                          => "pre_limit",
    "request.args[f'{PREFIX}{NAME}']"                      => "outer_limit",
    "request.args['pre_' f'{keys.ID}']"                    => "pre_id",
    "key = 'abc'; request.args[key + '_end']"              => "abc_end",
    "request.args[named(NAME)]"                            => "inner_limit",
    "request.args[keys.named(part='page')]"                => "inner_page",
    "request.args[named('p' + 'age')]"                     => "inner_page",
    "request.args[named('p') + '_size']"                   => "inner_p_size",
    "request.args[named(part=keys.ID)]"                    => "inner_id",
    "NAME = 'local'; request.args[named(NAME)]"            => "inner_local",
    "key = named(NAME); NAME = 'after'; request.args[key]" => "inner_limit",
  }.each do |source, key|
    it "resolves #{source}" do
      resolved_keys(source).should eq([{key, "query"}])
    end
  end

  [
    "request.args[f'unresolved_{value}']",
    "request.args[f'{NAME!r}']",
    "request.args[f'{NAME:>5}']",
    "request.args[f'{NAME=}']",
    "request.args[b'bytes']",
    "request.args[NAME * 2]",
    "request.args[NAME + dynamic]",
    "request.args[named()]",
    "request.args[named(*items)]",
    "request.args[named(other=NAME)]",
    "request.args[named(named(NAME))]",
    "request.args[named(unknown)]",
    "request.args[keys.ID] = 'fixed'",
    "del request.args[keys.ID]",
    "keys = other; request.args[keys.ID]",
    "NAME = other; request.args[NAME + '_id']",
    "named = other; request.args[named(NAME)]",
    "def f(keys):\n    return request.args[keys.named(NAME)]",
    "def f(NAME):\n    return request.args[f'{NAME}']",
    "def f():\n    request.args[keys.ID]\n    keys = other",
    "cache = dict(request.args); cache['inner_id'] = 'local'; cache[named('id')]",
  ].each do |source|
    it "does not guess a key for #{source}" do
      resolved_keys(source).should be_empty
    end
  end

  it "keeps real nested reads even when the outer key is unknown" do
    resolved_keys("request.args.get(named(request.headers['Prefix']))").should eq([{"Prefix", "header"}])
  end

  [
    "async def f(): return 'name'",
    "@replace\ndef f(): return 'name'",
    "def f(x='name'): return x",
    "def f(*args): return 'name'",
    "def f(x):\n    mutate()\n    return x",
    "def f(x):\n    if x: return 'name'",
  ].each do |source|
    it "rejects the unsupported helper #{source}" do
      Noir::PythonRequestKeys.helper(source, {} of String => String).should be_nil
    end
  end

  it "hides a helper module behind a parameter with the same name" do
    fn = Noir::PythonRequestKeys.helper("def f(config): return config.NAME", {"config.NAME" => "wrong"})
    functions = Noir::PythonRequestKeys::Functions.new { |_| fn }
    lookup = Noir::PythonRequestKeys::Lookup.new { |_| nil }
    Noir::PythonRequestKeys.resolve("f('local')", lookup, functions).should be_nil
  end

  it "distinguishes an import from a later invalidation" do
    source = "from config import (\n    NAME,\n)"
    Noir::PythonSourceIndex.parse(source).unique_module_binding("NAME").should be_a(Noir::PythonSourceIndex::Import)
    Noir::PythonSourceIndex.parse(source + "\ndel NAME").unique_module_binding("NAME").should be_nil
  end

  it "does not export a conditional or rebound module name" do
    ["if flag: NAME = 'key'", "NAME = 'key'\nNAME = other", "NAME = 'key'\ndel NAME"].each do |source|
      Noir::PythonSourceIndex.parse(source).unique_module_binding("NAME").should be_nil
    end
  end
end

describe "Python key updates" do
  [
    "key = 'old'; key += runtime",
    "key = 'old'; key *= 3",
    "key = 'old'\nif flag: key += 'more'",
    "key = 'old'\nif flag: key = 'other'",
    "key = 'old'; del key",
    "key = 'old'; key, other = values",
    "key = 'old'; from other import key",
    "key = 'old'; key = build()",
    "key = 'old'\ndef key(): return 'other'",
    "key = f'{__name__}_entry'",
    "key = 'old'; key += b'bytes'",
  ].each do |source|
    it "drops an uncertain module key in #{source}" do
      Noir::PythonSourceIndex.parse(source).request_key_strings.has_key?("key").should be_false
    end
  end

  it "distinguishes module initialization from later local writes" do
    index = Noir::PythonSourceIndex.parse("key = 'outer'\ndef f():\n    key = 'inner'\n    key += '_value'")
    index.request_key_strings["key"].should eq("outer")
  end

  it "resolves each import separately without modifying the cached index" do
    index = Noir::PythonSourceIndex.parse("key = f'{__name__}_entry'")
    index.request_key_strings("api.filters")["key"].should eq("api.filters_entry")
    index.request_key_strings("filters")["key"].should eq("filters_entry")
    index.request_key_strings.should be_empty
  end

  it "does not expand an oversized join" do
    key = "'#{"x" * 1500}'.join(['a','b','c','d'])"
    key_flow("request.args[#{key}]").should be_empty
  end

  [
    "request.args['-'.join([dynamic, 'end'])]",
    "request.args['-'.join({'unordered', 'set'})]",
    "request.args['-'.join(['a'], ['b'])]",
    "request.args[obj.join(['a', 'b'])]",
    "request.args['-'.join(['a', *rest])]",
    "request.args['-'.join(['a', b'b'])]",
    "key = 'old'; key += runtime; request.args[key]",
    "type = factory; obj = type('T', (), {'KEY': 'old'}); request.args[obj.KEY]",
    "def f(type): obj = type('T', (), {'KEY': 'old'}); return request.args[obj.KEY]",
    "obj = type('T', (Base,), {'KEY': 'old'}); request.args[obj.KEY]",
    "obj = type('T', (), {'KEY': dynamic}); request.args[obj.KEY]",
    "obj = type('T', (), {'KEY': 'old', **config}); request.args[obj.KEY]",
    "obj = type('T', (), {'KEY': 'old'}); obj = other; request.args[obj.KEY]",
    "obj = type('T', (), {'KEY': 'old'}); del obj.KEY; request.args[obj.KEY]",
    "obj = type('T', (), {'KEY': 'old'}); alias = obj; alias.KEY = dynamic; request.args[obj.KEY]",
  ].each do |source|
    it "skips unresolved local keys in #{source}" do
      key_flow(source).should be_empty
    end
  end

  it "respects a module binding of type" do
    index = Noir::PythonSourceIndex.parse("obj = type('T', (), {'KEY': 'old'}); request.args[obj.KEY]")
    Noir::PythonRequestFields.extract(index, "request", {"args" => "query"}, builtin_type: false).should be_empty
  end

  [
    "def wrap(fn): return fn",
    "def wrap(fn): return lambda part: 'wrong'",
    "def wrap(fn): return lambda: fn()",
    "def wrap(fn): return lambda: dynamic",
    "def wrap(fn): return lambda: b'bytes'",
    "def wrap(fn, other): return lambda: 'wrong'",
  ].each do |source|
    it "rejects the unsupported replacement #{source}" do
      Noir::PythonRequestKeys.helper(source, {} of String => String, replacement: true).should be_nil
    end
  end
end
