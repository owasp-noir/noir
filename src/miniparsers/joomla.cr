require "./php_calls"
require "../utils/char_offsets"
require "../utils/url_path"

class Noir::Joomla
  record Route, path : String, method : String, line : Int32
  MOUNT        = "/api/index.php"
  ROUTE_IMPORT = /(?i)\buse\s+\\?Joomla\\Router\\Route(?:\s+as\s+(\w+))?\s*;/
  PLUGIN       = /(?i)\bJoomla\\(?:CMS\\(?:Router\\ApiRouter|Event\\Application\\BeforeApiRouteEvent|Plugin\\CMSPlugin)|Router\\Route|Plugin\\WebServices\\)/
  VERBS        = %w[GET POST PUT PATCH DELETE HEAD OPTIONS]

  def initialize(source : String)
    @php = PhpBlockParser.new(source)
    @code = @php.lexer.masked.join
    @offsets = CharOffsets.new(source)
  end

  def routes : Array(Route)
    result = [] of Route
    return result unless @code.matches?(PLUGIN)
    imported = ROUTE_IMPORT.match(@code)
    name = imported.try { |m| m[1]? || "Route" }
    @php.calls.each do |call|
      next unless call.operator == "->"
      case call.name.downcase
      when "createcrudroutes"
        base = route_path(call.argument(0, "baseName")) || next
        line = @offsets.line(call.start)
        %w[GET POST].each { |verb| result << Route.new(base, verb, line) }
        member = URLPath.absolute_join(base, "{id}")
        %w[GET PATCH DELETE].each { |verb| result << Route.new(member, verb, line) }
      when "addroutes", "addroute"
        arg = call.argument(0, "routes", "route") || next
        span = registration_span(arg, call) || next
        custom_routes(result, span, name)
      end
    end
    result
  end

  # Follow a local route list only as far as its most recent assignment in
  # the registering function. Unregistered Route objects are not endpoints.
  private def registration_span(arg, call) : PhpBlockParser::Span?
    variable = @php.simple_variable(arg) || return arg
    scope = @php.code_unit_at(call.start)
    start = scope.try(&.body.begin) || 0
    assignment = /\$#{Regex.escape(variable)}\s*=(?!=|>)\s*/
    value = nil
    @code[start...call.start].scan(assignment) do |match|
      pos = start + match.end(0)
      value = pos if @php.code_unit_at(pos) == scope
    end
    value.try { |pos| @php.assignment_value(pos) }
  end

  private def custom_routes(result, span, name)
    # Calls are ordered by their opening parenthesis. Limit both the
    # search and each constructor prefix to the current registration.
    calls = @php.calls
    i = calls.bsearch_index { |call| call.open >= span.begin } || return
    start = span.begin
    while route = calls[i]?
      break if route.open >= span.end
      i += 1
      next if route.start < start || route.stop > span.end
      next unless route.operator.empty?
      next unless route.name == name || route.name == "Route"
      before = @php.lexer.masked[start...route.start].join
      start = route.open + 1
      next unless (route.name == name && before.matches?(/\bnew\s+\z/i)) ||
                  before.matches?(/\bnew\s+\\?Joomla\\Router\\\z/i)
      path = route_path(route.argument(1, "pattern", "path")) || next
      @php.strings(route.argument(0, "methods")).each do |verb|
        method = verb.upcase
        next unless VERBS.includes?(method)
        result << Route.new(path, method, @offsets.line(route.start))
      end
    end
  end

  private def route_path(span)
    path = @php.route_literal(span) || return
    return if path.empty? || path.includes?('$')
    URLPath.absolute_join(MOUNT, path.gsub(/(?<=\/):([A-Za-z_]\w*)/, "{\\1}"))
  end
end
