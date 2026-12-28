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
# file sits in is not part of it. A request path may pass through one
# local alias. Method bindings are resolved in source order per handler.
module Analyzer::Php
  class Php < PhpEngine
    SWITCH_FORM_METHODS = %w[POST PUT PATCH]

    # Endpoints read from the route switches of `content`, or nil when it has
    # none, in which case the file keeps its `/file.php` pseudo-endpoint.
    private def switch_route_endpoints(content : String, path : String, include_callee : Bool) : Array(Endpoint)?
      return unless content.includes?("REQUEST_URI") || content.includes?("PATH_INFO")
      return unless content.matches?(/\bswitch\b/i)

      extractor = Noir::PhpSwitchRouteExtractor.new(content)
      switches = extractor.route_switches
      return if switches.empty?

      code = extractor.code
      chars = extractor.handler_code
      stream = Noir::PhpJsonBody.new(extractor.parser) if code.matches?(Noir::PhpJsonBody::STREAM)
      # Reads outside the route switches run for every route.
      shared = switch_shared_code(extractor.offsets.chars, switches.map(&.span))
      common = Inputs.new
      scan_superglobal_reads(shared, common, extractor.lexer, parser: extractor.parser)
      stream.try &.keys(shared).each { |name| common.body << {name, "json"} }

      endpoints = [] of Endpoint
      switches.each do |dispatch|
        dispatch.routes.each do |route|
          body = slice(chars, route.body)
          inputs = Inputs.new
          scan_superglobal_reads(body, inputs, extractor.lexer, route.body.begin, extractor.parser)
          json_keys = stream.try(&.keys(body, route.body.begin)) || [] of String
          json_keys.each { |name| inputs.body << {name, "json"} }

          methods = extractor.case_methods(body, route.body.begin, dispatch.bindings)
          explicit_method = !methods.empty?
          unless explicit_method
            # No method test in the case: what a plain file gets.
            methods << "GET"
            methods << "POST" if inputs.post? || !json_keys.empty? || stream.try(&.read_in?(route.body))
          end

          inputs.query.concat(common.query)
          inputs.body.concat(common.body)
          with_body = nil
          query_only = nil
          body_line = extractor.offsets.line(route.body.begin)

          route.labels.each do |label, pos|
            details = Details.new(PathInfo.new(path, extractor.offsets.line(pos)))
            methods.each do |method|
              params = if SWITCH_FORM_METHODS.includes?(method)
                         with_body ||= input_params(inputs.body | inputs.query)
                       else
                         query_only ||= query_params_for_case(inputs, explicit_method)
                       end
              endpoint = Endpoint.new(label, method, params, details)
              attach_handler_callees(endpoint, body, path, body_line) if include_callee
              endpoints << endpoint
            end
          end
        end
      end
      endpoints
    end

    private def query_params_for_case(inputs : Inputs, explicit_method : Bool) : Array(Param)
      params = input_params(inputs.query)
      if explicit_method
        inputs.body.each { |name, type| params << Param.new(name, "", type) if type == "json" }
      end
      params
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
  end
end
