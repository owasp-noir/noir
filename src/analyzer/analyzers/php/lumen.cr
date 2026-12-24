require "../../../miniparsers/php_route_extractor"
require "../../engines/php_engine"

module Analyzer::Php
  # Lumen is Laravel's micro-framework. Routes are registered against an
  # injected `$router` (not the Laravel `Route::` facade), and groups carry
  # their prefix in an associative array — `$router->group(['prefix' => 'x'],
  # function () use ($router) { ... })`. That's a distinct enough shape from
  # Laravel's facade-style routing that it gets its own analyzer rather than
  # extending `Laravel`.
  class Lumen < PhpEngine
    analyzer_for "php_lumen"

    VERBS = %w[GET POST PUT PATCH DELETE OPTIONS HEAD ADDROUTE]

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless path.ends_with?(".php")
      content = read_file_content(path)
      return endpoints unless content.includes?("$router") && content.includes?("->")
      extractor = Noir::PhpRouteExtractor.new(content)
      extractor.routes("$router", VERBS, ROUTE_GROUP_MAX_DEPTH).each do |route|
        prefix = route.prefixes.reduce("") { |parent, child| child.empty? ? parent : build_full_path(parent, child) }
        full_path = build_full_path(prefix, route.path)
        params = extract_brace_path_params(full_path)
        route.body.try { |body| params.concat(illuminate_request_params(body)) }
        params = dedup_params(params)
        details = Details.new(PathInfo.new(path, route.line))
        route.methods.each do |method|
          next unless ANY_ROUTE_HTTP_METHODS.includes?(method)
          endpoint = Endpoint.new(full_path, method, params.dup, details.dup)
          attach_handler_callees(endpoint, route.body, path, route.body_line) if callees_needed?
          endpoints << endpoint
        end
      end
      record_route_group_depth_skip(path) if extractor.truncated?
      endpoints
    end
  end
end
