require "./python_name_uses"

# Mounts between the aiohttp applications and route tables of the scanned modules.
# A node is one object: the call or list that built it, or the parameter that
# receives it. An edge `{parent, prefix, child}` hands the parent's prefixes down.
# A route below `UNKNOWN` keeps the prefixes its own file's names give it.
class Noir::AiohttpAppGraph
  alias Index = PythonSourceIndex
  alias Edge = Tuple(String, String, String)
  # `symbols` locates imported names, `named` holds the prefixes by bare name.
  record Source, syntax : Index, uses : PythonNameUses, symbols : Hash(String, Tuple(String, String)), named : Hash(String, Array(String))
  record Decl, path : String, node : Index::Declaration, key : String
  record Mod, path : String
  record Site, args : Hash(String, String), result : String
  alias Value = String | Decl | Mod
  alias Binding = Index::Declaration | Index::Import | Index::Assignment

  UNKNOWN     = "\0"
  OUTSIDE     = "\0\0"
  LATER       = Int32::MAX
  CONSTRUCTOR = /\Aaiohttp\.web(?:_app|_routedef)?\.(?:Application|RouteTableDef)\z/

  @edges = [] of Edge
  @built = Set(String).new                                  # objects whose construction was seen
  @lists = [] of Tuple(String, Range(Int32, Int32), String) # list literals: file, bytes, object
  @params = Set(String).new                                 # objects a function receives
  @pending = Set(String).new                                # objects mounted at an uncertain prefix
  @lost = Set(String).new                                   # objects in a container
  @open = Set(String).new                                   # functions also reached by calls not followed
  @home = {} of String => String                            # object => the function it belongs to
  @classes = {} of String => Decl                           # instance => its class
  @memo = {} of String => Value?
  @returned = Hash(String, Array(String)).new([] of String)
  @given = Hash(String, Array(String)).new([] of String) # call result => returned objects, which take its prefixes once it is mounted
  @made = Hash(String, Int32).new(0)                     # calls per class name
  @bindings = {} of Tuple(String, Int32?, String) => Array(Binding)
  @calls = {} of Tuple(String, Int32, Int32) => Index::Call
  @sites = Hash(String, Array(Site)).new { |hash, key| hash[key] = [] of Site }
  @names = Hash(String, Set(Tuple(String, String))).new { |hash, key| hash[key] = Set(Tuple(String, String)).new }
  @mounted = Hash(Tuple(String, String), Array(Tuple(String, String))).new { |hash, key| hash[key] = [] of Tuple(String, String) }
  @missed = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String } # name of a mount not resolved => its parents
  @prefixes = {UNKNOWN => [UNKNOWN]}

  # The name a receiver goes by in its own file: `self.admin.router` is `admin`.
  def self.receiver_name(text : String) : String
    text.strip.rchop(".router").split('.').last
  end

  # Yields the seeds and edges for the caller to push the prefixes through.
  def initialize(@sources : Hash(String, Source), & : Hash(String, Array(String)), Array(Edge) ->)
    @sources.each do |path, source|
      original = source.syntax.imports.to_h { |item| {item.name, item.target.split('.').last} }
      source.syntax.calls.each { |call| @calls[{path, call.start_byte, call.end_byte}] = call }
      [source.syntax.functions, source.syntax.classes, source.syntax.imports, source.syntax.assignments.reject(&.kind.==("none"))].each &.each { |item| (@bindings[{path, item.scope, item.name}] ||= [] of Binding) << item }
      # A class passed around or derived from may be instantiated any number of times.
      names = source.syntax.calls.map(&.name) + (source.uses.values.map(&.text) + source.syntax.classes.flat_map(&.bases)).flat_map { |text| [text.split('.').last] * 2 }
      names.each { |name| @made[original[name]? || name] += 1 }
    end
    @parts = Set(String).new(@sources.keys.flat_map(&.split('/').map(&.rchop(".py"))) << "")
    mounts = [] of Edge
    @sources.each { |path, source| source.syntax.calls.each { |call| collect(path, call, mounts) } }
    @sources.each do |path, source|
      source.uses.values.each do |use|
        found = value(path, use.text, use.scope, use.start_byte)
        @open << found.key if found.is_a?(Decl) && !alias?(path, use, found.key)
        @lost << found if found.is_a?(String) && use.kept
      end
      source.syntax.functions.each { |item| @open << "#{path}\0#{item.row}" if @open.includes?(item.name) }
    end
    mount_arguments(mounts)
    @edges = (@edges + mounts).uniq!.reject { |parent, _, child| parent == child }
    mounted = @edges.map(&.last).to_set.concat(@pending)
    results = @given.flat_map { |key, nodes| nodes.reject(UNKNOWN).map { |node| {key, "", node} } }
    # A function that mounts the app it returns may do so only for some calls.
    placed, results = results.partition { |edge| mounted.includes?(edge.last) }
    placed.each do |key, _, _|
      next if mounted.includes?(key)
      @prefixes[key] = [UNKNOWN]
      mounted << key
    end
    until (live = results.select { |edge| mounted.includes?(edge.first) }).empty?
      results -= live
      @edges.concat(live)
      mounted.concat(live.map(&.last))
    end
    @home.each { |node, home| @prefixes[node] = [UNKNOWN] if @open.includes?(home) && (@params.includes?(node) || @returned[home].includes?(node)) }
    @edges.each { |node, _, _| @prefixes[node] ||= [root_prefix(node)] unless mounted.includes?(node) }
    # The app of a result left over is also used unmounted.
    results.each { |key, _, node| @prefixes[node] ||= [root_prefix(@names.has_key?(key) ? key : node)] if mounted.includes?(node) }
    yield @prefixes, @edges
  end

  # Prefixes of a route `call` adds to `target`, or to the list it is an item of.
  def prefixes(path : String, call : Index::Call, target : String?, name : String) : Array(String)
    named = @sources[path].named[name]? || [""]
    node = target ? value(path, target, call.scope, call.start_byte) : @lists.find { |file, bytes, _| file == path && bytes.includes?(call.start_byte) }.try(&.last)
    return named unless node.is_a?(String)
    fallback = by_name(node, path, name)
    list = (@prefixes[node]? || [UNKNOWN]).flat_map { |prefix| prefix == UNKNOWN ? fallback : [prefix] }.uniq!
    list.to_set == named.to_set ? named : list
  end

  # A name that only other objects carry when mounted says nothing about `node`.
  private def by_name(node : String, path : String, name : String) : Array(String)
    foreign = @mounted[{path, name}]?.try(&.all? { |parent, child| other?(node, parent, child) })
    foreign ? [""] : @sources[path].named[name]? || [""]
  end

  private def root_prefix(node : String) : String
    known = @names[node].all? { |path, name| by_name(node, path, name) == [""] && @missed[name].all? { |parent| other?(node, parent, UNKNOWN) } }
    known && !@lost.includes?(node) ? "" : UNKNOWN
  end

  # Whether what `parent` mounts as `child` is certainly not `node`: either
  # `node` is that parent, or the two never stand for one object.
  private def other?(node : String, parent : String, child : String) : Bool
    own = objects(node)
    return true if own && own.size == 1 && own == objects(parent)
    all, found = objects(node, true), objects(child, true)
    !(all.nil? || found.nil? || all.intersects?(found))
  end

  # The objects `node` may be, nil unless all are known. A call result is one
  # of its own, or with `inside` the objects its function returns.
  private def objects(node : String, inside : Bool = false, seen = Set(String).new) : Set(String)?
    return Set{node} if @built.includes?(node) || @classes.has_key?(node) || (@given.has_key?(node) && !inside)
    return Set(String).new unless seen.add?(node)
    return if @params.includes?(node) && @open.includes?(@home[node])
    from = @params.includes?(node) ? @sites[@home[node]].map { |site| site.args[node]? || UNKNOWN } : @given[node]
    all = from.reduce(Set(String).new) { |list, item| list.concat(objects(item, inside, seen) || return) }
    all unless all.empty?
  end

  # Whether `use` only gives a function a second name, one that is followed.
  private def alias?(path : String, use : PythonNameUses::Value, key : String) : Bool
    names = @sources[path].syntax.assignments.select(&.start_byte.==(use.start_byte)).map(&.name)
    !names.empty? && names.all? { |name| !name.includes?('.') && !@open.includes?(name) && binding(path, name, use.scope, LATER).as?(Decl).try(&.key) == key }
  end

  # Whether the function at `key` runs for more than one set of objects.
  private def several?(key : String, seen = Set(String).new) : Bool
    seen.add?(key) && (@sites[key].size > 1 || @sites[key].any? { |site| @home[site.result]?.try { |home| several?(home, seen) } })
  end

  private def collect(path : String, call : Index::Call, mounts : Array(Edge)) : Nil
    parent = value(path, call.receiver, call.scope, call.start_byte).as?(String) || UNKNOWN
    known = call_value(path, call) || call.receiver.in?("", "super()") || @built.includes?(parent) || value(path, call.callee, call.scope, call.start_byte).is_a?(Decl)
    @open << call.name unless known || @sources[path].syntax.imports.any?(&.name.partition('.').first.==(call.callee[/\A\w+/]?))
    return unless call.name.in?("add_routes", "add_subapp")
    prefix, item = call.name == "add_routes" ? {"", call.argument(0, "routes")} : {call.argument(0, "prefix").try(&.literal), call.argument(1, "subapp")}
    return if item.nil? || item.kind.in?("list", "tuple", "set")
    child = value(path, item.value, call.scope, item.start_byte, item.kind).as?(String) || UNKNOWN
    name = AiohttpAppGraph.receiver_name(item.reference || item.value)
    @mounted[{path, name}] << {parent, child} if prefix
    return @missed[name] << parent if child == UNKNOWN
    prefix ? mounts << {parent, prefix, child} : @pending << child
  end

  # A function that mounts its parameter mounts what each caller passes.
  private def mount_arguments(mounts : Array(Edge)) : Nil
    mounts.each do |parent, prefix, child|
      next unless @params.includes?(child)
      own = @home[parent]?
      @sites[@home[child]].each do |site|
        passed = site.args[child]? || next
        above = site.args[parent]? || (site.result if @returned[own].includes?(parent)) if own == @home[child]
        above ||= parent if own.nil? || !several?(own)
        next if passed == UNKNOWN || mounts.includes?({above, prefix, passed})
        above ? mounts << {above, prefix, passed} : @pending << passed
      end
    end
  end

  # What the expression `text`, written at byte `at` of `scope`, stands for.
  private def value(path : String, text : String, scope : Int32?, at : Int32, kind : String = "") : Value?
    return built(path, at, scope).tap { |node| @lists << {path, at...(at + text.bytesize), node} } if kind.in?("list", "tuple", "set")
    return value(path, text[6..], scope, at + 6) if text.starts_with?("await ")
    @calls[{path, at, at + text.bytesize}]?.try { |call| return call_value(path, call) }
    receiver, dot, name = text.rpartition('.')
    return unless name.matches?(/\A[A-Za-z_]\w*\z/)
    found = once("#{path}\0#{at}\0#{text}") { dot.empty? ? lookup(path, name, scope, at) : member(path, receiver, name, scope, at) }
    @names[found] << {path, AiohttpAppGraph.receiver_name(text)} if found.is_a?(String)
    found
  end

  private def member(path : String, receiver : String, name : String, scope : Int32?, at : Int32) : Value?
    object = @sources[path].syntax.imports.any?(&.name.==(receiver)) ? lookup(path, receiver, scope, at) : value(path, receiver, scope, at)
    return binding(object.path, name, nil, LATER) if object.is_a?(Mod)
    return unless object.is_a?(String)
    klass = @classes[object]?
    return object if name == "add_route" || (name == "router" && (klass.nil? || klass.node.bases.any? { |base| constructor?(klass.path, base) }))
    return outside("#{object.lchop(OUTSIDE)}.#{name}") if object.starts_with?(OUTSIDE)
    attribute(klass, name) if klass
  end

  # Methods do not see the names of their class body.
  private def lookup(path : String, name : String, scope : Int32?, at : Int32, outer : Bool = false) : Value?
    syntax = @sources[path].syntax
    found = binding(path, name, scope, at) unless outer && syntax.class_rows.has_key?(scope)
    return found if found || scope.nil?
    owner = syntax.scope_declaration(scope) || return UNKNOWN
    lookup(path, name, owner.scope, LATER, true)
  end

  # What one scope binds `name` to at byte `at`, nil when it does not bind it.
  private def binding(path : String, name : String, level : Int32?, at : Int32) : Value?
    source = @sources[path]
    return UNKNOWN if source.uses.shadowed?(name, level)
    # Expression scopes are not named graph functions, but their parameters
    # still hide an imported or enclosing object with the same name.
    if lexical = source.syntax.scope_declaration(level)
      return UNKNOWN if lexical.row < 0 && lexical.params.any? { |param| param.name.lstrip('*') == name }
    end
    items = @bindings[{path, level, name}]? || [] of Binding
    decls = items.select(Index::Declaration)
    imports = items.select(Index::Import).uniq!(&.target)
    bound = items.select(Index::Assignment)
    function = source.syntax.function_rows[level]?.try { |item| item if item.params.any?(&.name.==(name)) }
    kinds = decls.size + imports.size + (function.nil? && bound.empty? ? 0 : 1)
    return (UNKNOWN if kinds > 1) unless kinds == 1
    return Decl.new(path, decls.first, "#{path}\0#{decls.first.row}") unless decls.empty?
    unless imports.empty?
      file, original = source.symbols[name]? || return outside(imports.first.target)
      return UNKNOWN unless @sources.has_key?(file)
      return original.empty? ? Mod.new(file) : once("#{file}\0import\0#{original}") { binding(file, original, nil, LATER) } || UNKNOWN
    end
    # A conditional assignment may not run. A name that held two things names no function.
    last = bound.rindex { |item| !item.conditional && item.start_byte + item.value.bytesize <= at }
    return parameter(path, function, name) || UNKNOWN if function && last.nil?
    item = bound[last || 0]
    certain = (last || item.conditional) && !bound[(last || 0) + 1]?.try(&.conditional) && !(at == LATER && last && (last > 0 || function))
    single = bound.size == 1 && function.nil? && !source.syntax.class_rows.has_key?(level)
    (value(path, item.value, item.scope, item.start_byte, item.kind).try { |found| found if single || !found.is_a?(Decl) } if certain) || UNKNOWN
  end

  # An object of a module that is not scanned, `UNKNOWN` when it may be.
  private def outside(target : String) : String
    return UNKNOWN if @parts.includes?(target.partition('.').first)
    "#{OUTSIDE}#{target}".tap { |node| @built << node }
  end

  private def parameter(path : String, function : Index::Declaration, name : String) : String?
    klass = @sources[path].syntax.class_rows[function.scope]? if name == function.params.first.name
    return (instance(Decl.new(path, klass, "#{path}\0#{klass.row}")) unless @sources[path].syntax.decorators.has_key?(function.row)) if klass
    node = home("#{path}\0#{function.row}\0#{name}", path, function.row)
    @params << node
    @names[node] << {path, name}
    node
  end

  # The only object of a class. Several share its code but not their mounts.
  private def instance(klass : Decl) : String?
    klass.key.tap { |node| @classes[node] = klass } if @made[klass.node.name] < 2
  end

  # `name` on an instance of `klass`: a method, or the object assigned to it.
  private def attribute(klass : Decl, name : String) : Value?
    member = binding(klass.path, name, klass.node.row, LATER)
    methods = @sources[klass.path].syntax.methods_by_scope[klass.node.row]?.try(&.map(&.row)) || [] of Int32
    bound = methods.flat_map { |row| @bindings[{klass.path, row, "self.#{name}"}]? || [] of Binding }.select(Index::Assignment)
    return member if member || bound.size != 1
    value(klass.path, bound.first.value, bound.first.scope, bound.first.start_byte, bound.first.kind).as?(String)
  end

  private def constructor?(path : String, text : String) : Bool
    head, dot, rest = text.partition('.')
    "#{@sources[path].syntax.imports.find(&.name.==(head)).try(&.target) || head}#{dot}#{rest}".matches?(CONSTRUCTOR)
  end

  private def call_value(path : String, call : Index::Call) : Value?
    key = "#{path}\0#{call.start_byte}-#{call.end_byte}"
    once(key) do
      next built(path, call.start_byte, call.scope) if constructor?(path, call.callee)
      decl = value(path, call.callee, call.scope, call.start_byte).as?(Decl) || next
      next if @sources[decl.path].syntax.decorators.has_key?(decl.node.row)
      home(key, path, call.scope)
      if @sources[decl.path].syntax.class_rows.has_key?(decl.node.row)
        object = instance(decl) || next
        attribute(decl, "__init__").as?(Decl).try { |init| bind(path, call, init, key) }
        next home(object, path, call.scope)
      end
      args = bind(path, call, decl, key)
      given = returned(decl).map { |node| args[node]? || node }
      next if given.all?(UNKNOWN)
      next given.first if given.size == 1 && (given != returned(decl) || !@home.has_key?(given.first))
      @given[key] = given
      key
    end
  end

  private def returned(decl : Decl) : Array(String)
    return @returned[decl.key] if @returned.has_key?(decl.key)
    @returned[decl.key] = [] of String
    returns = @sources[decl.path].uses.returns.select { |item| item.scope == decl.node.row && item.kind != "none" }
    @returned[decl.key] = returns.map { |item| value(decl.path, item.text, item.scope, item.start_byte, item.kind).as?(String) || UNKNOWN }.uniq!
  end

  private def bind(path : String, call : Index::Call, decl : Decl, result : String) : Hash(String, String)
    args = {} of String => String
    params = decl.node.params.skip(@sources[decl.path].syntax.class_rows.has_key?(decl.node.scope) ? 1 : 0)
    call.args.each_with_index do |item, index|
      break @open << decl.key if item.kind.ends_with?("_splat")
      param = item.keyword ? params.find(&.name.==(item.keyword)) : params[index]?
      next if param.nil? || param.name.starts_with?('*')
      node = parameter(decl.path, decl.node, param.name) || next
      args[node] = value(path, item.value, call.scope, item.start_byte, item.kind).as?(String) || UNKNOWN
      @edges << {args[node], "", node}
    end
    @sites[decl.key] << Site.new(args, result)
    args
  end

  private def built(path : String, start : Int32, scope : Int32?) : String
    home("#{path}\0#{start}", path, scope).tap { |node| @built << node }
  end

  private def home(node : String, path : String, scope : Int32?) : String
    @home[node] = "#{path}\0#{scope}" if @sources[path].syntax.function_rows.has_key?(scope)
    node
  end

  # Evaluates once, and to nil where a definition needs its own result.
  private def once(key : String, &) : Value?
    @memo.fetch(key) { @memo[key] = nil; @memo[key] = yield }
  end
end
