require "yaml"
require "./php_calls"
require "./php_names"
require "../utils/char_offsets"

# Symfony's PHP routing configuration, read as the entries its YAML form
# holds: `return Routes::config([...])`, a plain `return [...]`, a returned
# closure that takes the RoutingConfigurator, or a Kernel's
# `configureRoutes(RoutingConfigurator $routes)`.
#
# An entry is `certain` when every request sees exactly it. One that a
# condition, a loop or an unpacked array may add or change is not, and a part
# that is not literal is a NUL, for the caller to refuse.
class Noir::SymfonyPhpRoutes
  # One entry of a routing file, whatever format declares it. Its name holds a
  # NUL for each part that is not literal. `environment`
  # is the one its `when@<env>` block names, `group` that of its
  # `SymfonyRouteNames::Step`.
  record Entry, name : String?, value : YAML::Any, line : Int32? = nil, environment : String? = nil,
    certain : Bool = true, group : UInt64 = 0_u64

  alias Fields = Hash(YAML::Any, YAML::Any)
  private alias Span = PhpBlockParser::Span

  # NUL cannot be part of a path, a method or a file name.
  UNREADABLE = YAML::Any.new("\0")

  CONFIGURATORS = "Symfony\\Component\\Routing\\Loader\\Configurator\\"
  REQUEST       = "Symfony\\Component\\HttpFoundation\\Request"

  # YamlFileLoader::AVAILABLE_KEYS, plus an alias's two.
  ENTRY_KEYS = Set{"resource", "type", "prefix", "path", "host", "schemes", "methods", "defaults", "requirements",
                   "options", "condition", "controller", "name_prefix", "trailing_slash_on_root", "locale", "format",
                   "utf8", "exclude", "stateless", "alias", "deprecated"}

  # Fluent options that change neither a path, a method nor a handler.
  NEUTRAL_CALLS = Set{"requirements", "options", "utf8", "condition", "host", "schemes", "format", "stateless"}

  # Arrays and calls nested deeper than any routing file's are not read.
  MAX_DEPTH = 32

  # A loop over a longer array may give a route any name.
  MAX_NAMES = 64

  # What a RoutingConfigurator offers. An untyped parameter used for anything
  # else is another framework's.
  CONFIGURATOR_CALLS = Set{"add", "import", "collection", "alias", "env", "withPath"}

  # `use MicroKernelTrait { configureRoutes as private defaultRoutes; }`. The
  # block parser reads on to the next `;`, past the methods that follow.
  TRAIT_RULES_RE    = /\buse\s+[\w\\,\s]*\w\s*\{[^}]*\}/
  DEFAULT_ROUTES_RE = /\bconfigureRoutes\s+as\s+(?:(?:private|protected|public)\s+)?(\w+)\s*;/

  # The `configureRoutes` of the Kernel that Symfony 5.1 to 5.3 generates:
  # YAML files, then config/routes.php when there is no config/routes.yaml.
  # Without blanks, the variable named `$r`.
  STOCK_ROUTES = [
    %q(else{$r->import('../config/{routes}.php');}),
    %q(elseif(is_file($path=dirname(__DIR__).'/config/routes.php')){(require$path)($r->withPath($path),$this);}),
  ].map do |main|
    %q($r->import('../config/{routes}/'.$this->environment.'/*.yaml');$r->import('../config/{routes}/*.yaml');) +
      %q(if(is_file(dirname(__DIR__).'/config/routes.yaml')){$r->import('../config/routes.yaml');}) + main
  end

  # A collection, or the configurator itself (no parent). Routes added
  # through one entry of `prefixes` per locale carry it already; `prefix` is
  # put in front of every route when the collection closes.
  class Scope
    getter parent : Scope?
    getter name : String
    getter template = Fields.new
    getter prefix : String = ""
    getter prefixes : Hash(String, String)? = nil
    property? readable : Bool
    # Whether a variable holds the collection, which adds its routes to the
    # parent only when it goes out of scope.
    property? held = false

    def initialize(@parent = nil, @name = "", @readable = true)
    end

    def prefix=(value : YAML::Any) : Nil
      @prefixes = nil
      if (text = value.as_s?) && value != UNREADABLE
        @prefix = text
      elsif localized = SymfonyPhpRoutes.localize(@parent.try(&.prefixes), value)
        @prefixes = localized
      else
        @readable = false
      end
    end

    # RouteCollection::addPrefix, innermost collection first.
    def rebase(path : String) : String
      parts = ["/#{path.lstrip('/')}"]
      each_enclosing do |scope|
        prefix = scope.prefix.strip.strip('/')
        parts << "/#{prefix}" unless scope.prefixes || prefix.empty?
      end
      parts.reverse!.join
    end

    def group : UInt64
      each_enclosing { |scope| return scope.object_id if scope.held? }
      0_u64
    end

    def usable? : Bool
      each_enclosing { |scope| return false unless scope.readable? }
      true
    end

    private def each_enclosing(& : Scope ->) : Nil
      scope = self
      while scope
        yield scope
        scope = scope.parent
      end
    end
  end

  # A route or an import, open to the calls chained on it.
  class Item
    getter scope : Scope
    getter name : String?
    getter line : Int32
    getter fields : Fields
    getter? import : Bool
    property? readable : Bool
    property? held = false

    def initialize(@scope, @name, @line, @fields, @import = false, @readable = true)
    end

    def group : UInt64
      held? ? object_id : scope.group
    end
  end

  def self.readable?(value : YAML::Any?) : Bool
    case raw = value.try(&.raw)
    when String then !raw.includes?('\0')
    when Array  then raw.all? { |item| readable?(item) }
    when Hash   then raw.all? { |key, item| readable?(key) && readable?(item) }
    else             true
    end
  end

  # Each locale's `outer` prefix followed by its own `value`. Nil when a part
  # is unreadable or the locales differ, which Symfony refuses.
  def self.localize(outer : Hash(String, String)?, value : YAML::Any) : Hash(String, String)?
    own = {} of String => String
    (value.as_h? || return).each { |locale, text| own[locale.as_s? || return] = text.as_s? || return }
    return if own.any? { |_, text| text.includes?('\0') }
    return own unless outer
    own.to_h { |locale, text| {locale, "#{outer[locale]? || return}#{text}"} } if own.size == outer.size
  end

  # Whether a Kernel's `configureRoutes` never hands its configurator on, so
  # that only its own imports load routing files.
  getter? replaces_defaults = false
  # Whether the kernel loads config/routes* the way MicroKernelTrait does,
  # before anything it adds itself.
  getter? loads_defaults = true
  # Whether config/routes.php is the only PHP file among those.
  getter? loads_main_only = false

  @variables = {} of String => Scope | Item
  @items = [] of Item
  @looped_names = {} of Tuple(String, Int32?) => Array(String)?
  @default_routes : String? = nil

  def initialize(content : String, @file : String)
    code = PhpLexer.new(content).without_comments(keep_docblocks: false)
    if file.ends_with?("Kernel.php")
      inherited = nil
      code = code.gsub(TRAIT_RULES_RE) do |rules|
        inherited ||= rules.match(DEFAULT_ROUTES_RE).try(&.[1]) if rules.includes?("MicroKernelTrait")
        "#{rules.rchop.gsub(/[^\n]/, ' ')};"
      end
      @default_routes = inherited
    end
    @parser = PhpBlockParser.new(code)
    @masked = @parser.lexer.masked.as(Array(Char))
    @source = CharOffsets.new(code)
    @imports = PhpNames.imports(code).as(Hash(String, String))
    @namespace = code.match(/\bnamespace\s+([\w\\]+)\s*[;{]/).try(&.[1]).as(String?)
  end

  # Nil when the file is not Symfony routing configuration.
  def entries : Array(Entry)?
    return kernel_entries if kernel?
    each_step(@parser.root) do |span, node|
      if node
        return if leaves?(node)
      elsif keyword = text(span).match(/\Areturn\b\s*/i)
        return returned((span.begin + keyword.end)...span.end)
      end
    end
    nil
  end

  private def kernel? : Bool
    @file.ends_with?("Kernel.php")
  end

  private def kernel_entries : Array(Entry)?
    found = nil
    moved = false
    @parser.each_node do |node|
      next unless node.kind.method?
      moved ||= node.name == "getConfigDir"
      next unless node.name == "configureRoutes"
      @loads_defaults = false
      next unless found.nil? && (variable = configurator(node))
      if STOCK_ROUTES.includes?(text(node.body).gsub(/\s+/, "").gsub("$#{variable}->", "$r->").gsub("\\dirname", "dirname"))
        @loads_defaults = @loads_main_only = true
        found = [] of Entry
        next
      end
      @replaces_defaults = !handed_on?(code_text(node.body), variable)
      found = walk(node, variable)
    end
    @loads_defaults = false if moved
    found
  end

  private def handed_on?(code : String, variable : String) : Bool
    code.matches?(/[(,]\s*\$#{variable}\s*[,)]/)
  end

  private def returned(span : Span) : Array(Entry)?
    if closure = @parser.closure(span)
      variable = configurator(closure, typed: false) if closure.stop == span.end
      return variable ? walk(closure, variable) : nil
    end
    if call = @parser.call_at(span)
      return unless call.operator == "::" && call.name == "config" && (list = call.argument(0, "config"))
      return unless qualify(call.receiver).in?("#{CONFIGURATORS}Routes", "#{CONFIGURATORS}RoutesReference")
      return listed(list)
    end
    found = listed(span)
    found if found && routing_shape?(found)
  end

  # Other frameworks return arrays from their `config/routes.php` too.
  private def routing_shape?(entries : Array(Entry)) : Bool
    known = entries.reject(&.value.==(UNREADABLE))
    !known.empty? && known.all? do |entry|
      keys = entry.value.as_h?.try(&.keys.map(&.as_s?)) || return false
      keys.all? { |key| key && ENTRY_KEYS.includes?(key) } && {"path", "resource", "alias"}.any? { |key| keys.includes?(key) }
    end
  end

  # The entries of an array. A repeated key keeps its last value, so an
  # unpacked array or a computed key puts those before it in doubt.
  private def listed(span : Span, environment : String? = nil) : Array(Entry)?
    return unless @parser.array_body(span)
    found = {} of String | Int32 => Array(Entry)
    undoubted = Set(String).new
    @parser.entries(span).each do |item|
      key = item.key
      next unless key || unpacked?(item.value)
      name = key.try { |own| evaluate(own) }
      open_name = key ? pattern(key) : "\0"
      doubt(found, undoubted, open_name) unless name
      undoubted << name if name
      start = (key || item.value).begin
      line = @source.line(start)
      found[name || start] = if environment.nil? && name && name.starts_with?("when@")
                               block = name.lchop("when@")
                               listed(item.value, block) || [Entry.new("\0", UNREADABLE, line, block, certain: false)]
                             else
                               fields = key ? value(item.value) : UNREADABLE
                               known = fields == UNREADABLE ? named_fields(item.value) : fields
                               [Entry.new(name || open_name, known, line, environment, certain: fields != UNREADABLE)]
                             end
    end
    found.values.flatten
  end

  # `undoubted` holds the names no earlier key has put in doubt.
  private def doubt(found : Hash(String | Int32, Array(Entry)), undoubted : Set(String), pattern : String) : Nil
    return if undoubted.empty?
    parts = pattern.split('\0', remove_empty: false)
    parts = ["", ""] if parts.size > 8 # Too open for the regex engine.
    keys = Regex.new("\\A#{parts.join(".*") { |part| Regex.escape(part) }}\\z")
    undoubted.reject! do |name|
      next false unless keys.matches?(name)
      found[name] = found[name].map(&.copy_with(certain: false))
      true
    end
  end

  # What an array that is not all literal still says of a route or an import.
  private def named_fields(span : Span) : YAML::Any
    fields = Fields.new
    @parser.entries(span).each do |item|
      name = item.key.try { |key| evaluate(key) } || next
      fields[YAML::Any.new(name)] = name == "resource" ? resource(item.value) : value(item.value)
    end
    {"path", "resource"}.any? { |key| fields.has_key?(YAML::Any.new(key)) } ? YAML::Any.new(fields) : UNREADABLE
  end

  private def unpacked?(span : Span) : Bool
    text(span).starts_with?("...")
  end

  # The variable of the first parameter when it is the RoutingConfigurator.
  # Symfony calls a returned closure with one whatever the parameter's type
  # is, so one that is not `typed` only has to be used like it.
  private def configurator(unit : PhpBlockParser::Node, typed : Bool = true) : String?
    head = unit.head || return
    if param = text(head).match(/\A\s*\??(\\?[\w\\]+)\s+\$(\w+)/)
      return param[2] if qualify(param[1].lchop('?')) == "#{CONFIGURATORS}RoutingConfigurator"
    end
    return if typed || !(param = text(head).match(/\A\s*(?:(?:mixed|object)\s+)?\$(\w+)\s*,?\s*\z/i))
    variable = param[1]
    used = code_text(unit.body).scan(/\$#{variable}\s*->\s*(\w+)/).map(&.[1])
    return if used.empty? || used.any? { |name| !CONFIGURATOR_CALLS.includes?(name) }
    # Other routers' `add` takes the path first.
    foreign = @parser.calls.any? do |call|
      call.name == "add" && call.receiver == "$#{variable}" && unit.body.includes?(call.open) &&
        (call.args.size < 2 || call.argument(0, "name").try { |name| pattern(name).starts_with?('/') })
    end
    variable unless foreign
  end

  # Run the statements every call executes, in order, up to one that may
  # leave the function.
  private def walk(unit : PhpBlockParser::Node, variable : String) : Array(Entry)
    @variables[variable] = Scope.new
    each_step(unit) do |span, node|
      if node
        next if node.code_unit? || node.kind.class?
        distrust(span)
        next unless leaves?(node)
        distrust(node.stop...unit.body.end)
        break
      elsif keyword = text(span).match(/\A(?:(return)|throw|exit|die|goto)\b\s*/i)
        run((span.begin + keyword.end)...span.end) if keyword[1]?
        break
      else
        run(span)
      end
    end
    collected
  end

  private def run(span : Span) : Nil
    code = text(span)
    if assigned = code.match(/\A\$(\w+)\s*=(?![=>])\s*/)
      value = (span.begin + assigned.end)...span.end
      target = resolve(value)
      distrust(value) unless target
      hold(target) if target
      target ? (@variables[assigned[1]] = target) : @variables.delete(assigned[1])
    elsif default_routes?(code)
      @loads_defaults = @items.empty?
    elsif code.matches?(/\Aunset\s*\(/i)
      code.scan(/\$(\w+)/) { |name| @variables.delete(name[1]) }
    elsif resolve(span).nil?
      distrust(span)
    end
  end

  # `$this->defaultRoutes($routes)`, the trait's own configureRoutes.
  private def default_routes?(code : String) : Bool
    return false unless (name = @default_routes) && (call = code.match(/\A\$this\s*->\s*(\w+)\s*\(\s*\$(\w+)\s*\)\z/))
    call[1] == name && @variables[call[2]]?.as?(Scope).try(&.parent.nil?) == true
  end

  private def hold(target : Scope | Item) : Nil
    if target.is_a?(Item)
      target.import? ? (target.held = true) : hold(target.scope)
    elsif target.parent
      target.held = true
    end
  end

  # What a variable, or a call chain on one, evaluates to.
  private def resolve(span : Span) : Scope | Item?
    if name = @parser.simple_variable(span)
      return @variables[name]?
    end
    first = @parser.calls.bsearch { |call| call.start >= span.begin }
    return unless first && first.start == span.begin && first.operator == "->" && first.receiver.starts_with?('$')
    target = @variables[first.receiver.lchop('$')]? || return
    chain = @parser.chain(first)
    return unless chain.last.stop == span.end
    chain.each { |call| target = apply(target, call) }
    target
  end

  private def apply(target : Scope | Item, call : PhpBlockParser::Call) : Scope | Item
    scope = target.is_a?(Scope) ? target : target.scope
    root = target.is_a?(Scope) && target.parent.nil?
    import = target.is_a?(Item) && target.import?
    case call.name
    when "add"
      # Only a collection hands its options to a route; one chained on
      # another route starts empty.
      return add(scope, target.is_a?(Scope) ? target.template.dup : Fields.new, call) unless import
    when "collection"
      return Scope.new(scope, "#{scope.name}#{name_pattern(call)}") if target.is_a?(Scope)
    when "import"
      return import(scope, call) if root
      note_import(call)
    when "alias", "env", "withPath"
      note_route(call) if call.name == "alias"
      # Not the configurator any more: what is chained on it is unknown.
      return Scope.new(scope, readable: false) unless import
    when "prefix"
      if target.is_a?(Scope) && !root
        target.prefix = value(call.argument(0, "prefix"))
        return target
      elsif import && !field?(target, "prefix")
        prefix = value(call.argument(0, "prefix"))
        # A locale set before it picks one of the prefixes.
        target.readable = false if field?(target, "locale") && prefix.as_s?.nil?
        store(target, "prefix", prefix)
        call.argument(1, "trailingSlashOnRoot").try { |flag| store(target, "trailing_slash_on_root", value(flag)) }
        return target
      end
    when "namePrefix"
      if import && !field?(target, "name_prefix")
        store(target, "name_prefix", value(call.argument(0, "namePrefix")))
        return target
      end
    when "methods", "controller", "locale"
      store(target, call.name, value(call.argument(0, call.name)))
      return target
    when "defaults"
      defaults = value(call.argument(0, "defaults"))
      if known = defaults.as_h?
        known[YAML::Any.new("_controller")]?.try { |controller| store(target, "controller", controller) }
        known[YAML::Any.new("_locale")]?.try { |locale| store(target, "locale", locale) }
      else
        store(target, "locale", UNREADABLE)
      end
      return target
    end
    return target if NEUTRAL_CALLS.includes?(call.name)
    return Scope.new(scope, readable: false) if root
    target.readable = false
    target
  end

  private def field?(target : Scope | Item, key : String) : Bool
    target.is_a?(Item) && target.fields.has_key?(YAML::Any.new(key))
  end

  private def store(target : Scope | Item, key : String, value : YAML::Any) : Nil
    (target.is_a?(Scope) ? target.template : target.fields)[YAML::Any.new(key)] = value
  end

  private def name_pattern(call : PhpBlockParser::Call) : String
    span = call.argument(0, "name")
    span ? pattern(span) : (call.args.empty? ? "" : "\0")
  end

  # The names a call in code that is not followed may use: the ones the loop
  # around it takes from a literal array, or its pattern.
  private def possible_names(call : PhpBlockParser::Call) : Array(String)
    variable = call.argument(0, "name").try { |span| @parser.simple_variable(span) }
    looped = variable.try do |name|
      loop_at = @parser.path(call.start).reverse_each.find { |node| node.kind.foreach? || node.code_unit? }.try(&.start)
      @looped_names.put_if_absent({name, loop_at}) { looped_names(name, call.start) }
    end
    looped || [name_pattern(call)]
  end

  private def looped_names(variable : String, pos : Int32) : Array(String)?
    @parser.path(pos).reverse_each do |node|
      return if node.code_unit?
      # Anything but a plain read may give the variable another value.
      return if code_text(node.body).matches?(/\$#{variable}\b\s*(?:\.=|(?![,).;\]]|\s))|&\s*\$#{variable}\b|\blist\s*\(|\]\s*=(?![=>])|\bas\s+(?:\$\w+\s*=>\s*)?(?:\[|\$#{variable}\b)/)
      next unless node.kind.foreach? && (head = node.head)
      next unless loop_of = code_text(head).match(/\A(\s*)(\S.*\S)\s+as\s+(?:\$(\w+)\s*=>\s*)?\$(\w+)\s*\z/m)
      key = loop_of[3]? == variable
      next unless key || loop_of[4] == variable
      first = head.begin + loop_of[1].size
      list = first...(first + loop_of[2].size)
      return unless @parser.array_body(list)
      items = @parser.entries(list)
      return if items.size > MAX_NAMES
      return items.map { |item| (key ? item.key : item.value).try { |span| evaluate(span) } || return }
    end
  end

  private def add(scope : Scope, fields : Fields, call : PhpBlockParser::Call) : Item
    path = value(call.argument(1, "path"))
    if prefixes = scope.prefixes
      # One path for every locale, or one of its own for each.
      path = YAML::Any.new(prefixes.to_h { |locale, _| {YAML::Any.new(locale), path} }) if path.as_s?
      localized = SymfonyPhpRoutes.localize(prefixes, path)
      path = localized ? YAML::Any.new(localized.to_h { |locale, text| {YAML::Any.new(locale), YAML::Any.new(text)} }) : UNREADABLE
    end
    fields[YAML::Any.new("path")] = path
    Item.new(scope, "#{scope.name}#{name_pattern(call)}", @source.line(call.open), fields).tap { |item| @items << item }
  end

  private def import(scope : Scope, call : PhpBlockParser::Call) : Item
    fields = Fields.new
    {"resource", "type", "", "exclude"}.each_with_index do |key, position|
      next if key.empty? || (argument = call.argument(position, key)).nil?
      fields[YAML::Any.new(key)] = key == "resource" ? resource(argument) : value(argument)
    end
    Item.new(scope, nil, @source.line(call.open), fields, import: true).tap { |item| @items << item }
  end

  # An import or a route that may or may not be added.
  private def note_import(call : PhpBlockParser::Call? = nil) : Nil
    fields = {YAML::Any.new("resource") => resource(call.try(&.argument(0, "resource")))}
    call.try(&.argument(1, "type")).try { |type| fields[YAML::Any.new("type")] = value(type) }
    @items << Item.new(Scope.new, nil, call ? @source.line(call.open) : 0, fields, import: true, readable: false)
  end

  # The same for a route. What is not a known collection may have any name in
  # front of its routes'.
  private def note_route(call : PhpBlockParser::Call) : Nil
    target = @variables[call.receiver.lchop('$')]?
    scope = target.is_a?(Item) ? target.scope : target
    possible_names(call).each do |name|
      @items << Item.new(scope || Scope.new, "#{scope ? scope.name : '\0'}#{name}", @source.line(call.open), Fields.new, readable: false)
    end
  end

  # Code that is not followed may change what a variable holds: a collection
  # it does more to than add routes is unknown from here on, and so is a
  # variable it assigns. A helper given the configurator can add anything.
  private def distrust(span : Span) : Nil
    code = code_text(span)
    if index = @parser.calls.bsearch_index { |call| call.start >= span.begin }
      @parser.calls.each(within: index..) do |call|
        break if call.start >= span.end
        next unless call.operator == "->"
        note_import(call) if call.name == "import"
        note_route(call) if call.name.in?("add", "alias")
      end
    end
    if @variables.any? { |name, target| target.is_a?(Scope) && target.parent.nil? && handed_on?(code, name) }
      note_import
      @items << Item.new(Scope.new, "\0", @source.line(span.begin), Fields.new, readable: false)
    end
    code.scan(/\$(\w+)/).map(&.[1]).uniq!.each do |name|
      target = @variables[name]? || next
      assigned = code.matches?(/\bas\b[^;{]*\$#{name}\b/)
      code.scan(/\$#{name}\b(?:\s*->\s*(\w+)|\s*(=)(?![=>]))?/) do |mention|
        if mention[2]?
          assigned = true
        elsif target.is_a?(Item) || !(target.parent.nil? || mention[1]?.in?("add", "collection", "alias"))
          target.readable = false
        end
      end
      @variables.delete(name) if assigned
    end
  end

  private def collected : Array(Entry)
    @items.map do |item|
      if !item.import? && (path = item.fields[YAML::Any.new("path")]?)
        localized = path.as_h?.try(&.transform_values { |text| rebased(item.scope, text) })
        item.fields[YAML::Any.new("path")] = localized ? YAML::Any.new(localized) : rebased(item.scope, path)
      end
      Entry.new(item.name, YAML::Any.new(item.fields), item.line, certain: item.readable? && item.scope.usable?, group: item.group)
    end
  end

  private def rebased(scope : Scope, path : YAML::Any) : YAML::Any
    (text = path.as_s?) ? YAML::Any.new(scope.rebase(text)) : path
  end

  # Yields each statement directly in `unit`: the span of a simple one
  # without its `;`, or the node of a compound one.
  private def each_step(unit : PhpBlockParser::Node, & : Span, PhpBlockParser::Node? ->) : Nil
    pos = unit.body.begin
    limit = unit.body.end
    index = 0
    while (pos = skip_blank(pos, limit)) < limit
      while (child = unit.children[index]?) && child.start < pos
        index += 1
      end
      node = unit.children[index]?
      if node && node.start == pos && !expression?(node)
        yield pos...node.stop, node
        pos = Math.max(node.stop, pos + 1)
        next
      end
      stop = pos
      while stop < limit && @masked[stop] != ';'
        stop = (@parser.close_of(stop) || stop) + 1
      end
      last = stop
      while last > pos && blank?(last - 1)
        last -= 1
      end
      yield pos...last, nil
      pos = stop + 1
    end
  end

  private def expression?(node : PhpBlockParser::Node) : Bool
    node.kind.closure? || node.kind.arrow_fn? || node.kind.match? || (node.kind.class? && node.name.nil?)
  end

  private def leaves?(node : PhpBlockParser::Node) : Bool
    return false if node.code_unit? || node.kind.class?
    code_text(node.start...node.stop).matches?(/\b(?:return|throw|exit|die|goto)\b/i)
  end

  # An array, a string, a flag or a number as the YAML loader would hold it.
  private def value(span : Span?, depth : Int32 = 0) : YAML::Any
    return UNREADABLE if span.nil? || depth > MAX_DEPTH
    if @parser.array_body(span)
      items = @parser.entries(span)
      list = [] of YAML::Any
      map = Fields.new
      items.each do |item|
        return UNREADABLE if unpacked?(item.value)
        if key = item.key
          name = evaluate(key) || return UNREADABLE
          map[YAML::Any.new(name)] = name == "resource" ? resource(item.value) : value(item.value, depth + 1)
        else
          list << value(item.value, depth + 1)
        end
      end
      return YAML::Any.new(list) if map.empty?
      return list.empty? ? YAML::Any.new(map) : UNREADABLE
    end
    if literal = evaluate(span)
      return YAML::Any.new(literal)
    end
    case code = text(span).downcase
    when "true", "false" then YAML::Any.new(code == "true")
    when "null"          then YAML::Any.new(nil)
    when /\A\d{1,9}\z/   then YAML::Any.new(code.to_i64)
    else                      UNREADABLE
    end
  end

  # An import's resource, or its `path` when it is an array.
  private def resource(span : Span?) : YAML::Any
    return UNREADABLE unless span
    read = value(span)
    return read if SymfonyPhpRoutes.readable?(read)
    named = @parser.entries(span).find { |item| item.key.try { |key| evaluate(key) } == "path" }
    YAML::Any.new(pattern(named ? named.value : span))
  end

  # A concatenation with a NUL in place of each part that is not literal.
  private def pattern(span : Span) : String
    pos = span.begin
    String.build do |io|
      while pos < span.end
        part, stop = operand(pos, span.end, 0) || {nil, pos}
        stop = skip_blank(stop, span.end)
        unless part && (stop == span.end || @masked[stop] == '.')
          stop = pos
          while stop < span.end && @masked[stop] != '.'
            return "\0" if @masked[stop] == '?'
            stop = (@parser.close_of(stop) || stop) + 1
          end
          part = interpolated(text(pos...stop).strip)
        end
        io << part
        pos = skip_blank(stop + 1, span.end)
      end
    end
  end

  private def interpolated(token : String) : String
    return "\0" if !token.starts_with?('"') || !token.ends_with?('"') || token.includes?('\\')
    token[1...-1].gsub(/\{\$[^}]*\}|\$\{[^}]*\}|\$\w+(?:->\w+|\[[^\]]*\])?/, "\0")
  end

  # A string made only of literals, class names, `__DIR__` and `dirname()`.
  private def evaluate(span : Span, depth : Int32 = 0) : String?
    return if depth > MAX_DEPTH
    pos = span.begin
    String.build do |io|
      loop do
        part, stop = operand(pos, span.end, depth) || return
        io << part
        pos = skip_blank(stop, span.end)
        break if pos >= span.end
        return unless @masked[pos] == '.'
        pos = skip_blank(pos + 1, span.end)
      end
    end
  end

  private def operand(pos : Int32, limit : Int32, depth : Int32) : Tuple(String, Int32)?
    if token = @parser.lexer.spans.bsearch { |(_, start, _)| start >= pos }
      kind, start, stop = token
      if start == pos
        return unless kind == :string && stop <= limit
        return unquote(text(start...stop)).try { |string| {string, stop} }
      end
    end
    return unless word = text(pos...limit).match(/\A\\?[A-Za-z_][\w\\]*(?:::(\w+))?/)
    stop = pos + word.end
    case word[0].lchop('\\')
    when "__DIR__"  then {File.dirname(@file), stop}
    when "__FILE__" then {@file, stop}
    when "dirname"
      call = @parser.calls.bsearch { |candidate| candidate.open >= stop }
      return unless call && skip_blank(stop, limit) == call.open
      path = call.argument(0, "path").try { |argument| evaluate(argument, depth + 1) } || return
      levels = call.argument(1, "levels").try { |argument| text(argument).to_i? || return } || 1
      levels.clamp(0, 64).times { path = File.dirname(path) }
      {path, call.stop}
    else
      constant = word[1]? || return
      klass = qualify(word[0].rpartition("::").first)
      if constant == "class"
        {klass, stop} unless word[0].matches?(/\A(?:self|static|parent)::/i)
      elsif klass == REQUEST && constant.starts_with?("METHOD_")
        {constant.lchop("METHOD_"), stop}
      end
    end
  end

  # Nil for a double-quoted string that interpolates or uses an escape other
  # than an escaped backslash, quote or dollar sign.
  private def unquote(token : String) : String?
    body = token[1...-1]
    return body.gsub(/\\([\\'])/, "\\1") if token.starts_with?('\'')
    return if body.gsub(/\\[\\"$]/, "").matches?(/\$[A-Za-z_{]|\{\$|\\[nrtvefxu0-7]/)
    body.gsub(/\\([\\"$])/, "\\1")
  end

  private def qualify(name : String) : String
    PhpNames.qualify(name, @imports, @namespace)
  end

  private def text(span : Span) : String
    @source.slice(span.begin, span.end)
  end

  private def code_text(span : Span) : String
    @masked[span].join
  end

  private def blank?(pos : Int32) : Bool
    @masked[pos].whitespace? && !@parser.lexer.literal?(pos)
  end

  private def skip_blank(pos : Int32, limit : Int32) : Int32
    while pos < limit && blank?(pos)
      pos += 1
    end
    pos
  end
end
