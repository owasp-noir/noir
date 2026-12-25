require "./php_calls"
require "../utils/char_offsets"

# Resolve group nesting by closure spans, without cutting snippets out of
# the source. Calls inside a registered handler are not registrations.
class Noir::PhpRouteExtractor
  alias Parser = PhpBlockParser
  record Route, call : Parser::Call, path : String, methods : Array(String),
    prefixes : Array(String), line : Int32, body : String?, body_line : Int32?

  getter parser : Parser
  getter? truncated = false

  def initialize(source : String)
    @parser = Parser.new(source)
    @offsets = CharOffsets.new(source)
  end

  def routes(receiver : String?, methods : Array(String), depth_limit : Int32, operator = "->") : Array(Route)
    routes = [] of Route
    groups = [] of Tuple(Int32, String)
    skip_to = 0
    parser.calls.each do |call|
      next if call.start < skip_to || call.operator != operator
      next unless receiver ? call.receiver.split('\\').last == receiver : call.receiver.starts_with?('$')
      while !groups.empty? && call.start >= groups.last.first
        groups.pop
      end
      verb = call.name.upcase
      if verb.in?("GROUP", "ADDGROUP")
        closure = parser.closure(call.argument(1, "callable", "callback", "routes")) || next
        if groups.size >= depth_limit
          @truncated = true
          skip_to = closure.stop
          next
        end
        attributes = call.argument(0, "pattern", "attributes", "prefix")
        prefix = parser.route_literal(attributes)
        unless prefix
          entry = parser.entries(attributes).find { |item| parser.literal(item.key) == "prefix" }
          prefix = entry.try { |item| parser.route_literal(item.value) }
        end
        groups << {closure.stop, prefix.to_s}
        skip_to = closure.body.begin
        next
      end

      multiple = verb.in?("MAP", "ADDROUTE")
      next unless methods.includes?(verb)
      verbs = multiple ? parser.strings(call.argument(0, "methods", "method")).map(&.upcase).uniq! : [verb]
      pos = multiple ? 1 : 0
      path = parser.route_literal(call.argument(pos, "pattern", "uri", "rule", "path", "name", "route")) || next
      handler = call.argument(pos + 1, "callable", "action", "handler", "route", "controller") || next
      closure = parser.closure(handler)
      routes << Route.new(call, path, verbs, groups.map(&.last), @offsets.line(call.start),
        closure.try { |node| parser.text(node.body) }, closure.try { |node| @offsets.line(node.body.begin) })
      skip_to = call.stop
    end
    routes
  end
end
