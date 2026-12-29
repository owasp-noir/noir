require "../../engines/c_engine"
require "../../../miniparsers/civetweb_handlers"

module Analyzer::C
  # CivetWeb. Handlers are registered per URI pattern:
  #
  #     mg_set_request_handler(ctx, "/api/items", ItemsHandler, 0);
  #     mg_set_websocket_handler(ctx, "/ws", connect, ready, data, close, 0);
  #     server.addHandler("/a", h_a);              // C++ CivetServer wrapper
  #
  # A C handler is one function for every method, so the methods are the ones
  # it compares `request_method` against (GET if it never does). A C++
  # handler is a `CivetHandler` subclass whose `handleGet`/`handlePost`/...
  # overrides are the methods (`handleAll` alone serves them all).
  class Civetweb < CEngine
    analyzer_for "c_civetweb"

    REGISTER_RE      = /\b(mg_set_request_handler|mg_set_websocket_handler(?:_with_subprotocols)?|addHandler|addWebSocketHandler)\s*\(/
    HANDLE_METHOD_RE = /\bhandle(Get|Post|Put|Delete|Patch|Head|Options)\s*\(/
    ALL_METHODS      = %w[GET POST PUT DELETE PATCH HEAD OPTIONS]

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      return [] of Endpoint unless content.includes?("mg_set_request_handler") ||
                                   content.includes?("mg_set_websocket_handler") ||
                                   content.includes?("addHandler") ||
                                   content.includes?("addWebSocketHandler")
      include_callee = callees_needed?
      unit = Noir::CHttpSupport.unit(content)
      source = unit.source
      endpoints = [] of Endpoint
      handlers = nil.as(Noir::CivetwebHandlers?)

      Noir::CHttpSupport.each_code_match(source, REGISTER_RE) do |match|
        args, _ = Noir::CHttpSupport.call_args(source, match.byte_end(0) - 1) || next
        call = match[1]
        c_api = call.starts_with?("mg_")
        url = Noir::CHttpSupport.route_path(Noir::CHttpSupport.string_value(args[c_api ? 1 : 0]?, unit)) || next
        line = Noir::CHttpSupport.line_of(unit, match.byte_begin(0))

        handler = args[c_api ? 2 : 1]?
        if call.downcase.includes?("websocket")
          # A null connect callback is allowed when a data callback exists.
          first = call.ends_with?("_with_subprotocols") ? 3 : 2
          next if c_api && args.size >= first + 4 && args[first, 4].all? { |arg| null_handler?(arg) }
          endpoints.concat Noir::CHttpSupport.endpoints(path, url, line, [] of String, "", nil, false, "ws")
          next
        end

        # Passing NULL removes an existing C registration.
        next if handler && null_handler?(handler)
        if c_api
          body = Noir::CHttpSupport.handler_body(unit, handler)
          endpoints.concat Noir::CHttpSupport.handler_route(unit, path, url, line, body, include_callee)
        else
          index = handlers
          unless index
            index = Noir::CivetwebHandlers.new(unit)
            handlers = index
          end
          body = handler.try { |h| index.body(h, match.byte_begin(0)) }
          methods = [] of String
          Noir::CHttpSupport.each_code_match(body[0], HANDLE_METHOD_RE) { |m| methods << m[1].upcase } if body
          # Only `handleAll` overridden: it serves every verb.
          if body && methods.empty? && Noir::CppCalleeExtractor.code_match(body[0], /\bhandleAll\s*\(/)
            methods = Noir::CHttpSupport.methods_in(body[0])
            methods = ALL_METHODS if methods.empty?
          end
          endpoints.concat Noir::CHttpSupport.handler_route(unit, path, url, line, body, include_callee, methods.uniq)
        end
      end

      endpoints
    end

    private def null_handler?(arg : String) : Bool
      arg.strip.in?("NULL", "nullptr", "0")
    end
  end
end
