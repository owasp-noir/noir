require "../../../miniparsers/php_route_extractor"
require "../../engines/php_engine"

module Analyzer::Php
  class Slim < PhpEngine
    analyzer_for "php_slim"

    # `RouteCollectorProxy::any` maps exactly these verbs.
    ANY_VERBS = %w[GET POST PUT PATCH DELETE OPTIONS]

    VERBS = %w[GET POST PUT PATCH DELETE OPTIONS HEAD ANY MAP]

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless path.ends_with?(".php")
      content = read_file_content(path)
      return endpoints unless content.includes?("->")
      extractor = Noir::PhpRouteExtractor.new(content)
      return endpoints unless slim_relevant?(content, extractor)
      extractor.routes(nil, VERBS, ROUTE_GROUP_MAX_DEPTH).each do |route|
        next unless route.path.empty? || route.path.matches?(/\A(?:[\/\[]|(?:\{\$\w+\}|\$\w+)\/)/)
        prefix = route.prefixes.reduce("") { |parent, child| build_full_path(parent, child) }
        details = Details.new(PathInfo.new(path, route.line))
        methods = route.methods == ["ANY"] ? ANY_VERBS : route.methods
        handler_params = route.body.try { |body| psr_request_params(body, route_args: true) } || [] of Param
        expand_slim_paths(prefix, route.path).each do |full_path|
          params = dedup_params(extract_brace_path_params(full_path) + handler_params)
          methods.each do |method|
            endpoint = Endpoint.new(full_path, method, params.dup, details.dup)
            attach_handler_callees(endpoint, route.body, path, route.body_line) if callees_needed?
            endpoints << endpoint
          end
        end
      end
      record_route_group_depth_skip(path) if extractor.truncated?
      endpoints
    end

    RELEVANCE_MARKER_RE = /Slim\\|SlimFramework|AppFactory|RouteCollectorProxy/

    # Cheap pre-filter: avoid heavy regex work on files that clearly aren't
    # Slim. Any file that reaches this analyzer via detection is usually in
    # a Slim project, but project-wide scans still feed unrelated PHP here.
    # Route-collector handles that belong to a different PHP framework by
    # convention: `$routes` is CodeIgniter 4 and CakePHP, `$builder` is
    # CakePHP's `RouteBuilder`, `$router` is Lumen. Slim's own docs and
    # skeleton use `$app` and `$group` throughout.
    #
    # This only gates the marker-less fallback below. Every PHP analyzer is fed
    # every `.php` file in the scan, so in a repo holding more than one PHP
    # framework that fallback read `$routes->get('users/(:num)', …)` out of
    # CodeIgniter's `app/Config/Routes.php` and `$builder->get('/status', …)`
    # out of CakePHP's `config/routes.php`, and emitted both as Slim routes. A
    # genuine Slim file naming `Slim\` keeps working regardless of what it
    # calls its variables.
    FOREIGN_ROUTE_COLLECTORS = Set{"routes", "router", "route", "builder"}
    # Mezzio registers its programmatic routes on `$app->get('/x', Handler::class)`
    # — the same expression Slim uses — so Slim read Mezzio's route table as
    # its own. `Mezzio\` is the one unambiguous marker: a Mezzio application
    # names it, and Slim never does.
    #
    # `Laminas\` deliberately isn't on this list. Slim apps pull in
    # `Laminas\Diactoros` for PSR-7 all the time, so excluding on it would
    # drop their routes.
    MEZZIO_MARKER_RE = /Mezzio\\/

    private def slim_relevant?(content : String, extractor = Noir::PhpRouteExtractor.new(content)) : Bool
      return true if content.matches?(RELEVANCE_MARKER_RE)
      return false if content.matches?(MEZZIO_MARKER_RE)
      extractor.parser.calls.any? do |call|
        call.operator == "->" && call.receiver.starts_with?('$') &&
          (VERBS.includes?(call.name.upcase) || call.name.downcase == "group") &&
          !FOREIGN_ROUTE_COLLECTORS.includes?(call.receiver.lchop('$').downcase)
      end
    end

    MAX_OPTIONAL_VARIANTS = 16

    # Expand FastRoute optional `[...]` segments on both group prefix and
    # route path before joining so `[/{id:\d+}]` under `/books` produces
    # `/books` and `/books/{id:\d+}` without introducing `/[/`.
    private def expand_slim_paths(prefix : String, route_path : String) : Array(String)
      prefixes = expand_fastroute_optionals(prefix)
      paths = expand_fastroute_optionals(route_path)
      expanded = [] of String
      prefixes.each do |pref|
        paths.each do |part|
          joined = build_full_path(pref, part)
          joined = "/" if joined.empty?
          expanded << joined unless expanded.includes?(joined)
        end
      end
      expanded
    end

    # FastRoute's `[...]` optional groups live outside `{...}` regex
    # constraints (`[0-9]` inside `{year:[0-9]{4}}` is a character class).
    private def expand_fastroute_optionals(path : String, budget : Int32 = MAX_OPTIONAL_VARIANTS) : Array(String)
      return [path] unless path.includes?('[') && budget > 1

      span = first_optional_bracket_span(path)
      return [path] unless span

      open_idx, close_idx = span
      before = path[0...open_idx]
      inner = path[open_idx + 1...close_idx]
      after = path[close_idx + 1..]

      without = expand_fastroute_optionals(before + after, budget // 2)
      included = expand_fastroute_optionals(before + inner + after, budget - without.size)
      (without + included).uniq!
    end

    private def first_optional_bracket_span(path : String) : {Int32, Int32}?
      brace_depth = 0
      bracket_depth = 0
      open_idx = -1
      escaped = false

      path.each_char_with_index do |ch, i|
        if escaped
          escaped = false
          next
        end
        if ch == '\\'
          escaped = true
          next
        end

        if ch == '{'
          brace_depth += 1
        elsif ch == '}' && brace_depth > 0
          brace_depth -= 1
        elsif brace_depth == 0
          if ch == '['
            open_idx = i if bracket_depth == 0
            bracket_depth += 1
          elsif ch == ']' && bracket_depth > 0
            bracket_depth -= 1
            return {open_idx, i} if bracket_depth == 0 && open_idx >= 0
          end
        end
      end

      nil
    end
  end
end
