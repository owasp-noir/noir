require "./ruby_source_index"
require "../utils/ruby_inflector"

module Noir::GrapeRouteExtractor
  extend self

  alias Call = RubySourceIndex::Call
  alias Argument = RubySourceIndex::Argument
  alias Bindings = Hash(String, String)

  VERBS           = %w[get post put patch delete head options route]
  PREFIXES        = %w[resource resources namespace group segment route_param]
  MAX_LOOP_OUTPUT = 20_000
  record Entry, call : Call, prefixes : Array(String), declared : Array(String), methods : Array(String), paths : Array(String)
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

  def concern_names(index : RubySourceIndex) : Array(String)
    owners = index.calls.select do |call|
      call.name == "extend" && call.arguments.any? { |arg| arg.text.lchop("::") == "ActiveSupport::Concern" }
    end.map(&.owner)
    index.calls.compact_map do |call|
      next unless owners.includes?(call.owner) && VERBS.includes?(call.name) && call.has_block
      call.owner if call.ancestors.any? { |id| index.calls[id].name == "included" }
    end.uniq!
  end

  def extract(index : RubySourceIndex) : Array(Entry)
    pending = {} of Tuple(String, Array(Int32)) => Array(String)
    settings = {} of String => Tuple(String, String)
    entries = [] of Entry
    index.calls.each do |call|
      next if call.in_method || !call.receiver.empty?
      parents = call.ancestors.map { |id| index.calls[id] }
      next if parents.any? { |parent| VERBS.includes?(parent.name) && parent.receiver.empty? }
      key = {call.owner, call.ancestors}
      prefix, ver = settings[call.owner]? || {"", ""}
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
      when "include"
        methods = [] of String
        paths = [] of String
      else
        next unless VERBS.includes?(call.name) && call.has_block
        methods = call.name == "route" ? call.arguments.first?.try(&.values) || [] of String : [call.name]
        next if methods.empty? || call.arguments.first?.try(&.kind) == "regex"
        methods = methods.map { |verb| verb == "*" ? "ANY" : verb.upcase }.uniq!
        arg = call.arguments[call.name == "route" ? 1 : 0]?
        next if arg.try(&.kind) == "regex"
        paths = arg ? path_values(arg) : [""]
      end
      declared = pending.delete(key) || [] of String
      bindings(parents).each do |env|
        return entries if entries.size >= MAX_LOOP_OUTPUT
        parts = [prefix, ver]
        parents.each do |parent|
          next unless PREFIXES.includes?(parent.name)
          first = parent.arguments.first? || next
          if parent.name == "route_param"
            first.value.try { |value| parts << "{#{value}}" }
          elsif value = first.string_template
            parts << interpolate(value, env)
          elsif first.kind.in?("identifier", "call")
            parts << variable(first.text, env)
          end
        end
        entries << Entry.new(call, parts, declared, methods, paths.map { |path| interpolate(path, env) })
      end
    end
    entries
  end

  private def path_values(arg : Argument) : Array(String)
    if arg.kind.in?("array", "string_array", "symbol_array")
      arg.elements.compact_map(&.string_template)
    else
      [arg.string_template.to_s]
    end
  end

  private def bindings(parents : Array(Call)) : Array(Bindings)
    result = [Bindings.new]
    parents.select(&.name.in?("each", "each_with_index")).first(2).each do |loop_call|
      name = loop_call.parameters.first? || next
      collection = loop_call.collection || next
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
