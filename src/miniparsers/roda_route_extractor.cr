require "./ruby_source_index"

module Noir::RodaRouteExtractor
  extend self

  VERBS = %w[get post put delete patch head options root]

  record Route, path : String, method : String, params : Array(String), request : String, handler : RubySourceIndex::Call
  private record Segment, text : String, param : String?, optional : Bool

  def extract(source : String) : Array(Route)
    routes = [] of Route
    index = RubySourceIndex.parse(source)
    index.calls.each do |call|
      next unless VERBS.includes?(call.name)
      parents = call.ancestors.map { |id| index.calls[id] }
      root = parents.rindex { |parent| parent.name == "route" && parent.receiver.empty? }
      next unless root
      request = parents[root].parameters.first? || "r"
      next unless call.receiver == request
      scopes = parents[(root + 1)..].select { |parent| parent.receiver == request && parent.name.in?("on", "is") }
      segments = (scopes << call).flat_map { |scope| matchers(scope) }
      method = call.name == "root" ? "GET" : call.name.upcase
      variants = [segments]
      variants.unshift(segments.reject(&.optional)) if segments.any?(&.optional)
      variants.each do |parts|
        path = parts.flat_map(&.text.split('/')).map(&.strip).reject(&.empty?).join('/')
        routes << Route.new("/#{path}", method, parts.compact_map(&.param), request, call)
      end
    end
    routes
  end

  private def matchers(call : RubySourceIndex::Call) : Array(Segment)
    capture = 0
    call.arguments.compact_map do |arg|
      optional = false
      if arg.kind == "array"
        optional = arg.elements.any?(&.kind.==("true"))
        arg = arg.elements.find { |item| item.kind != "true" } || next
      end
      case arg.kind
      when "simple_symbol", "constant", "scope_resolution"
        name = arg.value || call.parameters[capture]?
        capture += 1
        Segment.new("{#{name}}", name, optional) if name
      when "string"
        arg.value.try { |path| Segment.new(path, nil, optional) }
      end
    end
  end
end
