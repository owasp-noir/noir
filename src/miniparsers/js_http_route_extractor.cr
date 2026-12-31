require "../utils/url_path/params"
require "../miniparsers/js_route_extractor"
require "../utils/top_level_split"
require "../utils/char_offsets"
require "./js_request_key"

module Noir
  # Extracts routes from direct Node.js core http/https createServer handlers.
  #
  # This covers the stdlib shape where applications branch on req.method and
  # req.url/pathname inside a single request listener, rather than registering
  # routes through a framework DSL.
  class JSHttpRouteExtractor
    HTTP_METHODS = Set{
      "GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS", "TRACE", "QUERY",
    }

    SOURCE_EXTENSIONS = [".js", ".mjs", ".cjs", ".jsx", ".ts", ".mts", ".cts", ".tsx"]

    struct Handler
      getter request_name : String
      getter body : String
      getter body_start_pos : Int32

      def initialize(@request_name : String, @body : String, @body_start_pos : Int32)
      end
    end

    struct Region
      getter values : Array(String)
      getter start_pos : Int32
      getter end_pos : Int32

      def initialize(@values : Array(String), @start_pos : Int32, @end_pos : Int32)
      end
    end

    # Regions are queried at many route offsets. Sort once by start and keep
    # prefix maximum ends so ordinary, non-overlapping switch cases stop after
    # the matching case instead of rescanning every earlier case.
    private class RegionIndex
      @regions : Array(Tuple(Region, Int32))
      @prefix_max_end : Array(Int32)

      def initialize(regions : Array(Region))
        @regions = regions.each_with_index.map { |region, index| {region, index} }.to_a
        @regions.sort_by! { |region, index| {region.start_pos, index} }
        @prefix_max_end = [] of Int32
        max_end = -1
        @regions.each do |region, _|
          max_end = Math.max(max_end, region.end_pos)
          @prefix_max_end << max_end
        end
      end

      def values_at(offset : Int32) : Array(String)
        values = [] of String
        seen = Set(String).new
        matching_regions(offset).each do |region|
          region.values.each { |value| values << value if seen.add?(value) }
        end
        values
      end

      def matching_regions(offset : Int32) : Array(Region)
        limit = @regions.bsearch_index { |entry| entry[0].start_pos > offset } || @regions.size
        matches = [] of Tuple(Int32, Region)
        index = limit - 1
        while index >= 0 && @prefix_max_end[index] >= offset
          region, order = @regions[index]
          matches << {order, region} if offset <= region.end_pos
          index -= 1
        end

        matches.sort_by!(&.[0])
        matches.map(&.[1])
      end
    end

    private class HitOffsetIndex
      @offsets : Array(Int32)

      def initialize(hits : Array(ValueHit))
        @offsets = hits.map(&.offset).sort!
      end

      def any_between?(start_pos : Int32, end_pos : Int32) : Bool
        index = @offsets.bsearch_index { |offset| offset >= start_pos } || return false
        @offsets[index] <= end_pos
      end
    end

    struct ValueHit
      getter values : Array(String)
      getter offset : Int32
      getter scope_start_pos : Int32?
      getter scope_end_pos : Int32?
      getter? unbraced : Bool

      def initialize(@values : Array(String), @offset : Int32, @scope_start_pos : Int32? = nil, @scope_end_pos : Int32? = nil, @unbraced : Bool = false)
      end
    end

    struct RouteHit
      getter method : String
      getter path : String
      getter offset : Int32
      getter scope_start_pos : Int32?
      getter scope_end_pos : Int32?
      getter? unbraced : Bool

      def initialize(@method : String, @path : String, @offset : Int32, @scope_start_pos : Int32? = nil, @scope_end_pos : Int32? = nil, @unbraced : Bool = false)
      end
    end

    struct RequestRefs
      getter method_refs : Array(String)
      getter path_refs : Array(String)

      def initialize(@method_refs : Array(String), @path_refs : Array(String))
      end
    end

    # `Bun.serve(...)` / `Deno.serve(...)` call openers, keyed by runtime.
    RUNTIME_SERVE_CALLS = {
      "Bun"  => /\bBun\s*\.\s*serve\s*\(/,
      "Deno" => /\bDeno\s*\.\s*serve\s*\(/,
    }
    BUN_TEST_IMPORT = /(?:\bfrom\s*|\bimport\s*(?:\(\s*)?|\brequire\s*\(\s*)['"]bun:test['"]/

    # `const NAME = new URLPattern({ pathname: "/p" })` or `new URLPattern("/p")`.
    URL_PATTERN_DECL           = /(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*new\s+URLPattern\s*\(\s*(?:\{\s*[^{}]*?\bpathname\s*:\s*)?(['"`])([^'"`]+)\2/
    URL_PATTERN_CONST_DECL     = /(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*new\s+URLPattern\s*\(\s*\{\s*[^{}]*?\bpathname\s*:\s*([A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)*)\b/
    JS_IDENTIFIER_PATTERN      = /(?<![\w$.])[A-Za-z_$][\w$]*(?![\w$])/
    JS_EXEC_ALIAS_TEST_PATTERN = /(?<![!.])(?<![\w$])[A-Za-z_$][\w$]*(?![\w$])/
    URL_PATTERN_CALL_SUFFIX    = /\A\s*\.\s*(?:test|exec)\s*\(/

    def self.extract(file_path : String, content : String, debug : Bool = false) : Array(Endpoint)
      return [] of Endpoint unless source_file?(file_path)
      return [] of Endpoint unless content.includes?("createServer")
      stripped = prepared_source(file_path, content, "node:http", debug)
      return [] of Endpoint unless stripped

      src = CharOffsets.new(stripped)
      named_handlers = collect_named_handlers(src)
      url_patterns = collect_url_patterns(file_path, stripped)
      newlines = newline_positions(stripped)
      endpoints = [] of Endpoint
      seen = Set(Tuple(String, String)).new

      create_server_call_parens(src).each do |open_paren|
        close_paren = JSLiteralScanner.find_matching_paren(src, open_paren)
        next unless close_paren

        split_top_level_args(src, open_paren + 1, close_paren).each do |arg_source, arg_start|
          handler = handler_from_arg(src, arg_source, arg_start, named_handlers)
          next unless handler

          push_handler_routes(file_path, newlines, handler, url_patterns, endpoints, seen)
        end
      end

      endpoints
    end

    # Runtime-native servers: `Bun.serve({ routes, fetch })` and
    # `Deno.serve(handler)` / `Deno.serve(options, handler)` /
    # `Deno.serve({ handler })`. The fetch handler body branches on
    # `req.method` / `new URL(req.url).pathname` exactly like a createServer
    # listener, so it goes through the same route-hit scan; Bun's `routes`
    # map is read key by key.
    def self.extract_runtime_serve(file_path : String, content : String, runtime : String, debug : Bool = false) : Array(Endpoint)
      return [] of Endpoint unless source_file?(file_path)
      return [] of Endpoint unless content.includes?("#{runtime}.serve") ||
                                   (content.includes?(runtime) && content.matches?(RUNTIME_SERVE_CALLS[runtime]))
      stripped = prepared_source(file_path, content, "#{runtime}.serve", debug)
      return [] of Endpoint unless stripped
      return [] of Endpoint if runtime == "Bun" && stripped.matches?(BUN_TEST_IMPORT)
      stripped = mask_deno_tests(stripped) if runtime == "Deno" && stripped.matches?(/\bDeno\s*\.\s*test\s*\(/)

      src = CharOffsets.new(stripped)
      named_handlers = collect_named_handlers(src)
      url_patterns = collect_url_patterns(file_path, stripped)
      newlines = newline_positions(stripped)
      endpoints = [] of Endpoint
      seen = Set(Tuple(String, String)).new

      stripped.scan(RUNTIME_SERVE_CALLS[runtime]) do |match|
        open_paren = src.end(match) - 1
        close_paren = JSLiteralScanner.find_matching_paren(src, open_paren)
        next unless close_paren

        split_top_level_args(src, open_paren + 1, close_paren).each do |arg_source, arg_start|
          options_open = arg_source.starts_with?("{") ? arg_start : object_literal_for(src, arg_source)
          unless options_open
            if handler = handler_from_arg(src, arg_source, arg_start, named_handlers)
              push_handler_routes(file_path, newlines, handler, url_patterns, endpoints, seen)
            end
            next
          end

          each_object_entry(src, options_open) do |key, value, value_start, _key_start, method_shorthand|
            case key
            when "fetch", "handler"
              if handler = entry_handler(src, value, value_start, named_handlers, method_shorthand)
                push_handler_routes(file_path, newlines, handler, url_patterns, endpoints, seen)
              end
            when "routes", "static" # `static` is the pre-1.2.3 name of `routes`
              routes_open = value.starts_with?("{") ? value_start : object_literal_for(src, value)
              push_route_map(file_path, src, newlines, routes_open, named_handlers, endpoints, seen) if routes_open
            end
          end
        end
      end

      endpoints
    end

    # Preserve source offsets while excluding temporary servers inside test
    # calls. A production module can also contain a Deno.test(...) block.
    private def self.mask_deno_tests(source : String) : String
      visible = JSLiteralScanner.blank_literals(source)
      masked = nil.as(Bytes?)

      visible.scan(/\bDeno\s*\.\s*test\s*\(/) do |match|
        start_byte = match.byte_begin(0)
        close_byte = JSLiteralScanner.find_matching_paren_at_byte(source, match.byte_end(0) - 1)
        next unless close_byte

        bytes = masked || source.to_slice.dup
        masked = bytes
        (start_byte..close_byte).each do |index|
          bytes[index] = ' '.ord.to_u8 unless bytes[index] == '\n'.ord.to_u8
        end
      end

      masked ? String.new(masked) : source
    end

    # Comment-stripped source, or nil (with a debug note) for minified
    # bundles and test stubs.
    private def self.prepared_source(file_path : String, content : String, label : String, debug : Bool) : String?
      stripped = JSRouteExtractor.strip_js_comments(content)
      if JSRouteExtractor.minified_content?(stripped)
        STDERR.puts "Skipping #{file_path} for #{label} route extraction (minified/bundled asset)" if debug
        return
      end
      if JSRouteExtractor.test_stub_only?(file_path, stripped)
        STDERR.puts "Skipping #{file_path} for #{label} route extraction (test-stub/non-server marker)" if debug
        return
      end
      stripped
    end

    private def self.push_handler_routes(file_path : String,
                                         newlines : Array(Int32),
                                         handler : Handler,
                                         url_patterns : Hash(String, String),
                                         endpoints : Array(Endpoint),
                                         seen : Set(Tuple(String, String))) : Nil
      hits = extract_route_hits(handler, url_patterns)
      hits.each do |hit|
        push_route(file_path, newlines, hit, handler.body_start_pos + hit.offset, handler, endpoints, seen, hits)
      end
    end

    private def self.push_route(file_path : String,
                                newlines : Array(Int32),
                                hit : RouteHit,
                                pos : Int32,
                                handler : Handler?,
                                endpoints : Array(Endpoint),
                                seen : Set(Tuple(String, String)),
                                siblings : Array(RouteHit) = [] of RouteHit) : Nil
      return unless seen.add?({hit.method, hit.path})

      line = (newlines.bsearch_index { |newline| newline >= pos } || newlines.size) + 1
      endpoint = Endpoint.new(hit.path, hit.method, Details.new(PathInfo.new(file_path, line)))
      Noir::URLPath.add_params(endpoint, endpoint.url, Noir::URLPath::COLON_WORD)
      extract_params(handler, hit, endpoint, siblings) if handler
      endpoints << endpoint
    end

    # Char indices of every `\n`, so a route's line is a binary search
    # rather than a newline count from the top of the file per route.
    private def self.newline_positions(content : String) : Array(Int32)
      positions = [] of Int32
      content.each_char_with_index { |char, idx| positions << idx if char == '\n' }
      positions
    end

    # Bun `routes: { "/path": value }`. A value is a per-method object
    # (`{ GET: fn, POST: fn }`), `false` (fall through to `fetch`), or
    # anything else — a handler, a static `Response`, an HTML import — which
    # Bun serves for every method; that is reported as the methods the
    # handler branches on, or GET.
    private def self.push_route_map(file_path : String,
                                    src : CharOffsets,
                                    newlines : Array(Int32),
                                    open_brace : Int32,
                                    named_handlers : Hash(String, Handler),
                                    endpoints : Array(Endpoint),
                                    seen : Set(Tuple(String, String))) : Nil
      each_object_entry(src, open_brace) do |raw_path, value, value_start, key_start, shorthand|
        path = normalize_path(raw_path)
        next if path.empty? || value == "false"

        if value.starts_with?("{")
          each_object_entry(src, value_start) do |raw_method, method_value, method_start, method_key_start, method_shorthand|
            method = normalize_method(raw_method)
            next if method.empty?

            handler = entry_handler(src, method_value, method_start, named_handlers, method_shorthand)
            push_route(file_path, newlines, RouteHit.new(method, path, 0), method_key_start, handler, endpoints, seen)
          end
        else
          handler = entry_handler(src, value, value_start, named_handlers, shorthand)
          methods = handler ? branched_methods(handler) : [] of String
          methods = ["GET"] if methods.empty?
          methods.each do |method|
            push_route(file_path, newlines, RouteHit.new(method, path, 0), key_start, handler, endpoints, seen)
          end
        end
      end
    end

    # Methods a catch-all handler dispatches on: `req.method === "X"`,
    # `switch (req.method) { case "X": }`, or a `req.method !== "X"` guard.
    private def self.branched_methods(handler : Handler) : Array(String)
      refs = request_refs(handler.body, handler.request_name)
      methods = [] of String
      scan_if_conditions(handler.body) do |condition|
        methods.concat(extract_methods(condition, refs.method_refs))
        refs.method_refs.each do |ref|
          neq_re = memo_ref_regex("m-neq", ref) do |ref_re|
            /#{ref_re}(?:\s*\.\s*toUpperCase\s*\(\s*\))?\s*!==?\s*['"]([A-Za-z]+)['"]/i
          end
          condition.scan(neq_re) do |match|
            method = normalize_method(match[1])
            methods << method unless method.empty?
          end
        end
      end
      scan_switches(handler.body, refs.method_refs, [] of String) do |kind, values|
        methods.concat(values) if kind == :method
      end
      methods.uniq
    end

    # Yields `key, value, value_start, key_start, method?` for each entry of
    # the object literal opening at `open_brace`. A method shorthand
    # (`fetch(req) { ... }`) yields its parameter list as the value with
    # `method?` set; a bare shorthand property (`{ routes }`) yields the name
    # as both key and value, so callers can resolve it as an identifier.
    # Spreads and computed keys are skipped.
    private def self.each_object_entry(src : CharOffsets, open_brace : Int32, & : String, String, Int32, Int32, Bool -> Nil) : Nil
      close_brace = JSLiteralScanner.find_matching_brace(src, open_brace)
      return unless close_brace

      split_top_level_args(src, open_brace + 1, close_brace).each do |entry, entry_start|
        if match = entry.match(/\A(?:(['"`])(.*?)\1|([A-Za-z_$][\w$]*))\s*:/)
          key = match[2]? || match[3]
          value_start = skip_whitespace(src, entry_start + match.end(0))
          yield key, entry[match.end(0)..].strip, value_start, entry_start, false
        elsif match = entry.match(/\A(?:async\s+)?([A-Za-z_$][\w$]*)\s*\(/)
          yield match[1], entry[(match.end(0) - 1)..], entry_start + match.end(0) - 1, entry_start, true
        elsif entry.matches?(/\A[A-Za-z_$][\w$]*\z/)
          yield entry, entry, entry_start, entry_start, false
        end
      end
    end

    # Handler for an object-entry value: a method shorthand's parameter list,
    # or anything `handler_from_arg` accepts.
    private def self.entry_handler(src : CharOffsets, value : String, value_start : Int32,
                                   named_handlers : Hash(String, Handler), method_shorthand : Bool) : Handler?
      return handler_after_params(src, value_start) if method_shorthand
      handler_from_arg(src, value, value_start, named_handlers)
    end

    # Brace of `const NAME = { ... }`, for `routes: NAME` / `{ routes }`.
    private def self.object_literal_for(src : CharOffsets, name : String) : Int32?
      # Callers pass any argument that is not a `{` literal, e.g. a whole
      # inline arrow handler; escaped into the pattern below, a large one
      # failed to compile ("regular expression is too large") and lost the
      # file.
      return unless name.matches?(/\A[A-Za-z_$][\w$]*\z/)
      match = src.content.match(/(?:const|let|var)\s+#{Regex.escape(name)}\s*(?::[^=;]+)?=\s*\{/)
      src.end(match) - 1 if match
    end

    private def self.collect_url_patterns(file_path : String, content : String) : Hash(String, String)
      patterns = {} of String => String
      return patterns unless content.includes?("URLPattern")

      constants = JSRouteExtractor.file_string_constants(file_path, content)
      content.scan(URL_PATTERN_DECL) do |match|
        resolved = JSRouteExtractor.resolve_template(match[3], constants)
        next if resolved.includes?("${")
        path = normalize_path(resolved)
        patterns[match[1]] = path unless path.empty?
      end
      content.scan(URL_PATTERN_CONST_DECL) do |match|
        next unless raw_path = constants[match[2]]?
        path = normalize_path(raw_path)
        patterns[match[1]] = path unless path.empty?
      end
      patterns
    end

    def self.source_file?(file_path : String) : Bool
      SOURCE_EXTENSIONS.any? { |ext| file_path.ends_with?(ext) }
    end

    private def self.create_server_call_parens(src : CharOffsets) : Array(Int32)
      content = src.content
      starts = [] of Int32
      aliases = core_http_module_aliases(content)
      direct_names = direct_create_server_names(content)

      aliases.each do |name|
        content.scan(/\b#{Regex.escape(name)}\s*\.\s*createServer\s*\(/) do |match|
          if open_paren = src.index('(', src.begin(match))
            starts << open_paren
          end
        end
      end

      direct_names.each do |name|
        content.scan(/(^|[^.\w$])#{Regex.escape(name)}\s*\(/) do |match|
          if open_paren = src.index('(', src.begin(match))
            starts << open_paren
          end
        end
      end

      content.scan(/require\s*\(\s*['"](?:node:)?https?['"]\s*\)\s*\.\s*createServer\s*\(/) do |match|
        if open_paren = src.index('(', src.begin(match))
          starts << open_paren
        end
      end

      starts.uniq
    end

    private def self.core_http_module_aliases(content : String) : Set(String)
      aliases = Set(String).new

      content.scan(/(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:require|await\s+import)\s*\(\s*['"](?:node:)?https?['"]\s*\)/) do |match|
        aliases.add(match[1]) if match.size > 1
      end

      content.scan(/import\s+(?:\*\s+as\s+)?([A-Za-z_$]\w*)\s+from\s+['"](?:node:)?https?['"]/) do |match|
        aliases.add(match[1]) if match.size > 1
      end

      content.scan(/import\s+([A-Za-z_$]\w*)\s*=\s*require\s*\(\s*['"](?:node:)?https?['"]\s*\)/) do |match|
        aliases.add(match[1]) if match.size > 1
      end

      aliases
    end

    private def self.direct_create_server_names(content : String) : Set(String)
      names = Set(String).new

      content.scan(/(?:const|let|var)\s*\{\s*([^}]+)\s*\}\s*=\s*(?:require|await\s+import)\s*\(\s*['"](?:node:)?https?['"]\s*\)/) do |match|
        add_create_server_destructure_names(names, match[1]) if match.size > 1
      end

      content.scan(/import\s*\{\s*([^}]+)\s*\}\s*from\s*['"](?:node:)?https?['"]/) do |match|
        add_create_server_destructure_names(names, match[1]) if match.size > 1
      end

      names
    end

    private def self.add_create_server_destructure_names(names : Set(String), source : String) : Nil
      source.split(",").each do |raw_part|
        part = raw_part.strip
        if match = part.match(/^createServer\s+as\s+([A-Za-z_$]\w*)$/)
          names.add(match[1])
        elsif match = part.match(/^createServer\s*:\s*([A-Za-z_$]\w*)$/)
          names.add(match[1])
        elsif part == "createServer"
          names.add("createServer")
        end
      end
    end

    private def self.collect_named_handlers(src : CharOffsets) : Hash(String, Handler)
      handlers = {} of String => Handler
      content = src.content

      content.scan(/\bfunction\s+([A-Za-z_$]\w*)\s*\(/) do |match|
        name = match[1]
        start_pos = src.begin(match)
        if handler = function_handler_at(src, start_pos)
          handlers[name] = handler
        end
      end

      content.scan(/(?:const|let|var)\s+([A-Za-z_$]\w*)\s*(?::[^=;]+)?=\s*/) do |match|
        name = match[1]
        # `begin(0)` is a char index but `bytesize` is a byte length, so the
        # sum landed short of the handler on any file with a non-ASCII
        # character before it (a Korean type annotation was enough to lose
        # the route). `end(0)` is the char index we actually want.
        start_pos = src.end(match)
        if handler = function_handler_at(src, start_pos)
          handlers[name] = handler
        elsif handler = arrow_handler_at(src, start_pos)
          handlers[name] = handler
        end
      end

      handlers
    end

    private def self.handler_from_arg(src : CharOffsets,
                                      arg_source : String,
                                      arg_start : Int32,
                                      named_handlers : Hash(String, Handler)) : Handler?
      source = arg_source.strip
      if source.matches?(/^[A-Za-z_$]\w*$/)
        return named_handlers[source]?
      end

      if function_idx = source.index(/\bfunction\b/)
        return function_handler_at(src, arg_start + function_idx)
      end

      if source.includes?("=>")
        return arrow_handler_at(src, arg_start)
      end

      nil
    end

    private def self.function_handler_at(src : CharOffsets, start_pos : Int32) : Handler?
      function_idx = src.index(/\bfunction\b/, start_pos, Noir::TextFile::MATCH_OPTIONS)
      return unless function_idx
      return if function_idx - start_pos > 80

      param_open = src.index('(', function_idx)
      return unless param_open
      handler_after_params(src, param_open)
    end

    # Handler whose parameter list opens at `param_open` and whose block
    # follows it: a `function` expression or an object method shorthand.
    private def self.handler_after_params(src : CharOffsets, param_open : Int32) : Handler?
      param_close = JSLiteralScanner.find_matching_paren(src, param_open)
      return unless param_close
      params = src.slice(param_open + 1, param_close)
      request_name = first_param_name(params)
      return unless request_name

      open_brace = src.index('{', param_close)
      return unless open_brace
      close_brace = JSLiteralScanner.find_matching_brace(src, open_brace)
      return unless close_brace

      Handler.new(request_name, src.slice(open_brace + 1, close_brace), open_brace + 1)
    end

    private def self.arrow_handler_at(src : CharOffsets, start_pos : Int32) : Handler?
      # Regex, not `index("=>", pos)`: the String overload walks every char
      # from 0 to `pos` even on ASCII input, which made each handler lookup
      # O(file). (The Char overload has an ASCII fast path.)
      arrow_idx = src.index(/=>/, start_pos, Noir::TextFile::MATCH_OPTIONS)
      return unless arrow_idx
      return if arrow_idx - start_pos > 500

      params = arrow_params(src, start_pos, arrow_idx)
      request_name = first_param_name(params)
      return unless request_name

      body_start = skip_whitespace(src, arrow_idx + 2)
      return unless src.char_at(body_start) == '{'
      close_brace = JSLiteralScanner.find_matching_brace(src, body_start)
      return unless close_brace

      Handler.new(request_name, src.slice(body_start + 1, close_brace), body_start + 1)
    end

    # `(req: Request): Promise<Response> =>` / `async req =>` read forward
    # from the head: a backward walk from `=>` stops at a TypeScript return
    # type instead of the parameter list.
    ARROW_HEAD = /\G\s*(?:async\s*)?(?:(\()|([A-Za-z_$][\w$]*)\s*=>)/

    private def self.arrow_params(src : CharOffsets, start_pos : Int32, arrow_idx : Int32) : String
      if head = src.match(ARROW_HEAD, start_pos, Noir::TextFile::MATCH_OPTIONS)
        return head[2] if head[2]?
        open_paren = src.end(head) - 1
        close_paren = JSLiteralScanner.find_matching_paren(src, open_paren)
        return src.slice(open_paren + 1, close_paren) if close_paren && close_paren < arrow_idx
      end

      # Backward walk over the `start_pos...arrow_idx` window only (at most
      # 500 chars, see `arrow_handler_at`): the parameter list cannot start
      # before `start_pos`. Materializing the whole file's chars here made
      # every `const x = ...` declaration near an arrow O(file), so a module
      # of N small handlers was O(N * file).
      window = src.slice(start_pos, arrow_idx)
      chars = window.chars
      left_end = chars.size - 1
      while left_end >= 0 && chars[left_end].whitespace?
        left_end -= 1
      end

      if left_end >= 0 && chars[left_end] == ')'
        if left_open = find_open_paren_backward(chars, left_end)
          return window[(left_open + 1)...left_end]
        end
      end

      left_start = left_end
      while left_start >= 0 && identifier_char?(chars[left_start])
        left_start -= 1
      end
      window[(left_start + 1)..left_end]
    end

    private def self.find_open_paren_backward(chars : Array(Char), close_idx : Int32) : Int32?
      depth = 0
      i = close_idx
      while i >= 0
        case chars[i]
        when ')'
          depth += 1
        when '('
          depth -= 1
          return i if depth == 0
        end
        i -= 1
      end
      nil
    end

    private def self.first_param_name(params : String) : String?
      raw = split_param_list(params).first?
      return unless raw

      param = raw.strip
      param = param.lchop("async").strip if param.starts_with?("async ")
      param = param.lchop("...").strip
      param = param.split("=", 2).first.strip
      param = param.split(":", 2).first.strip
      param = param.rchop("?") if param.ends_with?("?")
      return unless param.matches?(/^[A-Za-z_$]\w*$/)

      param
    end

    private def self.split_param_list(params : String) : Array(String)
      split_top_level_args(params, 0, params.size).map(&.[0])
    end

    private def self.extract_route_hits(handler : Handler, url_patterns : Hash(String, String)) : Array(RouteHit)
      refs = request_refs(handler.body, handler.request_name)
      routes = [] of RouteHit
      method_regions = [] of Region
      path_regions = [] of Region
      method_hits = [] of ValueHit
      path_hits = [] of ValueHit

      # `const m = PATTERN.exec(req.url); if (m) ...` — the canonical Deno
      # URLPattern shape. A condition testing `m` scopes the route to its
      # block; an alias only ever tested negated (`if (!m) return 404`)
      # anchors the route at the `exec` call instead.
      exec_aliases = [] of Tuple(String, String, Int32) # alias, path, declaration offset
      handler.body.scan(/(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*([A-Za-z_$][\w$]*)\s*\.\s*exec\s*\(/) do |match|
        next unless match.size > 2
        path = url_patterns[match[2]]?
        exec_aliases << {match[1], path, match.begin(0)} if path
      end
      exec_aliases.sort_by!(&.[2])
      tested_aliases = Set(Int32).new
      exec_alias_index = 0
      latest_exec_aliases = {} of String => Tuple(String, String, Int32)

      scan_if_conditions(handler.body) do |condition, offset, block_start, block_end, braced|
        while exec_alias_index < exec_aliases.size && exec_aliases[exec_alias_index][2] < offset
          declaration = exec_aliases[exec_alias_index]
          latest_exec_aliases[declaration[0]] = declaration
          exec_alias_index += 1
        end

        methods = extract_methods(condition, refs.method_refs)
        paths = extract_paths(condition, refs.path_refs)
        pattern_names = Set(String).new
        condition.scan(JS_IDENTIFIER_PATTERN) do |match|
          name = match[0]
          next unless pattern_names.add?(name)
          path = url_patterns[name]?
          next unless path
          tail_start = match.byte_end(0)
          tail = condition.byte_slice(tail_start, condition.bytesize - tail_start)
          paths << path if tail.matches?(URL_PATTERN_CALL_SUFFIX) && !paths.includes?(path)
        end
        # Inspect identifiers in the condition and resolve each against the
        # latest preceding exec declaration. Rebuilding all alias names and
        # searching declarations backwards per condition was quadratic.
        condition_aliases = Set(String).new
        condition.scan(JS_EXEC_ALIAS_TEST_PATTERN) do |match|
          alias_name = match[0]
          next unless condition_aliases.add?(alias_name)
          decl = latest_exec_aliases[alias_name]?
          next unless decl
          tested_aliases << decl[2]
          paths << decl[1] unless paths.includes?(decl[1])
        end

        if !methods.empty? && !paths.empty?
          methods.each do |method|
            paths.each { |path| routes << RouteHit.new(method, path, offset, block_start, block_end, !braced) }
          end
        elsif !methods.empty?
          # A method test alone guards a verb inside some path's block; its
          # one-statement form (`if (m === 'GET') return f(q)`) must not cut
          # off the params that block read before it, but other routes'
          # blocks and sibling verb statements are cut (see without_sibling_scopes).
          method_hits << ValueHit.new(methods, offset, block_start, block_end, !braced)
          if braced && block_start && block_end
            method_regions << Region.new(methods, block_start, block_end)
          end
        elsif !paths.empty?
          path_hits << ValueHit.new(paths, offset, block_start, block_end, !braced)
          if block_start && block_end
            path_regions << Region.new(paths, block_start, block_end)
          end
        end
      end

      scan_switches(handler.body, refs.method_refs, refs.path_refs) do |kind, values, case_start, case_end|
        if kind == :method
          method_hits << ValueHit.new(values, case_start, case_start, case_end)
          method_regions << Region.new(values, case_start, case_end)
        else
          path_hits << ValueHit.new(values, case_start, case_start, case_end)
          path_regions << Region.new(values, case_start, case_end)
        end
      end

      # Only ever tested negated (`if (!m) return 404`): the route is the
      # rest of the handler after the `exec`, so method branches below the
      # guard pair with it like they would inside an `if (m) { }` block.
      exec_aliases.each do |_, path, offset|
        next if tested_aliases.includes?(offset)
        path_hits << ValueHit.new([path], offset, offset, handler.body.size)
        path_regions << Region.new([path], offset, handler.body.size)
      end

      method_region_index = RegionIndex.new(method_regions)
      path_region_index = RegionIndex.new(path_regions)
      method_hit_index = HitOffsetIndex.new(method_hits)

      path_hits.each do |hit|
        scoped_methods = method_region_index.values_at(hit.offset)
        if scoped_methods.empty?
          next if method_hit_inside_path_region?(path_region_index, method_hit_index, hit)

          scoped_methods = ["GET"]
        end

        scoped_methods.each do |method|
          hit.values.each { |path| routes << RouteHit.new(method, path, hit.offset, hit.scope_start_pos, hit.scope_end_pos, hit.unbraced?) }
        end
      end

      method_hits.each do |hit|
        scoped_paths = path_region_index.values_at(hit.offset)
        scoped_paths.each do |path|
          hit.values.each { |method| routes << RouteHit.new(method, path, hit.offset, hit.scope_start_pos, hit.scope_end_pos, hit.unbraced?) }
        end
      end

      dedupe_route_hits(routes)
    end

    private def self.request_refs(body : String, request_name : String) : RequestRefs
      method_refs = ["#{request_name}.method"]
      path_refs = ["#{request_name}.url"]
      parsed_url_objects = Set(String).new

      req_ref = Regex.escape(request_name)
      method_alias_re = memo_ref_regex("req-method", request_name) do |_|
        /(?:const|let|var)\s+([A-Za-z_$]\w*)\s*=\s*#{req_ref}\s*\.\s*method\b/
      end
      url_alias_re = memo_ref_regex("req-url", request_name) do |_|
        /(?:const|let|var)\s+([A-Za-z_$]\w*)\s*=\s*#{req_ref}\s*\.\s*url\b/
      end
      new_url_alias_re = memo_ref_regex("req-new-url", request_name) do |_|
        /(?:const|let|var)\s+([A-Za-z_$]\w*)\s*=\s*new\s+URL\s*\([^)]*#{req_ref}\s*\.\s*url[^)]*\)/
      end
      parsed_url_alias_re = memo_ref_regex("req-url-parse", request_name) do |_|
        /(?:const|let|var)\s+([A-Za-z_$]\w*)\s*=\s*(?:url|URL)\s*\.\s*parse\s*\([^)]*#{req_ref}\s*\.\s*url[^)]*\)/
      end
      direct_pathname_alias_re = memo_ref_regex("req-new-url-pathname", request_name) do |_|
        /(?:const|let|var)\s+([A-Za-z_$]\w*)\s*=\s*new\s+URL\s*\([^)]*#{req_ref}\s*\.\s*url[^)]*\)\s*\.\s*pathname\b/
      end
      request_destructure_re = memo_ref_regex("req-destructure", request_name) do |_|
        /(?:const|let|var)\s*\{\s*([^}]+)\s*\}\s*=\s*#{req_ref}\b/
      end

      body.scan(method_alias_re) do |match|
        method_refs << match[1] if match.size > 1
      end

      body.scan(url_alias_re) do |match|
        path_refs << match[1] if match.size > 1
      end

      body.scan(new_url_alias_re) do |match|
        if match.size > 1
          parsed_url_objects.add(match[1])
          path_refs << "#{match[1]}.pathname"
        end
      end

      body.scan(parsed_url_alias_re) do |match|
        if match.size > 1
          parsed_url_objects.add(match[1])
          path_refs << "#{match[1]}.pathname"
        end
      end

      parsed_url_objects.each do |object_name|
        pathname_alias_re = memo_ref_regex("url-pathname", object_name) do |_|
          /(?:const|let|var)\s+([A-Za-z_$]\w*)\s*=\s*#{Regex.escape(object_name)}\s*\.\s*pathname\b/
        end
        body.scan(pathname_alias_re) do |match|
          path_refs << match[1] if match.size > 1
        end
      end

      body.scan(direct_pathname_alias_re) do |match|
        path_refs << match[1] if match.size > 1
      end

      # const { pathname } = new URL(req.url)
      url_destructure_re = memo_ref_regex("url-destructure", request_name) do |ref_re|
        /(?:const|let|var)\s*\{\s*([^}]+)\s*\}\s*=\s*new\s+URL\s*\([^)]*#{ref_re}\s*\.\s*url[^)]*\)/
      end
      body.scan(url_destructure_re) do |match|
        match[1].split(",").each do |raw_part|
          source_name, local_name = destructured_pair(raw_part)
          path_refs << local_name if source_name == "pathname"
        end
      end

      body.scan(request_destructure_re) do |match|
        next unless match.size > 1
        match[1].split(",").each do |raw_part|
          source_name, local_name = destructured_pair(raw_part)
          case source_name
          when "method"
            method_refs << local_name
          when "url"
            path_refs << local_name
          end
        end
      end

      RequestRefs.new(method_refs.uniq, path_refs.uniq)
    end

    private def self.destructured_pair(raw_part : String) : Tuple(String, String)
      part = raw_part.strip
      part = part.split("=", 2).first.strip
      if part.includes?(":")
        pieces = part.split(":", 2).map(&.strip)
        {pieces[0], pieces[1]}
      else
        {part, part}
      end
    end

    private def self.scan_if_conditions(body : String, & : String, Int32, Int32?, Int32?, Bool -> Nil) : Nil
      body.scan(/\bif\s*\(/) do |match|
        if_start = match.begin(0) || 0
        open_paren = body.index('(', if_start)
        next unless open_paren
        close_paren = JSRouteExtractor.find_matching_paren(body, open_paren)
        next unless close_paren

        condition = body[(open_paren + 1)...close_paren]
        block_start = nil.as(Int32?)
        block_end = nil.as(Int32?)
        braced = false
        after_condition = skip_whitespace(body, close_paren + 1)
        if after_condition < body.size && body[after_condition] == '{'
          if close_brace = JSRouteExtractor.find_matching_brace(body, after_condition)
            block_start = after_condition + 1
            block_end = close_brace
            braced = true
          end
        elsif after_condition < body.size
          # `if (cond) return send(...)`: the branch is one statement.
          block_start = after_condition
          block_end = statement_end(body, after_condition)
        end

        yield condition, if_start, block_start, block_end, braced
      end
    end

    # End of the single statement starting at `from`: the first `;` or newline
    # outside any bracket or string, so a one-line `if (c) return f(a, b)` ends
    # at its own line and a multi-line call is kept whole.
    private def self.statement_end(body : String, from : Int32) : Int32
      depth = 0
      quote = nil.as(Char?)
      i = from
      while i < body.size
        ch = body[i]
        if q = quote
          if ch == '\\'
            i += 1
          elsif ch == q
            quote = nil
          end
        elsif ch == '"' || ch == '\'' || ch == '`'
          quote = ch
        elsif ch == '(' || ch == '[' || ch == '{'
          depth += 1
        elsif ch == ')' || ch == ']' || ch == '}'
          return i if depth == 0
          depth -= 1
        elsif depth == 0 && (ch == ';' || ch == '\n')
          return i
        end
        i += 1
      end
      body.size
    end

    private def self.scan_switches(body : String,
                                   method_refs : Array(String),
                                   path_refs : Array(String),
                                   & : Symbol, Array(String), Int32, Int32 -> Nil) : Nil
      body.scan(/\bswitch\s*\(/) do |match|
        switch_start = match.begin(0) || 0
        open_paren = body.index('(', switch_start)
        next unless open_paren
        close_paren = JSRouteExtractor.find_matching_paren(body, open_paren)
        next unless close_paren
        expression = body[(open_paren + 1)...close_paren]
        kind = if expression_matches_ref?(expression, method_refs)
                 :method
               elsif expression_matches_ref?(expression, path_refs)
                 :path
               else
                 next
               end

        open_brace = body.index('{', close_paren)
        next unless open_brace
        close_brace = JSRouteExtractor.find_matching_brace(body, open_brace)
        next unless close_brace

        case_hits = [] of Tuple(Array(String), Int32)
        switch_body = body[(open_brace + 1)...close_brace]
        switch_body.scan(/\bcase\s*['"]([^'"]+)['"]\s*:/) do |case_match|
          raw_value = case_match[1]
          values = if kind == :method
                     method = normalize_method(raw_value)
                     method.empty? ? [] of String : [method]
                   else
                     path = normalize_path(raw_value)
                     path.empty? ? [] of String : [path]
                   end
          next if values.empty?

          case_start = open_brace + 1 + (case_match.begin(0) || 0)
          case_hits << {values, case_start}
        end

        case_hits.each_with_index do |(values, case_start), idx|
          # A case spans [case_start, next_case_start). Region membership in
          # `values_for_offset` is inclusive on both ends, so make the end
          # exclusive (next case start - 1) — otherwise the next case label is
          # treated as still inside this case and mis-scopes nested switches.
          case_end = if next_hit = case_hits[idx + 1]?
                       next_hit[1] - 1
                     else
                       close_brace
                     end
          yield kind, values, case_start, case_end
        end
      end
    end

    # Memoized per-ref scan patterns. These interpolated literals used to be
    # recompiled on every call — once per scanned if-condition — while ref
    # cardinality per file is tiny ("req.method", "req.url", a destructured
    # local), so compile each (pattern, ref) pair once process-wide.
    @@ref_scan_res = {} of String => Regex
    @@ref_scan_mutex = Mutex.new

    private def self.memo_ref_regex(kind : String, ref : String, & : String -> Regex) : Regex
      @@ref_scan_mutex.synchronize do
        @@ref_scan_res["#{kind}:#{ref}"] ||= yield ref_pattern(ref)
      end
    end

    private def self.extract_methods(condition : String, refs : Array(String)) : Array(String)
      methods = [] of String
      refs.each do |ref|
        eq_re = memo_ref_regex("m-eq", ref) do |ref_re|
          /#{ref_re}(?:\s*\.\s*toUpperCase\s*\(\s*\))?\s*(?:===|==)\s*['"]([A-Za-z]+)['"]/i
        end
        condition.scan(eq_re) do |match|
          method = normalize_method(match[1])
          methods << method unless method.empty?
        end
        rev_re = memo_ref_regex("m-rev", ref) do |ref_re|
          /['"]([A-Za-z]+)['"]\s*(?:===|==)\s*#{ref_re}(?:\s*\.\s*toUpperCase\s*\(\s*\))?/i
        end
        condition.scan(rev_re) do |match|
          method = normalize_method(match[1])
          methods << method unless method.empty?
        end
        inc_re = memo_ref_regex("m-inc", ref) do |ref_re|
          /\[\s*([^\]]+)\]\s*\.\s*includes\s*\(\s*#{ref_re}\s*\)/i
        end
        condition.scan(inc_re) do |match|
          match[1].scan(/['"]([A-Za-z]+)['"]/) do |method_match|
            method = normalize_method(method_match[1])
            methods << method unless method.empty?
          end
        end
      end

      methods.uniq
    end

    private def self.extract_paths(condition : String, refs : Array(String)) : Array(String)
      paths = [] of String
      refs.each do |ref|
        eq_re = memo_ref_regex("p-eq", ref) do |ref_re|
          /#{ref_re}\s*(?:===|==)\s*['"`]([^'"`]+)['"`]/
        end
        condition.scan(eq_re) do |match|
          path = normalize_path(match[1])
          paths << path unless path.empty?
        end
        rev_re = memo_ref_regex("p-rev", ref) do |ref_re|
          /['"`]([^'"`]+)['"`]\s*(?:===|==)\s*#{ref_re}/
        end
        condition.scan(rev_re) do |match|
          path = normalize_path(match[1])
          paths << path unless path.empty?
        end
        starts_re = memo_ref_regex("p-starts", ref) do |ref_re|
          /#{ref_re}\s*\.\s*startsWith\s*\(\s*['"`]([^'"`]+)['"`]/
        end
        condition.scan(starts_re) do |match|
          path = normalize_path(match[1])
          paths << path unless path.empty?
        end
        inc_re = memo_ref_regex("p-inc", ref) do |ref_re|
          /\[\s*([^\]]+)\]\s*\.\s*includes\s*\(\s*#{ref_re}\s*\)/
        end
        condition.scan(inc_re) do |match|
          match[1].scan(/['"`]([^'"`]+)['"`]/) do |path_match|
            path = normalize_path(path_match[1])
            paths << path unless path.empty?
          end
        end
      end

      paths.uniq
    end

    private def self.expression_matches_ref?(expression : String, refs : Array(String)) : Bool
      refs.any? do |ref|
        expr_re = memo_ref_regex("expr", ref) do |ref_re|
          /^\s*#{ref_re}\s*$/
        end
        expression.matches?(expr_re)
      end
    end

    private def self.ref_pattern(ref : String) : String
      if ref.includes?(".")
        ref.split(".").map { |part| Regex.escape(part) }.join("\\s*\\.\\s*")
      else
        "\\b#{Regex.escape(ref)}\\b"
      end
    end

    private def self.method_hit_inside_path_region?(path_regions : RegionIndex, method_hits : HitOffsetIndex, path_hit : ValueHit) : Bool
      path_regions.matching_regions(path_hit.offset).any? do |region|
        next false unless path_hit.values.any? { |path| region.values.includes?(path) }

        method_hits.any_between?(region.start_pos, region.end_pos)
      end
    end

    private def self.dedupe_route_hits(routes : Array(RouteHit)) : Array(RouteHit)
      result = [] of RouteHit
      seen = Set(Tuple(String, String)).new
      routes.each do |route|
        key = {route.method, route.path}
        next if seen.includes?(key)

        seen << key
        result << route
      end
      result
    end

    private def self.extract_params(handler : Handler, hit : RouteHit, endpoint : Endpoint, siblings : Array(RouteHit)) : Nil
      body = hit.unbraced? ? without_sibling_scopes(handler.body, hit, siblings) : scoped_body(handler.body, hit.scope_start_pos, hit.scope_end_pos)
      if handler.request_name != "req"
        body = body.gsub(/\b#{Regex.escape(handler.request_name)}\s*\./, "req.")
      end

      JSRouteExtractor.extract_request_params(body, endpoint, {"header", "cookie"})
      extract_fetch_request_params(body, endpoint)
    end

    # Query and body params a Fetch-API / node:http handler reads from a
    # request spelled `req`: `searchParams.get("q")`, `URLSearchParams`,
    # `JSON.parse(...)`, `await req.json()` / `req.formData()`. Shared with
    # the file-routed serverless adapters, which normalize their request
    # name to `req` first.
    def self.extract_fetch_request_params(body : String, endpoint : Endpoint) : Nil
      extract_query_params(body, endpoint)
      extract_json_body_params(body, endpoint)
    end

    # A one-statement guard (`if (path === '/a') return f(q)`) has no block to
    # scope to, so the handler body stays whole minus the other routes'
    # guards: params read above the dispatch are shared by every branch,
    # while a branch's own reads stay with its route. A guard that holds this
    # one (nested tests) is kept.
    private def self.without_sibling_scopes(body : String, hit : RouteHit, siblings : Array(RouteHit)) : String
      from = hit.scope_start_pos
      to = hit.scope_end_pos
      return body unless from && to

      cuts = siblings.compact_map do |other|
        s = other.scope_start_pos
        e = other.scope_end_pos
        next unless s && e && s >= 0 && s < e && e <= body.size
        next if (s <= from && to <= e) || (from <= s && e <= to)
        {s, e}
      end.uniq!.sort!
      return body if cuts.empty?

      String.build do |io|
        pos = 0
        cuts.each do |s, e|
          io << body[pos...s] if s > pos
          pos = e if e > pos
        end
        io << body[pos..] if pos < body.size
      end
    end

    private def self.scoped_body(body : String, scope_start : Int32?, scope_end : Int32?) : String
      return body unless scope_start && scope_end
      return body unless scope_start >= 0 && scope_start < scope_end && scope_end <= body.size

      body[scope_start...scope_end]
    end

    private def self.extract_query_params(body : String, endpoint : Endpoint) : Nil
      body.scan(/\.\s*searchParams\s*\.\s*(?:get|getAll|has)\s*\(\s*['"]([^'"]+)['"]/) do |match|
        endpoint.push_param(Param.new(match[1], "", "query")) if match.size > 1
      end

      body.scan(/(?:const|let|var)\s+([A-Za-z_$]\w*)\s*=\s*new\s+URLSearchParams\s*\(/) do |match|
        next unless match.size > 1
        params_name = match[1]
        body.scan(/\b#{Regex.escape(params_name)}\s*\.\s*(?:get|getAll|has)\s*\(\s*['"]([^'"]+)['"]/) do |param_match|
          endpoint.push_param(Param.new(param_match[1], "", "query")) if param_match.size > 1
        end
      end

      body.scan(/\b[A-Za-z_$]\w*\s*\.\s*query\s*\.\s*([A-Za-z_$]\w*)/) do |match|
        endpoint.push_param(Param.new(match[1], "", "query")) if match.size > 1
      end

      body.scan(/\b[A-Za-z_$]\w*\s*\.\s*query\s*\[\s*['"]([^'"]+)['"]\s*\]/) do |match|
        name, stop = JSRequestKey.read(body, match.byte_begin(1) - 1) || next
        cursor = Char::Reader.new(body, stop)
        while cursor.has_next? && cursor.current_char.whitespace?
          cursor.next_char
        end
        next unless cursor.has_next? && cursor.current_char == ']'
        endpoint.push_param(Param.new(name, "", "query"))
      end
    end

    private def self.extract_json_body_params(body : String, endpoint : Endpoint) : Nil
      body.scan(/(?:const|let|var)\s*\{\s*([^}]+)\s*\}\s*=\s*JSON\s*\.\s*parse\s*\(/) do |match|
        next unless match.size > 1
        match[1].split(",").each do |raw_param|
          name = clean_destructured_param(raw_param)
          endpoint.push_param(Param.new(name, "", "json")) unless name.empty?
        end
      end

      body.scan(/JSON\s*\.\s*parse\s*\([^)]*\)\s*\.\s*([A-Za-z_$]\w*)/) do |match|
        endpoint.push_param(Param.new(match[1], "", "json")) if match.size > 1
      end

      # Fetch-API Request (Bun/Deno): `const { a } = await req.json()`,
      # `const body = await req.json(); body.a`, `form.get("a")` on formData.
      body.scan(/(?:const|let|var)\s*\{\s*([^}]+)\s*\}\s*(?::[^=;]+)?=\s*\(?\s*await\s+req\s*\.\s*json\s*\(/) do |match|
        match[1].split(",").each do |raw_param|
          name = clean_destructured_param(raw_param)
          endpoint.push_param(Param.new(name, "", "json")) unless name.empty?
        end
      end
      body.scan(/(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*(?::[^=;]+)?=\s*\(?\s*await\s+req\s*\.\s*(json|formData)\s*\(/) do |match|
        param_type = match[2] == "json" ? "json" : "form"
        access_re = if param_type == "json"
                      memo_ref_regex("json-access", match[1]) { |ref_re| /#{ref_re}\s*\??\.\s*([A-Za-z_$][\w$]*)\b(?!\s*\()/ }
                    else
                      memo_ref_regex("form-access", match[1]) { |ref_re| /#{ref_re}\s*\??\.\s*(?:get|getAll|has)\s*\(\s*['"]([^'"]+)['"]/ }
                    end
        body.scan(access_re) do |access|
          endpoint.push_param(Param.new(access[1], "", param_type))
        end
      end
    end

    private def self.clean_destructured_param(raw_param : String) : String
      param = raw_param.split("=", 2).first.strip
      param = param.lchop("...").strip
      param = param.split(":", 2).first.strip
      param = param[1..-2] if param.size >= 2 &&
                              ((param.starts_with?("'") && param.ends_with?("'")) ||
                              (param.starts_with?("\"") && param.ends_with?("\"")))
      return "" unless param.matches?(/^[A-Za-z_$]\w*$/)

      param
    end

    private def self.normalize_method(raw_method : String) : String
      method = raw_method.upcase
      method = "DELETE" if method == "DEL"
      HTTP_METHODS.includes?(method) ? method : ""
    end

    private def self.normalize_path(raw_path : String) : String
      path = raw_path.strip
      return "" unless path.starts_with?("/")
      return "" if path.includes?("${")
      return "" if path.includes?(" ")
      return "" if path.size > 300

      Noir::URLPath.request_path(path)
    end

    private def self.split_top_level_args(content : String, start_pos : Int32, end_pos : Int32) : Array(Tuple(String, Int32))
      Noir::TopLevelSplit.split_spans(content, ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS, start_pos, end_pos)
    end

    # Splits the window as a string of its own: seeking to `start_pos` in the
    # whole file is O(start_pos) per call once it holds a multi-byte char.
    # `end_pos` is always a closing delimiter, so a trailing empty part gets
    # the same offset either way.
    private def self.split_top_level_args(src : CharOffsets, start_pos : Int32, end_pos : Int32) : Array(Tuple(String, Int32))
      return split_top_level_args(src.content, start_pos, end_pos) if src.ascii?
      split_top_level_args(src.slice(start_pos, end_pos), 0, end_pos - start_pos).map { |(part, offset)| {part, offset + start_pos} }
    end

    private def self.skip_whitespace(content : String, pos : Int32) : Int32
      i = pos
      while i < content.size && content[i].whitespace?
        i += 1
      end
      i
    end

    private def self.skip_whitespace(src : CharOffsets, pos : Int32) : Int32
      i = pos
      while (char = src.char_at(i)) && char.whitespace?
        i += 1
      end
      i
    end

    private def self.identifier_char?(char : Char) : Bool
      char.ascii_letter? || char.ascii_number? || char == '_' || char == '$'
    end
  end
end
