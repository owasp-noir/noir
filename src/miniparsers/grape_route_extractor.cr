require "./ruby_source_index"
require "./ruby_constant_table"
require "../utils/ruby_inflector"
require "../utils/url_path"

module Noir::GrapeRouteExtractor
  extend self

  alias Call = RubySourceIndex::Call
  alias Argument = RubySourceIndex::Argument
  alias Bindings = Hash(String, String)
  alias View = RubyConstantTable::View

  VERBS           = %w[get post put patch delete head options route]
  PREFIXES        = %w[resource resources namespace group segment route_param]
  SETTINGS        = %w[prefix route_prefix version mount]
  LOOPS           = %w[each each_with_index]
  LISTS           = %w[array string_array symbol_array]
  MAX_LOOP_OUTPUT = 20_000
  # `place`, nil when not certain, is to replace `prefixes` where it is `constant`.
  record Entry, call : Call, prefixes : Array(String), declared : Array(String), methods : Array(String), paths : Array(String), place : Place?, target = ""

  # Every mount path, the innermost prefix and version, then every namespace.
  record Place, prefix : String? = nil, version : String? = nil, constant : Bool = false, mount : String = "", spaces : Array(String) = [] of String do
    def +(other : Place) : Place
      Place.new(other.prefix || prefix, other.version || version, constant || other.constant, "#{mount}/#{other.mount}", spaces + other.spaces)
    end

    def parts : Array(String)
      ([mount, prefix.to_s, version.to_s] + spaces).flat_map { |part| URLPath.trimmed_segments(part) }
    end
  end
  record Mount, target : String, path : String

  def mount(call : Call) : Mount?
    return unless call.name == "mount" && call.receiver.empty?
    arg = call.arguments.first? || return
    target = arg.kind == "pair" ? arg.elements.first? : arg
    return unless target && target.kind.in?("constant", "scope_resolution")
    path = arg.kind == "pair" ? arg.elements.last? : call.keyword("at")
    Mount.new(target.text.lchop("::"), path.try(&.value).to_s)
  end

  def version(call : Call) : String?
    strategy = call.keyword("using").try(&.value)
    return if strategy && strategy != "path"
    call.arguments.first?.try(&.values.first?)
  end

  # Constants named where `call` adds to a path, or a loop around it.
  def constant_names(call : Call, calls : Array(Call)) : Array(String)
    return [] of String if call.in_method || !call.receiver.empty? || {VERBS, PREFIXES, SETTINGS}.none?(&.includes?(call.name))
    args = call.name == "mount" ? call.arguments.compact_map { |arg| arg.elements.last? if arg.elements.first?.try(&.value).in?(nil, "at") } : call.arguments.reject(&.kind.in?("pair", "hash"))
    (args.reject(&.value).map(&.text) + call.ancestors.compact_map { |id| calls[id]? }.select(&.name.in?(LOOPS)).map(&.receiver)).flat_map { |text| RubyConstantTable.search_names(text) }
  end

  # The innermost prefix and version at `call`, else at the end of `owner`'s body. nil when not certain.
  def settings_at(owner : String, call : Call?, calls : Array(Call), view : View) : Place?
    constant = false
    prefix, version = { {"prefix", "route_prefix"}, {"version"} }.map do |names|
      covering = calls.select { |item| names.includes?(item.name) && covers?(item, owner, call) }.reverse!
      return if covering.any?(&.conditional)
      covering.sort_by! { |item| {-item.ancestors.size, item.has_block ? 0 : 1} }.each do |item|
        using = item.keyword("using")
        break "" if using && using.value.try(&.!=("path"))
        return if (using && !using.value) || item.arguments.each_with_index.any? { |arg, at| arg.kind.in?(LISTS) || (at > 0 && !arg.kind.in?("pair", "hash") && !arg.value) }
        constant ||= !constant_names(item, [] of Call).empty?
        text = segment(item.arguments.first, item, view)
        break text if text
      end
    end
    Place.new(prefix, version, constant)
  end

  # Grape hands a mounted API what is set around it, before or after the mount.
  private def covers?(setting : Call, owner : String, call : Call?) : Bool
    return false if setting.owner != owner || setting.in_method || !setting.receiver.empty? || setting.arguments.first?.try(&.kind).in?(nil, "nil")
    return setting.ancestors.empty? && !setting.has_block unless call
    return (setting.start_byte...setting.end_byte).includes?(call.start_byte) if setting.has_block
    setting.ancestors == call.ancestors.first(setting.ancestors.size) && (call.name == "mount" || setting.start_byte < call.start_byte)
  end

  # What a setting's or mount's argument adds to the path, nil when nothing.
  private def segment(arg : Argument?, call : Call, view : View?) : String?
    arg = resolve(arg, call, view)
    # Of a version list, the first one, as for a literal list.
    arg = arg.elements.first? if arg && arg.kind == "array"
    return if arg.nil? || arg.kind == "nil"
    arg.string_template.try { |text| interpolate(text, Bindings.new) } || "{#{arg.text[/\w+/]?}}"
  end

  # `arg` as a literal, for one that reads constants. A variable of a loop over
  # a constant list, which `lists` holds, becomes a template for `interpolate`.
  private def resolve(arg : Argument?, call : Call, view : View?, lists = {} of String => Argument) : Argument?
    return arg if arg.nil? || arg.value || arg.kind.in?("pair", "hash")
    return Argument.new(arg.kind, arg.text, nil, arg.elements.compact_map { |item| resolve(item, call, view, lists) }) if arg.kind.in?(LISTS)
    return Argument.new("string", arg.text, "\#{#{arg.text}}", nil) if lists.has_key?(arg.text)
    value = view.try(&.call(arg.text, call.scope)) if arg.text.matches?(/[A-Z]/)
    return arg unless value && value.name
    items = value.items.try(&.map { |item| Argument.new("string", item, item, nil) })
    Argument.new(value.null ? "nil" : items ? "array" : "string", arg.text, (value.text unless value.null || items), items)
  end

  def concern_names(index : RubySourceIndex) : Array(String)
    owners = index.calls.select do |call|
      call.name == "extend" && call.arguments.any? { |arg| arg.text.lchop("::") == "ActiveSupport::Concern" }
    end.map(&.owner)
    index.calls.compact_map do |call|
      next unless owners.includes?(call.owner) && VERBS.includes?(call.name) && call.has_block
      call.owner if call.ancestors.any? { |id| index.calls[id].name == "included" }
    end.uniq!
  end

  def extract(index : RubySourceIndex, view : View? = nil) : Array(Entry)
    pending = {} of Tuple(String, Array(Int32)) => Array(String)
    settings = {} of String => Tuple(String, String)
    entries = [] of Entry
    setting_calls = index.calls.select(&.name.in?(SETTINGS))
    index.calls.each do |call|
      next if call.in_method || !call.receiver.empty?
      parents = call.ancestors.map { |id| index.calls[id] }
      next if parents.any? { |parent| VERBS.includes?(parent.name) && parent.receiver.empty? }
      key = {call.owner, call.ancestors}
      prefix, ver = settings[call.owner]? || {"", ""}
      lists = constant_lists(parents, view)
      case call.name
      when "params"
        next unless call.has_block
        declarations = RubySourceIndex.parse(call.body.to_s).calls
        pending[key] = declarations.select(&.name.in?("requires", "optional")).compact_map(&.arguments.first?.try(&.value))
        next
      when "prefix", "route_prefix"
        settings[call.owner] = {call.arguments.first?.try(&.value).to_s, ver}
        next
      when "version"
        settings[call.owner] = {prefix, version(call) || ver}
        next
      when "include", "mount"
        methods = [] of String
        paths = [] of String
      else
        next unless VERBS.includes?(call.name) && call.has_block
        methods = call.name == "route" ? call.arguments.first?.try(&.values) || [] of String : [call.name]
        next if methods.empty? || call.arguments.first?.try(&.kind) == "regex"
        methods = methods.map { |verb| verb == "*" ? "ANY" : verb.upcase }.uniq!
        arg = call.arguments[call.name == "route" ? 1 : 0]?
        next if arg.try(&.kind) == "regex"
        paths = resolve(arg, call, view, lists).try { |known| path_values(known, view) } || [""]
      end
      declared = (pending.delete(key) if call.name != "mount") || [] of String
      around = view.try { |known| settings_at(call.owner, call, setting_calls, known) }
      constant = [call, *parents].any? { |item| !constant_names(item, index.calls).empty? }
      bindings(parents, lists).each do |env|
        return entries if entries.size >= MAX_LOOP_OUTPUT
        parts = [prefix, ver]
        parents.each do |parent|
          next unless PREFIXES.includes?(parent.name)
          first = resolve(parent.arguments.first?, parent, view, lists) || next
          if parent.name == "route_param"
            first.value.try { |value| parts << "{#{interpolate(value, env).delete("{}")}}" }
          elsif value = first.string_template
            parts << interpolate(value, env)
          elsif first.kind.in?("identifier", "call")
            parts << variable(first.text, env)
          elsif unknown = unknown_segment(first, view)
            parts << unknown
          end
        end
        place = around.try(&.+(Place.new(constant: constant, spaces: parts[2..])))
        next entries << Entry.new(call, parts, declared, methods, paths.map { |path| interpolate(path, env) }, place) unless call.name == "mount"
        call.arguments.flat_map { |item| item.kind == "hash" ? item.elements : [item] }.each do |item|
          target, path = item.kind == "pair" ? {item.elements.first, item.elements.last?} : {item, call.keyword("at")}
          next unless target.kind.in?("constant", "scope_resolution")
          entries << Entry.new(call, parts, declared, methods, paths, place.try(&.+(Place.new(mount: segment(path, call, view).to_s))), target.text)
        end
      end
    end
    entries
  end

  # A placeholder for an expression over constants that has no certain value.
  private def unknown_segment(arg : Argument, view : View?) : String?
    return if view.nil? || arg.string_template || arg.kind.in?("nil", "pair", "hash", "regex") || arg.kind.in?(LISTS)
    arg.text[/(?<!\w)[A-Z]\w*/]?.try { |name| "{#{name}}" }
  end

  private def path_values(arg : Argument, view : View?) : Array(String)
    if arg.kind.in?("array", "string_array", "symbol_array")
      arg.elements.compact_map(&.string_template)
    else
      name = arg.text[/\A[a-z_]\w*/]? if arg.kind.in?("identifier", "call")
      [arg.string_template || unknown_segment(arg, view) || name.try { |text| "{#{text}}" } || ""]
    end
  end

  # Constant lists by block parameter, one no inner block takes or sets.
  private def constant_lists(parents : Array(Call), view : View?) : Hash(String, Argument)
    taken = parents.flat_map(&.parameters)
    parents.each_with_object({} of String => Argument) do |parent, lists|
      name = parent.parameters.first? || next
      next if !parent.name.in?(LOOPS) || !parent.receiver.matches?(RubyConstantTable::NAME) || taken.count(name) > 1 || parent.body.to_s.matches?(RubyConstantTable.change_pattern([name]))
      list = resolve(Argument.new("constant", parent.receiver, nil, nil), parent, view)
      lists[name] = list if list && list.kind == "array"
    end
  end

  private def bindings(parents : Array(Call), lists : Hash(String, Argument)) : Array(Bindings)
    result = [Bindings.new]
    parents.select(&.name.in?("each", "each_with_index")).first(2).each do |loop_call|
      name = loop_call.parameters.first? || next
      collection = loop_call.collection || lists[name]? || next
      elements = collection.elements
      next if elements.empty? || elements.size > 50
      values = elements.compact_map { |item| item.kind == "pair" ? item.elements.first?.try(&.value) : item.value }
      next unless values.size == elements.size
      result = result.flat_map { |env| values.map { |value| env.merge({name => value}) } }
    end
    result
  end

  private def variable(expr : String, env : Bindings) : String
    name = expr.split('.').first.strip
    value = env[name]? || return "{#{name}}"
    expr.ends_with?(".pluralize") ? RubyInflector.pluralize(value) : value
  end

  private def interpolate(text : String, env : Bindings) : String
    text.gsub(/#\{\s*([a-z_]\w*(?:\.(?:pluralize|to_s|to_sym))?)\s*\}/) { variable($~[1], env) }
  end
end
