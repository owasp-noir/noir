require "./php_calls"

# Routes of the Flight micro-framework, registered on the `Flight` facade, on
# an `Engine` (`$app`) or on its `Router`:
#
#   Flight::route('GET|POST /users/@id:[0-9]+', $handler);
#   Flight::group('/api', function (Router $router) {
#       $router->get('/users', [UserController::class, 'index']);
#   });
#   Flight::resource('/posts', PostController::class);
#
# Takes source, yields declarations. No file access.
class Noir::FlightRouteExtractor
  alias Parser = PhpBlockParser
  alias Span = PhpBlockParser::Span

  # `pattern` joins the group prefixes, as Flight does: by concatenation.
  # An empty `methods` accepts every verb. `resource_action` is set for a
  # route that `resource()` derives; `handler` is then the controller class.
  record Route, methods : Array(String), pattern : String, handler : Span, line : Int32,
    resource_action : String? = nil

  # How a pattern reads as URLs. `regex` tells that raw pattern syntax is left.
  record Expansion, urls : Array(String), regex : Bool

  VERBS = Set{"get", "post", "put", "patch", "delete"}

  # Router::mapResource's default mapping.
  RESOURCE_ACTIONS = {
    "index"   => {"GET", ""},
    "create"  => {"GET", "/create"},
    "store"   => {"POST", ""},
    "show"    => {"GET", "/@id"},
    "edit"    => {"GET", "/@id/edit"},
    "update"  => {"PUT", "/@id"},
    "destroy" => {"DELETE", "/@id"},
  }

  # The names an Engine or a Router goes by in Flight's docs and skeleton. Any
  # other variable has to be given something that is clearly a handler, since
  # `$client->post('/charge', $data)` is an HTTP client.
  CONVENTIONAL_RECEIVERS = Set{"app", "router", "flight", "engine"}

  METHOD_LIST_RE  = /\A(?:\*|[A-Za-z]+(?:\|[A-Za-z]+)*)\z/
  PATH_RE         = /\A(?:\*?\z|\(?\/)/
  CALLABLE_REF_RE = /\A\s*(?:\[|array\s*\(|\\?[\w\\]+\s*::\s*class\b|['"][\w\\]+(?:->|::)\w+['"]|.*\(\s*\.\.\.\s*\)\s*\z)/im

  # `@name` and `@name:regex`, as Route::matchUrl reads them.
  PARAM_RE = /@(\w+)(?::([^\/()]*))?/

  MAX_VARIANTS = 16

  getter parser : Parser
  getter? truncated = false

  def initialize(source : String)
    @parser = Parser.new(source)
  end

  def routes(depth_limit : Int32) : Array(Route)
    routes = [] of Route
    groups = [] of Tuple(Int32, String)
    facades = {} of Int32 => Symbol
    skip_to = 0
    parser.calls.each do |call|
      kind = receiver_kind(call, facades) || next
      if kind.in?(:app_call, :router_call)
        facades[call.stop] = kind
        next
      end
      next if call.start < skip_to
      while !groups.empty? && call.start >= groups.last.first
        groups.pop
      end
      prefix = groups.last?.try(&.last) || ""

      case name = call.name.downcase
      when "group"
        closure = parser.closure(call.argument(1, "callback")) || next
        if groups.size >= depth_limit
          @truncated = true
          skip_to = closure.stop
          next
        end
        groups << {closure.stop, prefix + parser.route_literal(call.argument(0, "pattern", "groupPrefix")).to_s}
        skip_to = closure.body.begin
      when "resource", "mapresource"
        next if kind == (name == "resource" ? :router : :facade)
        add_resource(routes, call, prefix)
      else
        next unless registers?(name, kind)
        pattern = parser.route_literal(call.argument(0, "pattern")) || next
        handler = call.argument(1, "callback") || next
        next if kind == :variable && !handler?(call, handler)
        methods, path = name.in?("route", "map") ? methods_and_path(pattern) : {[name.upcase], pattern.strip}
        # Only a group gives an empty path a URL.
        next if path.empty? && groups.empty?
        next unless path.matches?(PATH_RE)
        routes << Route.new(methods, prefix + path, handler, line(call))
        skip_to = call.stop
      end
    end
    routes
  end

  # Flight's optional parts `(/@year(/@month))` are one URL per variant. A
  # pattern may also hold bare regex syntax, which has no single URL.
  def self.expand(pattern : String) : Expansion
    pattern = pattern.gsub("//", "/")
    pattern = "/*" if pattern == "*"
    rest = pattern.gsub(PARAM_RE, "")
    regex = rest.matches?(/[\[\]{}+?|^$\\]/) || !balanced?(rest)
    urls = (regex ? [pattern] : variants(pattern)).map do |url|
      url = url.gsub(PARAM_RE) { $~[2]?.presence ? "{#{$~[1]}:#{$~[2]}}" : "{#{$~[1]}}" }
      # A trailing slash is optional in the regex Flight builds.
      url = url.rstrip('/') unless regex
      url.empty? ? "/" : url
    end
    Expansion.new(urls.uniq!, regex)
  end

  # What the call is made on: the `Flight` facade, a variable, or the result
  # of `app()` / `router()`, which a fluent call follows directly.
  private def receiver_kind(call : Parser::Call, facades : Hash(Int32, Symbol)) : Symbol?
    base = case call.operator
           when "::"
             call.receiver.split('\\').last.compare("Flight", case_insensitive: true) == 0 ? :facade : nil
           when "->", "?->"
             if call.receiver.empty?
               case facades[call.start]?
               when :app_call    then :facade
               when :router_call then :router
               end
             elsif call.receiver.starts_with?('$')
               :variable
             end
           end
    return unless base
    if call.args.empty?
      return :app_call if base == :facade && call.name == "app"
      return :router_call if call.name == "router"
    end
    base
  end

  # `Flight::get('key')` reads a variable, `Flight::map('name', fn)` adds a
  # method to the framework. Only a Router registers routes under these names.
  private def registers?(name : String, kind : Symbol) : Bool
    case name
    when "route"      then kind != :router
    when "get", "map" then kind != :facade
    else                   VERBS.includes?(name)
    end
  end

  private def handler?(call : Parser::Call, handler : Span) : Bool
    return true if CONVENTIONAL_RECEIVERS.includes?(call.receiver.split("->").last.lchop('$').downcase)
    !parser.closure(handler).nil? || parser.text(handler).matches?(CALLABLE_REF_RE) && !keyed?(handler)
  end

  private def keyed?(span : Span) : Bool
    parser.entries(span).any?(&.key)
  end

  # `GET|POST /path`. Without a method list the route takes every verb.
  private def methods_and_path(pattern : String) : Tuple(Array(String), String)
    methods, space, path = pattern.lstrip.partition(' ')
    return {[] of String, pattern.strip} if space.empty? || !methods.matches?(METHOD_LIST_RE)
    {methods == "*" ? [] of String : methods.split('|').map(&.upcase).uniq!, path.strip}
  end

  private def add_resource(routes : Array(Route), call : Parser::Call, prefix : String) : Nil
    pattern = parser.route_literal(call.argument(0, "pattern")) || return
    controller = call.argument(1, "controllerClass") || return
    only, except = nil, nil
    parser.entries(call.argument(2, "options")).each do |entry|
      case parser.static_literal(entry.key)
      when "only"   then only = parser.strings(entry.value)
      when "except" then except = parser.strings(entry.value)
      end
    end
    RESOURCE_ACTIONS.each do |action, (method, suffix)|
      # Flight ignores `except` when there is an `only`.
      next if only ? !only.includes?(action) : except.try(&.includes?(action))
      routes << Route.new([method], prefix + pattern.strip + suffix, controller, line(call), action)
    end
  end

  private def line(call : Parser::Call) : Int32
    parser.lexer.line_at(call.start)
  end

  private def self.balanced?(text : String) : Bool
    depth = 0
    text.each_char do |char|
      depth += 1 if char == '('
      depth -= 1 if char == ')'
      return false if depth < 0
    end
    depth == 0
  end

  # Without and with the first optional part, nested ones inside it.
  private def self.variants(pattern : String, budget : Int32 = MAX_VARIANTS) : Array(String)
    open = pattern.index('(')
    return [pattern] unless open
    depth = 0
    close = (open...pattern.size).find do |pos|
      depth += 1 if pattern[pos] == '('
      depth -= 1 if pattern[pos] == ')'
      depth == 0
    end
    return [pattern] unless close
    head, inner, tail = pattern[0...open], pattern[(open + 1)...close], pattern[(close + 1)..]
    return [head + tail.delete("()"), head + (inner + tail).delete("()")].uniq! if budget <= 2
    without = variants(head + tail, budget // 2)
    (without + variants(head + inner + tail, budget - without.size)).uniq!
  end
end
