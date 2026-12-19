require "../../engines/c_engine"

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
      class_bodies : Hash(String, Tuple(String, Int32))? = nil

      Noir::CHttpSupport.each_code_match(source, REGISTER_RE) do |match|
        args, _ = Noir::CHttpSupport.call_args(source, match.byte_end(0) - 1) || next
        call = match[1]
        c_api = call.starts_with?("mg_")
        url = Noir::CHttpSupport.route_path(Noir::CHttpSupport.string_value(args[c_api ? 1 : 0]?, unit)) || next
        line = Noir::CHttpSupport.line_of(unit, match.byte_begin(0))

        if call.downcase.includes?("websocket")
          endpoints.concat Noir::CHttpSupport.endpoints(path, url, line, [] of String, "", nil, false, "ws")
          next
        end

        handler = args[c_api ? 2 : 1]?
        if c_api
          body = Noir::CHttpSupport.handler_body(unit, handler)
          endpoints.concat Noir::CHttpSupport.handler_route(unit, path, url, line, body, include_callee)
        else
          bodies = class_bodies
          unless bodies
            bodies = index_class_bodies(unit)
            class_bodies = bodies
          end
          body = handler.try { |h| handler_class_body(source, h.strip.lchop('&').lchop('*').strip, bodies) }
          methods = [] of String
          body[0].scan(HANDLE_METHOD_RE) { |m| methods << m[1].upcase } if body
          # Only `handleAll` overridden: it serves every verb.
          if body && methods.empty? && body[0].includes?("handleAll")
            methods = Noir::CHttpSupport.methods_in(body[0])
            methods = ALL_METHODS if methods.empty?
          end
          endpoints.concat Noir::CHttpSupport.handler_route(unit, path, url, line, body, include_callee, methods.uniq)
        end
      end

      endpoints
    end

    CLASS_DECL_RE = /\b(?:class|struct)\s+([A-Za-z_]\w*)\b[^;{]*\{/

    private def index_class_bodies(unit : Noir::CHttpSupport::Unit) : Hash(String, Tuple(String, Int32))
      bodies = {} of String => Tuple(String, Int32)
      source = unit.source
      source.scan(CLASS_DECL_RE) do |m|
        name = m[1]
        next if bodies.has_key?(name)
        open_brace = m.byte_end(0) - 1
        close_brace = Noir::CppCalleeExtractor.find_matching_delimiter(source, open_brace, '{', '}') || next
        bodies[name] = {source.byte_slice(open_brace + 1, close_brace - open_brace - 1), Noir::CHttpSupport.line_of(unit, open_brace)}
      end
      bodies
    end

    MAKE_SMART_PTR_RE = /\bmake_(?:unique|shared)\s*<\s*([A-Za-z_]\w*)\s*>/

    # Body of the `CivetHandler` subclass behind `addHandler`'s handler
    # argument: `new FooHandler()`, `std::make_unique<FooHandler>()`,
    # `handler_ptr.get()`, or a variable declared as `FooHandler h;` /
    # `std::unique_ptr<FooHandler> h;` in the same file.
    private def handler_class_body(source : String, handler : String,
                                   class_bodies : Hash(String, Tuple(String, Int32))) : Tuple(String, Int32)?
      clean = handler.ends_with?(".get()") ? handler.rchop(".get()").strip : handler
      class_name = clean.lchop("new").strip[/\A\w+/]? if clean.starts_with?("new ")
      if !class_name && (m = clean.match(MAKE_SMART_PTR_RE))
        class_name = m[1]
      end
      if !class_name && !clean.empty? && !class_bodies.empty?
        # Match `<ClassName> [*&>] <handler>` against known classes without compiling a regex per call.
        class_bodies.each_key do |candidate|
          offset = 0
          while pos = source.byte_index(candidate, offset)
            offset = pos + candidate.bytesize
            next if pos > 0 && (source.byte_at(pos - 1).unsafe_chr.ascii_alphanumeric? || source.byte_at(pos - 1) == '_'.ord.to_u8)
            next if offset < source.bytesize && (source.byte_at(offset).unsafe_chr.ascii_alphanumeric? || source.byte_at(offset) == '_'.ord.to_u8)
            j = offset
            while j < source.bytesize && source.byte_at(j).unsafe_chr.in?(' ', '\t', '\n', '\r', '*', '&', '>')
              j += 1
            end
            if j + clean.bytesize <= source.bytesize && source.byte_slice(j, clean.bytesize) == clean
              after = j + clean.bytesize
              if after < source.bytesize
                ch = source.byte_at(after).unsafe_chr
                while after < source.bytesize && ch.in?(' ', '\t')
                  after += 1
                  ch = after < source.bytesize ? source.byte_at(after).unsafe_chr : '\0'
                end
                if ch.in?(';', '=', '(', '{')
                  class_name = candidate
                  break
                end
              end
            end
          end
          break if class_name
        end
      end
      class_name ? class_bodies[class_name]? : nil
    end
  end
end
