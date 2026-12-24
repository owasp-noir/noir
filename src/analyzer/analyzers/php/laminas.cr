require "../../engines/php_engine"
require "../../../miniparsers/php_calls"

module Analyzer::Php
  class Laminas < PhpEngine
    analyzer_for "php_laminas"

    private record PhpArrayEntry, key : String, value : String?, array_body : String?, key_pos : Int32, body_pos : Int32

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless path.ends_with?(".php")

      include_callee = callees_needed?

      content = read_file_content(path)
      if laminas_relevant?(path, content)
        content = php_code(content)
        endpoints.concat(analyze_config_routes(path, content))
        endpoints.concat(analyze_programmatic_routes(path, content, include_callee))
      end

      endpoints.uniq { |endpoint| {endpoint.method, endpoint.url} }
    end

    # Precompiled once at load: the three namespace markers used to be
    # three separate `String#includes?` scans of the whole file ORed
    # together. Crystal's `String#includes?` is measurably slower than a
    # single precompiled `Regex#matches?` call, and this runs on every
    # `.php` file fed into the analyzer during a project-wide scan.
    NAMESPACE_MARKER_RE  = /Laminas\\|Zend\\|Mezzio\\/
    HTTP_METHOD_ANY_RE   = /\b(?:HTTP_METHOD_ANY|METHOD_ANY)\b/i
    HTTP_METHOD_TOKEN_RE = /\b(?:HTTP_METHOD_|METHOD_)?(GET|POST|PUT|PATCH|DELETE|OPTIONS|HEAD)\b/i

    # Every PHP analyzer is fed every `.php` file in the scan, so this gate is
    # the only thing keeping Laminas off other frameworks' route files.
    #
    # There used to be a fourth, catch-all branch: any file containing
    # `->get('…')` was treated as Laminas. That is not a Laminas signal — it is
    # a "some PHP code calls a getter with a string" signal, and it matched
    # `$config->get('db.host')` as readily as a route. In a repo holding more
    # than one PHP framework it claimed CodeIgniter's `app/Config/Routes.php`,
    # CakePHP's `config/routes.php` and Lumen's `routes/web.php`, inventing 16
    # phantom endpoints across the fixture tree alone — several with mangled
    # paths (`/billing` out of `tenant/(:num)/billing`).
    #
    # Nothing is lost by dropping it: a Mezzio/Laminas programmatic route is
    # registered on a `Mezzio\Application`, and a file that gets hold of one
    # names `Mezzio\` or `Laminas\` in a `use` statement or a type hint, so the
    # namespace marker below already covers it.
    private def laminas_relevant?(path : String, content : String) : Bool
      return true if path.includes?("/config/") && (content.includes?("'router'") || content.includes?("\"router\""))
      return true if content.matches?(NAMESPACE_MARKER_RE)
      content.includes?("RouteStackInterface")
    end

    private def analyze_config_routes(path : String, content : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      route_blocks(content).each do |block, block_line|
        endpoints.concat(parse_routes_block(block, block_line, "", ["GET"], path))
      end
      endpoints
    end

    # Each `'routes' => [...]` interior with the line it starts on.
    private def route_blocks(content : String) : Array(Tuple(String, Int32))
      blocks = [] of Tuple(String, Int32)
      offsets = Noir::CharOffsets.new(content)
      lexer = Noir::PhpLexer.new(content)
      pattern = /['"]routes['"]\s*=>\s*(?:\[|array\s*\()/i
      offset = 0

      while match = offsets.match(pattern, offset)
        match_end = offsets.end(match)
        open_pos = match_end - 1
        if lexer.in_code?(open_pos)
          if close_pos = lexer.matching_delimiter(open_pos)
            blocks << {offsets.slice(open_pos + 1, close_pos), offsets.line(open_pos)}
            offset = close_pos + 1
          else
            offset = match_end
          end
        else
          offset = match_end
        end
      end

      blocks
    end

    private def parse_routes_block(block : String, block_line : Int32, prefix : String, inherited_methods : Array(String), path : String) : Array(Endpoint)
      endpoints = [] of Endpoint

      parse_top_level_entries(block).each do |route_entry|
        body = route_entry.array_body
        next unless body

        details = Details.new(PathInfo.new(path, line_in(block, block_line, route_entry.key_pos)))
        entry_info = route_entry_info(body)
        methods = entry_info[:methods].empty? ? inherited_methods : entry_info[:methods]
        child_routes = entry_info[:child_routes]

        full_path = prefix
        if route_path = entry_info[:route_path]
          full_path = entry_info[:hostname] ? prefix : build_full_path(prefix, route_path)

          if entry_info[:may_terminate] && (!entry_info[:hostname] || full_path.empty?)
            endpoint_path = full_path.empty? ? "/" : full_path
            params = extract_laminas_path_params(endpoint_path, entry_info[:constraints])
            methods.each do |method|
              endpoints << Endpoint.new(endpoint_path, method, params, details.dup)
            end
          end
        end

        if child_routes
          body_line = line_in(block, block_line, route_entry.body_pos)
          child_line = line_in(body, body_line, child_routes.body_pos)
          endpoints.concat(parse_routes_block(child_routes.array_body || "", child_line, full_path, methods, path))
        end
      end

      endpoints
    end

    private def route_entry_info(body : String) : NamedTuple(
      route_path: String?,
      methods: Array(String),
      constraints: Hash(String, String),
      child_routes: PhpArrayEntry?,
      hostname: Bool,
      may_terminate: Bool)
      entries = parse_top_level_entries(body)
      options_body = array_entry(entries, "options")
      options_entries = options_body ? parse_top_level_entries(options_body) : [] of PhpArrayEntry

      type_value = raw_entry(entries, "type") || ""
      nested_route_info = array_entry(entries, "route").try { |route_body| route_entry_info(route_body) }
      hostname = type_value.downcase.includes?("hostname") || (nested_route_info ? nested_route_info[:hostname] : false)

      route = string_entry(options_entries, "route") || string_entry(entries, "route")
      regex_spec = type_value.downcase.includes?("regex") ? string_entry(options_entries, "spec") : nil
      normalized_route =
        if route
          normalize_laminas_route_path(route, hostname)
        elsif regex_spec
          normalize_laminas_regex_spec(regex_spec)
        elsif nested_route_info
          nested_route_info[:route_path]
        end

      methods = extract_methods_from_entries(options_entries)
      methods = extract_methods_from_entries(entries) if methods.empty?
      methods = nested_route_info[:methods] if methods.empty? && nested_route_info

      constraints = extract_constraints(options_entries)
      constraints = nested_route_info[:constraints] if constraints.empty? && nested_route_info
      child_routes = entries.find { |entry| entry.key == "child_routes" && entry.array_body }

      may_terminate = !type_value.downcase.includes?("part")
      if value = raw_entry(entries, "may_terminate")
        may_terminate = !value.downcase.includes?("false")
      end

      {
        route_path:    normalized_route,
        methods:       methods,
        constraints:   constraints,
        child_routes:  child_routes,
        hostname:      hostname,
        may_terminate: may_terminate,
      }
    end

    private def analyze_programmatic_routes(path : String, content : String, include_callee : Bool) : Array(Endpoint)
      endpoints = [] of Endpoint
      parser = Noir::PhpBlockParser.new(content)
      offsets = Noir::CharOffsets.new(content)
      skip_to = 0
      parser.calls.each do |call|
        next if call.start < skip_to || call.operator != "->" || !call.receiver.starts_with?('$')
        verb = call.name.upcase
        next unless ANY_ROUTE_HTTP_METHODS.includes?(verb) || verb.in?("ANY", "ROUTE")
        route = parser.literal(call.argument(0, "path")) || next
        handler = call.argument(1, "middleware", "handler") || next
        skip_to = call.stop
        route_path = normalize_laminas_route_path(route)
        methods = case verb
                  when "ANY" then ANY_ROUTE_HTTP_METHODS
                  when "ROUTE"
                    methods_arg = call.argument(2, "methods", "allowedMethods")
                    values = methods_arg ? extract_http_methods(parser.text(methods_arg)) : [] of String
                    values.empty? ? ANY_ROUTE_HTTP_METHODS : values
                  else [verb]
                  end
        closure = parser.closure(handler)
        params = extract_laminas_path_params(route_path)
        body = closure.try { |node| parser.text(node.body) }
        params.concat(psr_request_params(body)) if body
        details = Details.new(PathInfo.new(path, offsets.line(call.start)))
        methods.each do |method|
          endpoint = Endpoint.new(route_path, method, dedup_params(params), details.dup)
          attach_handler_callees(endpoint, body, path, closure.try { |node| offsets.line(node.body.begin) }) if include_callee
          endpoints << endpoint
        end
      end
      endpoints
    end

    private def normalize_laminas_route_path(route : String, hostname : Bool = false) : String
      return "" if hostname

      normalized = route.gsub("[", "").gsub("]", "")
      normalized = Noir::URLPath.normalize(normalized, *Noir::URLPath::BRACE_THEN_COLON, rooted: false)
      normalized = normalized.gsub(/\{[^A-Za-z_][^}]*\}/, "")
      normalize_php_interpolation(Noir::URLPath.normalize(normalized, collapse: true, trim: true))
    end

    private def normalize_laminas_regex_spec(spec : String) : String
      normalized = spec.gsub(/%([A-Za-z_]\w*)%/) { |_| "{#{$~[1]}}" }
      normalize_laminas_route_path(normalized)
    end

    # Regex metacharacters. A Laminas constraint is a validation *pattern*
    # (`'itemId' => '[0-9]+'`), so it only doubles as a value when it matches
    # exactly one string — i.e. when it contains none of these.
    CONSTRAINT_METACHARACTERS = "\\^$.|?*+()[]{}"

    # A constraint carrying no metacharacters (`'format' => 'json'`) matches a
    # single literal and is a usable value; a real pattern is not. `Param#value`
    # is what HTTP-shaped consumers send and what the OAS builders publish as
    # an `enum`, so passing the pattern straight through advertised `[0-9]+`
    # as a concrete `itemId`.
    private def extract_laminas_path_params(route_path : String, constraints = Hash(String, String).new) : Array(Param)
      params = [] of Param
      seen = Set(String).new

      route_path.scan(/\{([A-Za-z_]\w*)\??\}/) do |match|
        name = match[1]
        next if seen.includes?(name)

        constraint = constraints[name]?
        value = constraint && !constraint.empty? &&
                constraint.each_char.none? { |c| CONSTRAINT_METACHARACTERS.includes?(c) } ? constraint : ""

        params << Param.new(name, value, "path")
        seen.add(name)
      end

      params
    end

    private def extract_constraints(entries : Array(PhpArrayEntry)) : Hash(String, String)
      constraints = {} of String => String
      constraints_body = array_entry(entries, "constraints")
      return constraints unless constraints_body

      parse_top_level_entries(constraints_body).each do |entry|
        if value = entry.value
          constraints[entry.key] = value
        end
      end

      constraints
    end

    private def extract_methods_from_entries(entries : Array(PhpArrayEntry)) : Array(String)
      methods = [] of String
      entries.each do |entry|
        next unless ["verb", "verbs", "method", "methods"].includes?(entry.key.downcase)

        if value = entry.value
          methods.concat(extract_http_methods(value))
        elsif body = entry.array_body
          methods.concat(extract_http_methods(body))
        end
      end
      methods.uniq
    end

    private def extract_http_methods(content : String) : Array(String)
      return ANY_ROUTE_HTTP_METHODS if content.matches?(HTTP_METHOD_ANY_RE)

      methods = [] of String
      content.scan(HTTP_METHOD_TOKEN_RE) do |match|
        methods << match[1].upcase
      end
      methods.uniq
    end

    private def parse_top_level_entries(content : String) : Array(PhpArrayEntry)
      parser = Noir::PhpBlockParser.new("[" + content + "]", php_mode: true)
      offsets = Noir::CharOffsets.new(content)
      parser.entries(0...(content.size + 2)).compact_map do |entry|
        key_span = entry.key || next
        key = parser.literal(key_span) || next
        key_pos = offsets.byte(key_span.begin - 1)
        if body = parser.array_body(entry.value)
          PhpArrayEntry.new(key, nil, parser.text(body), key_pos, offsets.byte(body.begin - 1))
        else
          PhpArrayEntry.new(key, parser.literal(entry.value) || parser.text(entry.value), nil, key_pos, 0)
        end
      end
    end

    private def string_entry(entries : Array(PhpArrayEntry), key : String) : String?
      entries.find { |entry| entry.key == key }.try(&.value)
    end

    private def raw_entry(entries : Array(PhpArrayEntry), key : String) : String?
      entries.find { |entry| entry.key == key }.try { |entry| entry.value || entry.array_body }
    end

    # Line of byte offset `pos` in `text`, which starts on line `base_line`.
    private def line_in(text : String, base_line : Int32, pos : Int32) : Int32
      base_line + text.to_slice[0, pos.clamp(0, text.bytesize)].count('\n'.ord.to_u8)
    end

    private def array_entry(entries : Array(PhpArrayEntry), key : String) : String?
      entries.find { |entry| entry.key == key }.try(&.array_body)
    end
  end
end
