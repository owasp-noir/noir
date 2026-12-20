require "../../engines/php_engine"
require "../../../miniparsers/php_switch_route_extractor"
require "../../../utils/http_symbols"

# Routes of a framework-less front controller that dispatches on the request
# path with a `switch`:
#
#   $uri = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
#   $method = $_SERVER['REQUEST_METHOD'];
#
#   switch ($uri) {
#       case '/confirm/payment':
#           if ($method === 'POST') { ... }
#           break;
#       case '/callback-auth':
#           echo $_GET['code'];
#           break;
#   }
#
# Each string-literal `case` label starting with `/` is a route, reported as
# written: the label is compared with the request path, so the directory the
# file sits in is not part of it. Tracing stays inside the file and follows
# no data flow beyond one assignment hop; a switch whose subject is not
# proven to be the request path is left alone.
module Analyzer::Php
  class Php < PhpEngine
    SWITCH_METHOD_SOURCE    = /\$_SERVER\s*\[\s*['"]REQUEST_METHOD['"]\s*\]/.source
    SWITCH_METHOD_ASSIGN_RE = /\$(\w+)\s*=(?!=)\s*(?:strtoupper\s*\(\s*)?#{SWITCH_METHOD_SOURCE}/
    SWITCH_FORM_METHODS     = %w[POST PUT PATCH]

    # Endpoints read from the route switches of `content`, or nil when it has
    # none, in which case the file keeps its `/file.php` pseudo-endpoint.
    private def switch_route_endpoints(content : String, path : String, include_callee : Bool) : Array(Endpoint)?
      return unless content.includes?("switch")
      return unless content.includes?("REQUEST_URI") || content.includes?("PATH_INFO")

      extractor = Noir::PhpSwitchRouteExtractor.new(content)
      switches = extractor.route_switches
      return if switches.empty?

      code = extractor.code
      chars = extractor.handler_code
      routes = switches.flat_map(&.routes)
      method_expr = switch_method_expr(code)
      json_vars = php_input_json_vars(code, extractor.lexer) || [] of String
      newlines = [] of Int32
      chars.each_with_index { |c, i| newlines << i if c == '\n' }

      # Reads outside the route switches run for every route.
      shared = switch_shared_code(code.chars, switches.map(&.span))
      shared_query = [] of Param
      shared_body = [] of Param
      scan_superglobal_reads(shared, shared_query, shared_body, [] of String, extractor.lexer)
      php_json_keys(shared, json_vars, extractor.lexer).each { |name| shared_body << Param.new(name, "", "json") }

      endpoints = [] of Endpoint
      routes.each do |route|
        body = slice(chars, route.body)
        params_query = [] of Param
        params_body = [] of Param
        read_methods = [] of String
        scan_superglobal_reads(body, params_query, params_body, read_methods, extractor.lexer, route.body.begin)
        json_keys = php_json_keys(body, json_vars, extractor.lexer, route.body.begin)
        json_keys.each { |name| params_body << Param.new(name, "", "json") }

        methods = switch_case_methods(body, method_expr, extractor.lexer, route.body.begin)
        explicit_method = !methods.empty?
        unless explicit_method
          # No method test in the case: what a plain file gets.
          methods << "GET"
          methods << "POST" if read_methods.includes?("POST") || !json_keys.empty? || body.includes?("php://input")
        end

        params_query.concat(shared_query)
        params_body.concat(shared_body)
        with_body = unique_params_preserve_order(params_body + params_query)
        query_only = unique_params_preserve_order(params_query)
        with_json = unique_params_preserve_order(query_only + params_body.select { |param| param.param_type == "json" })
        body_line = line_at(newlines, route.body.begin)

        route.labels.each do |label, pos|
          details = Details.new(PathInfo.new(path, line_at(newlines, pos)))
          methods.each do |method|
            params = if SWITCH_FORM_METHODS.includes?(method)
                       with_body
                     elsif explicit_method
                       with_json
                     else
                       query_only
                     end
            endpoint = Endpoint.new(label, method, params, details)
            attach_handler_callees(endpoint, body, path, body_line) if include_callee
            endpoints << endpoint
          end
        end
      end
      endpoints
    end

    # Regex source for the request method: `$_SERVER['REQUEST_METHOD']` or a
    # variable assigned from it in this file, inside `strtoupper()` or not.
    private def switch_method_expr(code : String) : String
      sources = [SWITCH_METHOD_SOURCE]
      code.scan(SWITCH_METHOD_ASSIGN_RE).map(&.[1]).uniq!.each do |var|
        sources << "\\$#{Regex.escape(var)}\\b"
      end
      "(?:strtoupper\\s*\\(\\s*)?(?:#{sources.join("|")})\\s*\\)?"
    end

    # Methods a case body tests the request method for with `===`, `==` or
    # `in_array`. A negated test (`!==`, `!=`, `!in_array`) usually guards a
    # 405 and names what the route is not, so it is not read as a method.
    private def switch_case_methods(body : String, method_expr : String, lexer : Noir::PhpLexer, offset : Int32) : Array(String)
      methods = [] of String
      add = ->(name : String) do
        name = name.upcase
        methods << name if ALLOWED_HTTP_METHODS.includes?(name) && !methods.includes?(name)
      end

      body.scan(/#{method_expr}\s*(!==?|===?)\s*['"]([A-Za-z]+)['"]/) do |m|
        add.call(m[2]) if !m[1].starts_with?('!') && lexer.in_code?(offset + m.begin(1))
      end
      body.scan(/['"]([A-Za-z]+)['"]\s*(!==?|===?)\s*#{method_expr}/) do |m|
        add.call(m[1]) if !m[2].starts_with?('!') && lexer.in_code?(offset + m.begin(2))
      end
      body.scan(/(!\s*)?\bin_array\s*\(\s*#{method_expr}\s*,\s*(?:\[|array\s*\()([^\])]*)/) do |m|
        next if m[1]? || !lexer.in_code?(offset + m.begin(0))
        m[2].scan(/['"]([A-Za-z]+)['"]/) { |name| add.call(name[1]) }
      end
      methods
    end

    # `chars` with the route switches blanked out, line breaks kept.
    private def switch_shared_code(chars : Array(Char), switches : Array(Range(Int32, Int32))) : String
      String.build do |io|
        offset = 0
        switches.sort_by(&.begin).each do |range|
          next if range.begin < offset
          (offset...range.begin).each { |i| io << chars[i] }
          range.each { |i| io << (chars[i] == '\n' ? '\n' : ' ') }
          offset = range.end
        end
        (offset...chars.size).each { |i| io << chars[i] }
      end
    end

    private def slice(chars : Array(Char), range : Range(Int32, Int32)) : String
      String.build { |io| range.each { |i| io << chars[i] } }
    end

    # 1-based line of the character at `pos`.
    private def line_at(newlines : Array(Int32), pos : Int32) : Int32
      (newlines.bsearch_index { |at| at >= pos } || newlines.size) + 1
    end
  end
end
