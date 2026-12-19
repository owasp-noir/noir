require "../../engines/php_engine"
require "../../../minilexers/php_lexer"

module Analyzer::Php
  # Mautic registers routes in per-bundle `Config/config.php` arrays instead of
  # Symfony attributes:
  #
  #     'routes' => [
  #         'main'   => [ 'name' => ['path' => '/themes', 'controller' => '…'] ],
  #         'public' => [ … ],
  #         'api'    => [ 'name' => ['path' => '/files/{dir}', 'controller' => '…', 'method' => 'POST'] ],
  #     ]
  #
  # The `api` group is mounted under `/api` by `CoreBundle/Loader/RouteLoader`
  # (`$apiCollection->addPrefix('/api')`); `main`/`public` sit at the root.
  # Verbs come from the optional `'method'` key (`'GET|POST'`, pipe-separated),
  # defaulting to GET. Path params are already `{brace}`-style.
  class Mautic < PhpEngine
    analyzer_for "php_mautic"

    GROUP_PREFIXES = {"main" => "", "public" => "", "api" => "/api"}
    ROUTE_FIELD_RE = /['"](path|method)['"]\s*=>\s*['"]([^'"]+)['"]/

    # Mautic declares routes only in bundle `Config/config.php` files; avoid
    # dispatching every PHP file to this array parser.
    protected def scan_target_files : Array(String)
      get_files_by_basename("config.php")
        .select { |path| path.includes?("Config/config.php") && path.ends_with?(".php") }
        .sort!
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless path.includes?("Config/config.php") && path.ends_with?(".php")

      begin
        content = read_file_content(path)
        return endpoints unless content.includes?("'routes'") || content.includes?("\"routes\"")
        content = php_code(content)

        lexer = Noir::PhpLexer.new(content)

        routes_open = find_key_array_open(content, lexer, "routes", 0, content.size)
        return endpoints unless routes_open
        routes_close = lexer.matching_delimiter(routes_open)
        return endpoints unless routes_close

        GROUP_PREFIXES.each do |group, prefix|
          group_open = find_key_array_open(content, lexer, group, routes_open + 1, routes_close)
          next unless group_open
          group_close = lexer.matching_delimiter(group_open)
          next unless group_close
          endpoints.concat(parse_group(content, lexer, group_open + 1, group_close, prefix, path))
        end
      rescue e
        logger.debug "Error analyzing Mautic config #{path}: #{e}"
        Noir::SkippedFiles.record(tech, path, e.message.presence || e.class.name)
      end

      endpoints
    end

    # Parse each route array separately so field order cannot attach a method
    # to the preceding route, and nested option arrays cannot supply a path.
    private def parse_group(content : String, lexer : Noir::PhpLexer, from : Int32, to : Int32,
                            prefix : String, path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      pos = from

      while pos < to
        unless lexer.masked[pos] == '['
          pos += 1
          next
        end

        entry_close = lexer.matching_delimiter(pos)
        break unless entry_close && entry_close < to

        route_path, method_text = route_fields(content, lexer, pos + 1, entry_close)
        if route_path
          methods = method_text ? method_text.split('|').map(&.strip.upcase).reject(&.empty?) : ["GET"]
          methods = ["GET"] if methods.empty?

          full_path = build_full_path(prefix, route_path)
          params = extract_brace_path_params(full_path)
          details = Details.new(PathInfo.new(path))
          methods.each do |method|
            endpoints << Endpoint.new(full_path, method, params, details.dup)
          end
        end

        pos = entry_close + 1
      end

      endpoints
    end

    private def route_fields(content : String, lexer : Noir::PhpLexer, from : Int32, to : Int32) : Tuple(String?, String?)
      body = content[from...to]
      route_path = nil
      method_text = nil
      depth = 0
      scan_pos = from
      pos = 0

      while match = body.match(ROUTE_FIELD_RE, pos)
        arrow = from + match.begin(0) + (match[0].index("=>") || 0)
        while scan_pos < arrow
          case lexer.masked[scan_pos]
          when '[', '{', '(' then depth += 1
          when ']', '}', ')' then depth -= 1
          end
          scan_pos += 1
        end

        if depth == 0 && lexer.in_code?(arrow)
          case match[1]
          when "path"   then route_path ||= match[2]
          when "method" then method_text ||= match[2]
          end
        end

        pos = match.end(0)
        scan_pos = from + pos
      end

      {route_path, method_text}
    end
  end
end
