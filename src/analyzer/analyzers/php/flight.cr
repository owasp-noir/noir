require "../../../miniparsers/flight_route_extractor"
require "../../engines/php_engine"
require "../../engines/php_handler_classes"

module Analyzer::Php
  class Flight < PhpEngine
    analyzer_for "php_flight"

    include HandlerClasses

    # A route without a method list answers every verb `Router` knows.
    ANY_VERBS = %w[GET POST PUT PATCH DELETE HEAD OPTIONS]

    # Every analyzer is fed every PHP file, and `$app->post(…)` is also Slim's
    # and Lumen's. `Flight::` alone is not enough either: Laravel's docs use a
    # `Flight` model.
    MARKER_RE = /\bFlight::(?:route|group|resource|post|put|patch|delete|router|app)\s*\(|\bflight\\(?:Engine|net\\Router)\b/i

    COLLECTIONS = {"query" => "query", "data" => "form", "cookies" => "cookie", "files" => "file"}

    # `Flight::request()`, `$app->request()`, or a variable holding it.
    REQUEST            = /(?:\brequest\(\s*\)|(?<![\w$>:])\$(?:request|req))/
    COLLECTION_READ_RE = /#{REQUEST}\s*->\s*(query|data|cookies|files)\s*(?:->\s*([A-Za-z_]\w*)\b(?!\s*\()|\[\s*(?:'([^'\\]+)'|"([^"\\$]+)")\s*\])/
    HEADER_READ_RE     = /(?:#{REQUEST}\s*->|\bRequest::)\s*(?:getHeader|header)\s*\(\s*(?:'([^'\\]+)'|"([^"\\$]+)")/
    # `$data = Flight::request()->data;`, with or without `->getData()`.
    COLLECTION_VAR_RE = /(?<![\w$>:])\$(\w+)\s*=\s*[^;=]*?#{REQUEST}\s*->\s*(query|data|cookies|files)\s*(?:->\s*getData\(\s*\)\s*)?;/

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      content = read_file_content(path)
      return endpoints unless content.matches?(MARKER_RE)
      extractor = Noir::FlightRouteExtractor.new(content)
      parser = extractor.parser
      routes = extractor.routes(ROUTE_GROUP_MAX_DEPTH)
      record_route_group_depth_skip(path) if extractor.truncated?
      return endpoints if routes.empty?

      imports = parse_use_imports(content)
      namespace = handler_namespace(parser)
      local = local_handler_classes(path, content, parser)
      routes.each do |route|
        closure = parser.closure(route.handler)
        action = closure ? nil : route_action(route, parser, imports, namespace, path, local)
        bodies = closure ? [parser.text(closure.body)] : action.try(&.bodies) || [] of String
        reads = bodies.flat_map { |body| request_params(body) }
        expansion = Noir::FlightRouteExtractor.expand(route.pattern)
        expansion.urls.each do |url|
          params = dedup_params(extract_brace_path_params(url) + reads)
          (route.methods.empty? ? ANY_VERBS : route.methods).each do |method|
            endpoint = Endpoint.new(url, method, params.dup, Details.new(PathInfo.new(path, route.line)))
            endpoint.kind = "regex" if expansion.regex
            if action
              endpoint.handler = action.handler
              attach_handler_callees(endpoint, action.bodies.first?, action.path, action.line) if callees_needed?
            elsif closure && callees_needed?
              attach_handler_callees(endpoint, bodies.first, path, parser.lexer.line_at(closure.body.begin))
            end
            endpoints << endpoint
          end
        end
      end
      endpoints
    end

    private def route_action(route : Noir::FlightRouteExtractor::Route, parser : Noir::PhpBlockParser,
                             imports : Hash(String, String), namespace : String?, path : String,
                             local : Hash(String, HandlerClass)) : HandlerMethod?
      ref = Noir::PhpHandlerReference.read(parser, route.handler, imports, namespace) || return
      route.resource_action.try { |name| ref = ref.copy_with(method_name: name) }
      handler_method(ref, path, local)
    end

    private def request_params(body : String) : Array(Param)
      params = [] of Param
      return params unless body.matches?(/request|\$req\b/i)
      lexer = Noir::PhpLexer.new(body, php_mode: true)
      body.scan(COLLECTION_READ_RE) do |match|
        next unless lexer.in_code?(match.begin(0))
        name = match[2]? || match[3]? || match[4]
        params << Param.new(name, "", COLLECTIONS[match[1]])
      end
      body.scan(HEADER_READ_RE) do |match|
        params << Param.new(match[1]? || match[2], "", "header") if lexer.in_code?(match.begin(0))
      end
      body.scan(COLLECTION_VAR_RE) do |match|
        next unless lexer.in_code?(match.begin(0))
        php_json_keys(body, [match[1]], lexer).each { |name| params << Param.new(name, "", COLLECTIONS[match[2]]) }
      end
      params
    end
  end
end
