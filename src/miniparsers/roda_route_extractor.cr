require "./ruby_body_extractor"

module Noir::RodaRouteExtractor
  extend self

  alias Call = RubySourceIndex::Call
  alias Argument = RubySourceIndex::Argument
  VERBS        = %w[get post put delete patch head options trace link unlink root]
  MAX_VARIANTS = 256

  record Route, path : String, method : String, params : Array(String), request : String, handler : Call, shadowed : Array(String)? = nil
  private record Path, text : String, params : Array(String), capture : Int32 = 0
  private record Scope, request : String, owner : Int32?, paths : Array(Path), methods : Array(String)? = nil,
    terminal : Bool = false, shadowed : Array(String)? = nil

  def parameters(route : Route) : Array(RubyRequestExtractor::Parameter)
    body = route.handler.body || return [] of RubyRequestExtractor::Parameter
    request = route.request
    collections = {
      "params" => "query", "#{request}.params" => "query", "#{request}.cookies" => "cookie",
      "#{request}.GET" => "query", "#{request}.POST" => "form", "#{request}.env" => "rack_env",
    }
    collections.delete("params") if request == "params"
    fields = RubyRequestExtractor.extract(body, collections, shadowed: route.shadowed)
    unless route.shadowed.try(&.includes?(request))
      fields.concat(RubyBodyExtractor.extract(body, request))
    end
    fields.uniq!
  end

  def extract(source : String) : Array(Route)
    routes = [] of Route
    # Calls are indexed in preorder. Keep one context per ancestor depth so
    # siblings share their prefix and never inherit one another's captures.
    stack = [] of Scope?
    RubySourceIndex.parse(source).calls.each do |call|
      while stack.size > call.ancestors.size
        stack.pop
      end
      parent = stack.last?
      stack << descend(call, parent, routes)
    end
    routes
  end

  private def descend(call : Call, parent : Scope?, routes : Array(Route)) : Scope?
    return if call.in_method
    return parent unless call.has_block
    if call.name == "route" && call.receiver.in?("", "self", "Roda", "::Roda")
      request = call.parameters.first? || "request"
      return Scope.new(request, call.scope, [Path.new("", [] of String)])
    end
    return unless parent && parent.owner == call.scope
    request = parent.request
    shadowed = call.parameters.includes?(request)
    hidden = parent.shadowed
    if call.parameters.any? { |name| name == request || name.in?("params", "request") }
      hidden = hidden ? hidden + call.parameters : call.parameters
    end
    branch = call.name.in?("on", "is")
    unless call.receiver == request && (branch || VERBS.includes?(call.name))
      return if shadowed
      return hidden == parent.shadowed ? parent : parent.copy_with(shadowed: hidden)
    end

    methods = parent.methods
    if call.arguments.any?(&.kind.in?("pair", "hash")) && (constraint = call.keyword("method"))
      # A dynamic member can allow additional methods. Only narrow the
      # enclosing set when the complete list is known.
      if allowed = known_methods(constraint)
        methods = methods ? methods & allowed : allowed
        return if methods.empty?
      end
    end
    unless branch
      method = call.name == "root" ? "GET" : call.name.upcase
      return if methods && !methods.includes?(method)
      return if call.name == "root" && (parent.terminal || !call.arguments.empty?)
    end

    paths = matchers(call, parent)
    return if paths.empty?
    if method
      paths.each do |path|
        routes << Route.new(path.text.empty? ? "/" : path.text, method, path.params.dup, request, call, hidden)
      end
      # With arguments a verb consumes the entire remaining path. Without
      # arguments it may enclose another branch for the same HTTP method.
      return if !call.arguments.empty? || call.name == "root"
      methods = [method]
    end
    return if shadowed
    Scope.new(request, call.scope, paths, methods, parent.terminal || call.name == "is", hidden)
  end

  private def known_methods(arg : Argument) : Array(String)?
    if arg.kind.in?("array", "string_array", "symbol_array")
      arg.elements.map { |item| item.value.try(&.upcase) || return }
    elsif value = arg.value
      [value.upcase]
    end
  end

  private def matchers(call : Call, parent : Scope) : Array(Path)
    paths = parent.paths
    first = true
    call.arguments.each do |arg|
      next if arg.kind.in?("true", "pair", "hash")
      choices = nil
      seen = nil
      if arg.kind.in?("array", "string_array", "symbol_array")
        choices = arg.elements
        seen = Set(Path).new
        # A true matcher always wins over anything after it. Keep the bare
        # prefix first, as in the original optional-segment output.
        if stop = choices.index(&.kind.==("true"))
          choices = choices.first(stop).unshift(choices[stop])
        end
      end
      expanded = [] of Path
      paths.each do |path|
        path = path.copy_with(capture: 0) if first
        if choices && seen
          choices.each do |choice|
            if value = append(path, choice, call, true, parent.terminal)
              expanded << value if seen.add?(value)
              break if expanded.size >= MAX_VARIANTS
            end
          end
        elsif value = append(path, arg, call, false, parent.terminal)
          expanded << value
        end
        break if expanded.size >= MAX_VARIANTS
      end
      return expanded if expanded.empty?
      paths = expanded
      first = false
    end
    paths
  end

  private def append(path : Path, arg : Argument, call : Call, alternative : Bool, terminal : Bool) : Path?
    return path if arg.kind == "true"
    return if terminal
    case arg.kind
    when "simple_symbol", "delimited_symbol", "bare_symbol"
      name = arg.value || return
    when "constant", "scope_resolution"
      name = call.parameters[path.capture]? || "param#{path.params.size + 1}"
    when "string", "bare_string"
      part = arg.path_template || return
      part = part.split('/').map(&.strip).reject(&.empty?).join('/') if part.includes?('/')
      part = part.strip
      text = part.empty? ? path.text : "#{path.text}/#{part}"
      # Roda yields strings matched through an array, but not plain strings.
      return Path.new(text, path.params, path.capture + (alternative ? 1 : 0))
    else
      # An unresolved matcher is not evidence of a route at the bare prefix.
      return
    end
    Path.new("#{path.text}/{#{name}}", path.params + [name], path.capture + 1)
  end
end
