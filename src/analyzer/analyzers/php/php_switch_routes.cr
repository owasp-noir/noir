require "../../engines/php_engine"
require "../../../miniparsers/php_block_parser"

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
    # The request path as PHP hands it over.
    SWITCH_URI_SOURCE = /\$_SERVER\s*\[\s*['"](?:REQUEST_URI|PATH_INFO)['"]\s*\]/.source
    # Calls that keep a path a path: `parse_url($uri, PHP_URL_PATH)`,
    # `strtok($uri, '?')`, `rtrim($uri, '/')`. The path is their first argument.
    SWITCH_URI_WRAPPERS = /(?:(?:parse_url|strtok|rtrim|trim|urldecode|strtolower)\s*\(\s*)*/.source
    # What may follow the path: the end of an argument or statement, or a
    # `?? '/'` default. `$uri . '/x'` and `$uri[0]` are other values.
    SWITCH_URI_TAIL = /(?=\s*(?:[,;\)]|\?\?|\z))/.source
    # `$uri = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);`
    SWITCH_URI_ASSIGN_RE = /\$(\w+)\s*=(?!=)\s*#{SWITCH_URI_WRAPPERS}#{SWITCH_URI_SOURCE}#{SWITCH_URI_TAIL}/
    # `$path = rtrim($uri, '/');`: one hop from a variable found above.
    SWITCH_URI_HOP_RE = /\$(\w+)\s*=(?!=)\s*#{SWITCH_URI_WRAPPERS}\$(\w+)\b#{SWITCH_URI_TAIL}/
    # A switch subject, whole: the source itself or a variable, wrapped or not.
    SWITCH_URI_SUBJECT_RE = /\A#{SWITCH_URI_WRAPPERS}(?:#{SWITCH_URI_SOURCE}|\$(\w+)\b)#{SWITCH_URI_TAIL}/

    SWITCH_METHOD_SOURCE    = /\$_SERVER\s*\[\s*['"]REQUEST_METHOD['"]\s*\]/.source
    SWITCH_METHOD_ASSIGN_RE = /\$(\w+)\s*=(?!=)\s*(?:strtoupper\s*\(\s*)?#{SWITCH_METHOD_SOURCE}/
    SWITCH_HTTP_METHODS     = %w[GET POST PUT PATCH DELETE HEAD OPTIONS]
    # Methods whose route also takes the body params read in its case.
    SWITCH_BODY_METHODS = %w[POST PUT PATCH]
    # `case '/path':` — a quoted literal with no interpolation.
    SWITCH_CASE_LABEL_RE = /\A(['"])(\/[^'"$]*)\1\z/

    # One group of stacked labels (`case '/a': case '/b':`) and the body
    # they share.
    private record SwitchRoute, labels : Array(Tuple(String, Int32)), body : Range(Int32, Int32)

    # Endpoints read from the route switches of `content`, or nil when it has
    # none, in which case the file keeps its `/file.php` pseudo-endpoint.
    private def switch_route_endpoints(content : String, path : String, include_callee : Bool) : Array(Endpoint)?
      return unless content.includes?("switch")
      return unless content.includes?("REQUEST_URI") || content.includes?("PATH_INFO")

      parser = Noir::PhpBlockParser.new(content)
      lexer = parser.lexer
      code = lexer.without_comments
      chars = code.chars

      uri_vars = code.scan(SWITCH_URI_ASSIGN_RE).map(&.[1]).to_set
      hops = code.scan(SWITCH_URI_HOP_RE).select { |m| uri_vars.includes?(m[2]) }.map(&.[1])
      uri_vars.concat(hops)

      routes = [] of SwitchRoute
      switches = [] of Range(Int32, Int32)
      parser.each_node do |node|
        next unless node.kind.switch? && (head = node.head)
        subject = SWITCH_URI_SUBJECT_RE.match(slice(chars, head).strip)
        next unless subject
        next if (var = subject[1]?) && !uri_vars.includes?(var)

        found = switch_routes(node, chars, lexer.masked)
        next if found.empty?
        routes.concat(found)
        switches << (node.start...node.stop)
      end
      return if routes.empty?

      method_expr = switch_method_expr(code)
      json_vars = php_input_json_vars(code) || [] of String
      newlines = [] of Int32
      chars.each_with_index { |c, i| newlines << i if c == '\n' }

      # Reads outside the route switches run for every route.
      shared = switch_shared_code(chars, switches)
      shared_query = [] of Param
      shared_body = [] of Param
      scan_superglobal_reads(shared, shared_query, shared_body, [] of String)
      php_json_keys(shared, json_vars).each { |name| shared_body << Param.new(name, "", "json") }

      endpoints = [] of Endpoint
      routes.each do |route|
        body = slice(chars, route.body)
        params_query = [] of Param
        params_body = [] of Param
        read_methods = [] of String
        scan_superglobal_reads(body, params_query, params_body, read_methods)
        json_keys = php_json_keys(body, json_vars)
        json_keys.each { |name| params_body << Param.new(name, "", "json") }

        methods = switch_case_methods(body, method_expr)
        if methods.empty?
          # No method test in the case: what a plain file gets.
          methods << "GET"
          methods << "POST" if read_methods.includes?("POST") || !json_keys.empty? || body.includes?("php://input")
        end

        params_query.concat(shared_query)
        params_body.concat(shared_body)
        body_names = params_body.map(&.name).to_set
        with_body = unique_params_preserve_order(params_body + params_query.reject { |param| body_names.includes?(param.name) })
        query_only = unique_params_preserve_order(params_query)
        body_line = line_at(newlines, route.body.begin)

        route.labels.each do |label, pos|
          details = Details.new(PathInfo.new(path, line_at(newlines, pos)))
          methods.each do |method|
            params = SWITCH_BODY_METHODS.includes?(method) ? with_body : query_only
            endpoint = Endpoint.new(label, method, params, details)
            attach_handler_callees(endpoint, body, path, body_line) if include_callee
            endpoints << endpoint
          end
        end
      end
      endpoints
    end

    # The labelled cases of one switch. A label with no statements of its own
    # falls through to the next body; `default` and labels that are not a
    # literal path contribute nothing.
    private def switch_routes(switch : Noir::PhpBlockParser::Node, chars : Array(Char), masked : Array(Char)) : Array(SwitchRoute)
      routes = [] of SwitchRoute
      pending = [] of Tuple(String, Int32)
      switch.children.each do |node|
        next unless node.kind.case?
        if (head = node.head) && (label = SWITCH_CASE_LABEL_RE.match(slice(chars, head).strip))
          pending << {label[2], node.start}
        end
        next if node.body.all? { |i| masked[i].whitespace? }

        routes << SwitchRoute.new(pending, node.body) unless pending.empty?
        pending = [] of Tuple(String, Int32)
      end
      routes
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
    private def switch_case_methods(body : String, method_expr : String) : Array(String)
      methods = [] of String
      add = ->(name : String) do
        name = name.upcase
        methods << name if SWITCH_HTTP_METHODS.includes?(name) && !methods.includes?(name)
      end

      body.scan(/#{method_expr}\s*(!==?|===?)\s*['"]([A-Za-z]+)['"]/) do |m|
        add.call(m[2]) unless m[1].starts_with?('!')
      end
      body.scan(/['"]([A-Za-z]+)['"]\s*(!==?|===?)\s*#{method_expr}/) do |m|
        add.call(m[1]) unless m[2].starts_with?('!')
      end
      body.scan(/(!\s*)?\bin_array\s*\(\s*#{method_expr}\s*,\s*(?:\[|array\s*\()([^\])]*)/) do |m|
        next if m[1]?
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
