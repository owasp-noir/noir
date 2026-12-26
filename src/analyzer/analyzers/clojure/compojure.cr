require "../../../models/analyzer"
require "../../../miniparsers/clojure_callee_extractor"
require "../../../utils/utils"
require "../../../miniparsers/clojure_scanner"
require "../../../utils/url_path"

module Analyzer::Clojure
  class Compojure < Analyzer
    analyzer_for "clojure_compojure"

    ROUTE_METHODS = {
      "GET"     => "GET",
      "POST"    => "POST",
      "PUT"     => "PUT",
      "DELETE"  => "DELETE",
      "PATCH"   => "PATCH",
      "HEAD"    => "HEAD",
      "OPTIONS" => "OPTIONS",
      "ANY"     => "ANY",
    }
    # compojure.api.resource method keys (keyword form inside the resource map).
    RESOURCE_METHODS = {
      ":get"     => "GET",
      ":post"    => "POST",
      ":put"     => "PUT",
      ":delete"  => "DELETE",
      ":patch"   => "PATCH",
      ":head"    => "HEAD",
      ":options" => "OPTIONS",
      ":any"     => "ANY",
    }
    # compojure-api restructuring directives that name request params with a
    # `[name :- Schema ...]` binding vector in the route body.
    RESTRUCTURING_PARAMS = {
      ":query-params"  => "query",
      ":body-params"   => "json",
      ":path-params"   => "path",
      ":form-params"   => "form",
      ":header-params" => "header",
    }
    # Whole-file detection gate, evaluated once per candidate file.
    # `String#matches?` (PCRE2 JIT) replaces four naive `String#includes?`
    # char scans with a single pass; `Regex.union` auto-escapes each literal,
    # so it is provably equivalent to the OR-of-substrings it replaces.
    COMPOJURE_SOURCE_RE = Regex.union("compojure.core", "compojure.api", "defroutes", "(context")

    # A `(defroutes name ...)` body, mountable by `(context "/p" [] name)`.
    record RoutesDef, path : String, source : String, body_start : Int32, form_end : Int32,
      line_index : Noir::ClojureScanner::LineIndex, aliases : Set(String)

    @defroutes = {} of String => RoutesDef
    # Defroutes reached only through a `context`: not served at the root.
    @context_only = Set(String).new
    @expanding = Set(String).new

    def analyze
      include_callee = callees_needed?
      sources = [] of Tuple(String, String, Noir::ClojureScanner::LineIndex, Set(String))
      get_files_by_extensions(Noir::ClojureScanner::CLOJURE_EXTENSIONS).each do |path|
        next if Noir::ClojureScanner.test_path?(base_relative_path(path))

        content = read_file_content(path)
        next unless compojure_source?(content)
        aliases = compojure_aliases(content)
        line_index = Noir::ClojureScanner::LineIndex.new(content)

        sources << {path, content, line_index, aliases}
      end

      index_mounted_routes(sources)
      sources.each do |path, content, line_index, aliases|
        scan_forms(content, 0, content.bytesize, "", path, include_callee, line_index, aliases)
      end

      Fiber.yield
      @result
    end

    # Index every `defroutes` and count how often each is mounted by a
    # `context`. One that appears nowhere else (outside `ns` forms) is
    # context-only.
    private def index_mounted_routes(sources : Array(Tuple(String, String, Noir::ClojureScanner::LineIndex, Set(String))))
      context_refs = Hash(String, Int32).new(0)
      sources.each do |path, content, line_index, aliases|
        index_forms(content, 0, content.bytesize, path, context_refs, line_index, aliases)
      end

      route_names = context_refs.keys.select { |name| @defroutes.has_key?(name) }.to_set
      return if route_names.empty?

      # Count every route symbol in one lexical pass. The previous implementation
      # compiled and ran a whole-file regex once per mounted route, and counted
      # names in comments, strings and quoted data as live references.
      occurrences = symbol_occurrences(sources, route_names)
      context_refs.each do |name, count|
        next unless @defroutes.has_key?(name)
        @context_only << name if occurrences[name] == count + 1
      end
    end

    private def index_forms(source : String, start_index : Int32, end_index : Int32, path : String,
                            context_refs : Hash(String, Int32), line_index : Noir::ClojureScanner::LineIndex,
                            aliases : Set(String))
      i = start_index
      while i < end_index
        case source.byte_at(i).unsafe_chr
        when ';'
          i = Noir::ClojureScanner.skip_comment(source, i, end_index)
        when '"'
          i = Noir::ClojureScanner.skip_string(source, i, end_index) + 1
        when '\'', '`'
          i = Noir::ClojureScanner.end_of_form(source, i, end_index)
        when '#'
          i = Noir::ClojureScanner.skip_hash(source, i, end_index)
        when '('
          form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '(', ')', end_index)
          break if form_end <= i

          symbol_start = Noir::ClojureScanner.skip_ws_and_comments(source, i + 1, form_end)
          symbol, after_symbol = Noir::ClojureScanner.read_symbol(source, symbol_start, form_end)
          case Noir::ClojureScanner.base_symbol(symbol)
          when "defroutes"
            if compojure_form?(symbol, aliases)
              name_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_symbol, form_end)
              name, body_start = Noir::ClojureScanner.read_symbol(source, name_start, form_end)
              @defroutes[name] ||= RoutesDef.new(path, source, body_start, form_end, line_index, aliases) unless name.empty?
            end
          when "context"
            if compojure_form?(symbol, aliases)
              each_context_symbol(source, after_symbol, form_end) { |name| context_refs[name] += 1 }
            end
          end
          unless Noir::ClojureScanner.comment_form?(symbol) || Noir::ClojureScanner.quote_form?(symbol)
            index_forms(source, after_symbol, form_end, path, context_refs, line_index, aliases)
          end
          i = form_end + 1
        else
          i += 1
        end
      end
    end

    # Bare symbols mounted by a `context` form, after its path and binding.
    private def each_context_symbol(source : String, args_start : Int32, form_end : Int32, &)
      context_path, path_end = route_path_literal(source, args_start, form_end)
      return unless context_path

      i = resource_end_of_value(source, path_end + 1, form_end) # binding vector
      while i < form_end
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, form_end)
        break if i >= form_end
        value_end = resource_end_of_value(source, i, form_end)
        break if value_end <= i
        yield Noir::ClojureScanner.base_symbol(source.byte_slice(i, value_end - i)) if source.byte_at(i).unsafe_chr.ascii_letter?
        i = value_end
      end
    end

    # Count references to the known route names in one pass per source file.
    # Comments, strings, `#_`, quote forms and ns declarations do not refer to
    # a live route. Var quotes (`#'routes`) still do.
    private def symbol_occurrences(sources : Array(Tuple(String, String, Noir::ClojureScanner::LineIndex, Set(String))), names : Set(String)) : Hash(String, Int32)
      counts = Hash(String, Int32).new(0)
      sources.each do |_, content, _, _|
        i = 0
        limit = content.bytesize
        while i < limit
          char = content.byte_at(i).unsafe_chr
          case char
          when ';'
            i = Noir::ClojureScanner.skip_comment(content, i, limit)
          when '"'
            i = Noir::ClojureScanner.skip_string(content, i, limit) + 1
          when '\\'
            i = Noir::ClojureScanner.skip_char_literal(content, i, limit) + 1
          when '\'', '`'
            i = Noir::ClojureScanner.end_of_form(content, i, limit)
          when '#'
            next_char = i + 1 < limit ? content.byte_at(i + 1).unsafe_chr : '\0'
            if next_char == '_'
              i = Noir::ClojureScanner.skip_hash(content, i, limit)
            elsif next_char == '\''
              symbol, after_symbol = Noir::ClojureScanner.read_symbol(content, i + 2, limit)
              count_symbol_occurrence(symbol, names, counts)
              i = after_symbol > i + 2 ? after_symbol : i + 2
            else
              i += 1
            end
          when '('
            symbol_start = Noir::ClojureScanner.skip_ws_and_comments(content, i + 1, limit)
            symbol, _ = Noir::ClojureScanner.read_symbol(content, symbol_start, limit)
            if {"ns", "clojure.core/ns"}.includes?(symbol) || Noir::ClojureScanner.comment_form?(symbol) || Noir::ClojureScanner.quote_form?(symbol)
              form_end = Noir::ClojureScanner.find_matching_delimiter(content, i, '(', ')', limit)
              i = form_end > i ? form_end + 1 : limit
            else
              i += 1
            end
          else
            if char.whitespace? || char == ',' || {')', '[', ']', '{', '}', '"'}.includes?(char)
              i += 1
            else
              symbol, after_symbol = Noir::ClojureScanner.read_symbol(content, i, limit)
              count_symbol_occurrence(symbol, names, counts)
              i = after_symbol > i ? after_symbol : i + 1
            end
          end
        end
      end
      counts
    end

    private def count_symbol_occurrence(symbol : String, names : Set(String), counts : Hash(String, Int32))
      return if symbol.empty? || symbol.starts_with?(':')

      # A deref is still a live reference (`@routes`).
      name = symbol
      while name.starts_with?('@')
        name = name[1..]
      end
      name = Noir::ClojureScanner.base_symbol(name)
      counts[name] += 1 if names.includes?(name)
    end

    private def compojure_source?(content : String) : Bool
      Noir::ClojureScanner.mask_code(content).matches?(COMPOJURE_SOURCE_RE)
    end

    private def compojure_aliases(source : String) : Set(String)
      aliases = Set{"compojure.core", "compojure.api.sweet", "compojure.api.resource"}
      code = Noir::ClojureScanner.mask_code(source)
      i = 0
      limit = code.bytesize
      while i < limit
        if code.byte_at(i).unsafe_chr == '['
          vector_end = Noir::ClojureScanner.find_matching_delimiter(code, i, '[', ']', limit)
          if vector_end > i
            namespace_start = Noir::ClojureScanner.skip_ws_and_comments(code, i + 1, vector_end)
            namespace, after_namespace = Noir::ClojureScanner.read_symbol(code, namespace_start, vector_end)
            if aliases.includes?(namespace)
              scan_compojure_libspec_options(code, after_namespace, vector_end, aliases)
            end
            i = vector_end + 1
          else
            i += 1
          end
        else
          i += 1
        end
      end
      aliases
    end

    private def scan_compojure_libspec_options(source : String, start : Int32, limit : Int32, aliases : Set(String))
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        option, after_option = Noir::ClojureScanner.read_symbol(source, i, limit)
        value_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_option, limit)
        break if value_start >= limit
        if option == ":as"
          alias_name, after_alias = Noir::ClojureScanner.read_symbol(source, value_start, limit)
          aliases << alias_name unless alias_name.empty?
          i = after_alias
        else
          i = resource_end_of_value(source, value_start, limit)
        end
      end
    end

    private def compojure_form?(symbol : String, aliases : Set(String)) : Bool
      if slash = symbol.rindex('/')
        aliases.includes?(symbol[0...slash])
      else
        true
      end
    end

    private def route_method_for(symbol : String, base : String, aliases : Set(String)) : String?
      if slash = symbol.rindex('/')
        namespace = symbol[0...slash]
        return unless aliases.includes?(namespace)
      end
      ROUTE_METHODS[base]?
    end

    private def scan_forms(source : String, start_index : Int32, end_index : Int32, prefix : String, path : String,
                           include_callee : Bool, line_index : Noir::ClojureScanner::LineIndex, aliases : Set(String))
      i = start_index
      while i < end_index
        case source.byte_at(i).unsafe_chr
        when ';'
          i = Noir::ClojureScanner.skip_comment(source, i, end_index)
        when '"'
          i = Noir::ClojureScanner.skip_string(source, i, end_index) + 1
        when '\'', '`'
          i = Noir::ClojureScanner.end_of_form(source, i, end_index)
        when '#'
          i = Noir::ClojureScanner.skip_hash(source, i, end_index)
        when '('
          form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '(', ')', end_index)
          break if form_end <= i

          symbol_start = Noir::ClojureScanner.skip_ws_and_comments(source, i + 1, form_end)
          symbol, after_symbol = Noir::ClojureScanner.read_symbol(source, symbol_start, form_end)

          base = Noir::ClojureScanner.base_symbol(symbol)

          case base
          when "comment", "quote"
            unless Noir::ClojureScanner.comment_form?(symbol) || Noir::ClojureScanner.quote_form?(symbol)
              scan_forms(source, after_symbol, form_end, prefix, path, include_callee, line_index, aliases)
            end
          when "context"
            if compojure_form?(symbol, aliases)
              context_path, _ = route_path_literal(source, after_symbol, form_end)
              context_path = normalize_route_path(context_path) if context_path
              next_prefix = context_path ? Noir::URLPath.absolute_join(prefix, context_path) : prefix
              scan_forms(source, after_symbol, form_end, next_prefix, path, include_callee, line_index, aliases)
              # `(context "/users" [] user-routes)` mounts a `defroutes` by name.
              each_context_symbol(source, after_symbol, form_end) do |name|
                next unless (mounted = @defroutes[name]?) && @expanding.add?(name)
                scan_forms(mounted.source, mounted.body_start, mounted.form_end, next_prefix, mounted.path, include_callee, mounted.line_index, mounted.aliases)
                @expanding.delete(name)
              end
            else
              scan_forms(source, after_symbol, form_end, prefix, path, include_callee, line_index, aliases)
            end
          when "defroutes"
            if compojure_form?(symbol, aliases)
              name_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_symbol, form_end)
              name, _ = Noir::ClojureScanner.read_symbol(source, name_start, form_end)
              scan_forms(source, after_symbol, form_end, prefix, path, include_callee, line_index, aliases) unless @context_only.includes?(name)
            else
              scan_forms(source, after_symbol, form_end, prefix, path, include_callee, line_index, aliases)
            end
          when "routes"
            scan_forms(source, after_symbol, form_end, prefix, path, include_callee, line_index, aliases)
          when "resource"
            # compojure.api.resource: `(resource {:get {...} :post {...}})`
            # binds method handlers to the enclosing context path rather than
            # a route string. Falls back to plain recursion when the argument
            # is not a resource map (e.g. `(resource db Schema)`).
            unless compojure_form?(symbol, aliases) && add_resource(source, after_symbol, form_end, prefix, path, include_callee, line_index)
              scan_forms(source, after_symbol, form_end, prefix, path, include_callee, line_index, aliases)
            end
          else
            if route_method = route_method_for(symbol, base, aliases)
              add_route(source, i, after_symbol, form_end, prefix, path, route_method, include_callee, line_index)
            else
              scan_forms(source, after_symbol, form_end, prefix, path, include_callee, line_index, aliases)
            end
          end

          i = form_end + 1
        else
          i += 1
        end
      end
    end

    private def add_route(source : String, form_start : Int32, args_start : Int32, form_end : Int32,
                          prefix : String, path : String, method : String, include_callee : Bool,
                          line_index : Noir::ClojureScanner::LineIndex)
      raw_route_path, path_end = route_path_literal(source, args_start, form_end)
      return unless raw_route_path
      route_path = normalize_route_path(raw_route_path)

      full_path = Noir::URLPath.absolute_join(prefix, route_path)
      endpoint = Endpoint.new(full_path, method, Details.new(PathInfo.new(path, Noir::ClojureScanner.line_number_for(source, form_start, line_index: line_index))))

      path_param_names = Noir::ClojureScanner.extract_path_param_names(route_path)
      path_param_names.each do |name|
        endpoint.push_param(Param.new(name, "", "path"))
      end

      body_start = route_body_start(source, path_end + 1, form_end)
      if binding = extract_binding(source, path_end + 1, form_end)
        names = if binding.starts_with?('{')
                  extract_keys_from_map(binding, source, body_start, form_end)
                else
                  extract_query_param_names(binding)
                end
        names.each do |name|
          next if path_param_names.includes?(name)
          endpoint.push_param(Param.new(name, "", "query"))
        end
      end

      # compojure-api routes declare typed params via `:query-params`/etc.
      # directives in the body rather than the binding vector.
      extract_restructuring_params(source, body_start, form_end, endpoint)

      attach_route_callees(endpoint, source, path_end + 1, form_end, path, line_index) if include_callee

      @result << endpoint
    end

    private def attach_route_callees(endpoint : Endpoint, source : String, args_start : Int32, form_end : Int32,
                                     path : String, line_index : Noir::ClojureScanner::LineIndex)
      body_start = route_body_start(source, args_start, form_end)
      return if body_start >= form_end

      body = source.byte_slice(body_start, form_end - body_start)
      start_line = Noir::ClojureScanner.line_number_for(source, body_start, line_index: line_index)
      callees = Noir::ClojureCalleeExtractor.callees_for_body(body, path, start_line)
      Noir::ClojureCalleeExtractor.attach_to(endpoint, callees)
    end

    # Scan a route body for compojure-api restructuring directives
    # (`:query-params [x :- Long]`, `:body-params`, …) and lift their bound
    # names into endpoint params. Only top-level body forms are inspected, so
    # keywords nested inside the handler expression are never mistaken for
    # directives.
    private def extract_restructuring_params(source : String, body_start : Int32, form_end : Int32, endpoint : Endpoint)
      i = body_start
      while i < form_end
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, form_end)
        break if i >= form_end

        if source.byte_at(i).unsafe_chr == ':'
          keyword, after_kw = Noir::ClojureScanner.read_symbol(source, i, form_end)
          value_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_kw, form_end)
          value_end = resource_end_of_value(source, value_start, form_end)

          if (ptype = RESTRUCTURING_PARAMS[keyword]?) &&
             value_start < value_end && source.byte_at(value_start).unsafe_chr == '['
            bind_end = Noir::ClojureScanner.find_matching_delimiter(source, value_start, '[', ']', value_end)
            if bind_end > value_start
              binding_param_names(source, value_start + 1, bind_end).each do |name|
                add_param_once(endpoint, name, ptype)
              end
            end
          end

          i = value_end
        else
          i = resource_end_of_value(source, i, form_end)
        end
      end
    end

    # Extract the bound names from a compojure-api binding vector body such as
    # `x :- Long, y :- (describe Long "..")`. A symbol followed by `:-` is a
    # bound name; the schema form after `:-` is skipped. Map-destructuring and
    # `&` rest-bindings are ignored.
    private def binding_param_names(source : String, start : Int32, limit : Int32) : Array(String)
      forms = [] of String
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        form_end = resource_end_of_value(source, i, limit)
        break if form_end <= i
        forms << source.byte_slice(i, form_end - i).strip
        i = form_end
      end

      names = [] of String
      j = 0
      while j < forms.size
        token = forms[j]
        if j + 1 < forms.size && forms[j + 1] == ":-"
          names << token if param_symbol?(token)
          j += 3 # name, `:-`, schema
        elsif token == "&"
          j += 2 # `&`, rest-binding name
        elsif token.starts_with?('{')
          # Optional param with default: `{y :- Long 1}` binds `y`.
          if name = optional_param_name(token)
            names << name
          end
          j += 1
        else
          names << token if param_symbol?(token)
          j += 1
        end
      end
      names.uniq
    end

    private def optional_param_name(token : String) : String?
      if m = token.match(/\A\{\s*([A-Za-z_][\w\-!?*<>]*)\s+:-/)
        m[1]
      end
    end

    private def param_symbol?(token : String) : Bool
      return false if token.empty?
      return false if token == ":-" || token.starts_with?(':')
      !!token.match(/\A[A-Za-z_][\w\-!?*<>]*\z/)
    end

    private def add_param_once(endpoint : Endpoint, name : String, param_type : String)
      return if name.empty?
      endpoint.push_param(Param.new(name, "", param_type))
    end

    # `(resource {...})` (compojure.api.resource). The resource map keys the
    # HTTP methods it serves; the path is the enclosing context prefix. Returns
    # false when the first argument is not a map so the caller can fall back to
    # ordinary recursion. Each method value is itself a map that may carry a
    # `:handler`; a top-level `:handler` (no method key) serves every method.
    private def add_resource(source : String, args_start : Int32, form_end : Int32,
                             prefix : String, path : String, include_callee : Bool,
                             line_index : Noir::ClojureScanner::LineIndex) : Bool
      i = Noir::ClojureScanner.skip_ws_and_comments(source, args_start, form_end)
      # An optional `^metadata` form may precede the resource map
      # (`(resource ^:foo {...})`); skip the metadata and its value.
      while i < form_end && source.byte_at(i).unsafe_chr == '^'
        i = resource_end_of_value(source, i + 1, form_end)
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, form_end)
      end
      return false if i >= form_end
      return false unless source.byte_at(i).unsafe_chr == '{'

      map_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', form_end)
      return false if map_end <= i

      route_path = prefix.empty? ? "/" : prefix
      data_handler = resource_value_range(source, i + 1, map_end, ":handler")

      method_found = false
      each_resource_entry(source, i + 1, map_end) do |key, key_pos, value_start, value_end|
        if method = RESOURCE_METHODS[key]?
          method_found = true
          handler_range = resource_value_range(source, value_start, value_end, ":handler") || data_handler
          emit_resource_endpoint(source, key_pos, route_path, method, path, include_callee, line_index, handler_range)
        end
      end

      if !method_found && (dh = data_handler)
        emit_resource_endpoint(source, dh[0], route_path, "ANY", path, include_callee, line_index, dh)
      end

      true
    end

    private def emit_resource_endpoint(source : String, offset : Int32, route_path : String, method : String,
                                       path : String, include_callee : Bool, line_index : Noir::ClojureScanner::LineIndex,
                                       handler_range : Tuple(Int32, Int32)?)
      endpoint = Endpoint.new(route_path, method, Details.new(PathInfo.new(path, Noir::ClojureScanner.line_number_for(source, offset, line_index: line_index))))
      Noir::ClojureScanner.extract_path_param_names(route_path).each do |name|
        endpoint.push_param(Param.new(name, "", "path"))
      end

      if include_callee && handler_range
        body = source.byte_slice(handler_range[0], handler_range[1] - handler_range[0])
        start_line = Noir::ClojureScanner.line_number_for(source, handler_range[0], line_index: line_index)
        Noir::ClojureCalleeExtractor.attach_to(endpoint,
          Noir::ClojureCalleeExtractor.callees_for_body(body, path, start_line))
      end

      @result << endpoint
    end

    # Find the value byte-range of a top-level keyword key. When the scanned
    # span itself is a `{...}` map (a method-value map), descend into it; nested
    # values are skipped via `resource_end_of_value`.
    private def resource_value_range(source : String, start : Int32, limit : Int32, target_key : String) : Tuple(Int32, Int32)?
      i = Noir::ClojureScanner.skip_ws_and_comments(source, start, limit)
      return if i >= limit

      inner_start = i
      inner_limit = limit
      if source.byte_at(i).unsafe_chr == '{'
        map_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', limit)
        return if map_end <= i
        inner_start = i + 1
        inner_limit = map_end
      end

      result = nil.as(Tuple(Int32, Int32)?)
      each_resource_entry(source, inner_start, inner_limit) do |key, _key_pos, value_start, value_end|
        result = {value_start, value_end} if result.nil? && key == target_key
      end
      result
    end

    private def each_resource_entry(source : String, start : Int32, limit : Int32, &)
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        key_pos = i
        key, after_key = Noir::ClojureScanner.read_symbol(source, i, limit)
        if key.empty?
          i = resource_end_of_value(source, i, limit)
          next
        end

        value_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_key, limit)
        break if value_start >= limit
        value_end = resource_end_of_value(source, value_start, limit)
        yield key, key_pos, value_start, value_end
        i = value_end
      end
    end

    private def resource_end_of_value(source : String, start : Int32, limit : Int32) : Int32
      i = Noir::ClojureScanner.skip_ws_and_comments(source, start, limit)
      return i if i >= limit

      case source.byte_at(i).unsafe_chr
      when '"'
        e = Noir::ClojureScanner.skip_string(source, i, limit)
        e >= i ? e + 1 : limit
      when '('
        e = Noir::ClojureScanner.find_matching_delimiter(source, i, '(', ')', limit)
        e > i ? e + 1 : limit
      when '['
        e = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
        e > i ? e + 1 : limit
      when '{'
        e = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', limit)
        e > i ? e + 1 : limit
      when '\'', '`'
        resource_end_of_value(source, i + 1, limit)
      when '#'
        nxt = i + 1 < limit ? source.byte_at(i + 1).unsafe_chr : '\0'
        case nxt
        when '{', '('
          inner_close = nxt == '{' ? '}' : ')'
          e = Noir::ClojureScanner.find_matching_delimiter(source, i + 1, nxt, inner_close, limit)
          e > i + 1 ? e + 1 : limit
        when '"'
          e = Noir::ClojureScanner.skip_string(source, i + 1, limit)
          e >= i + 1 ? e + 1 : limit
        else
          _, after = Noir::ClojureScanner.read_symbol(source, i, limit)
          after
        end
      else
        _, after = Noir::ClojureScanner.read_symbol(source, i, limit)
        after > i ? after : i + 1
      end
    end

    private def route_body_start(source : String, index : Int32, limit : Int32) : Int32
      i = Noir::ClojureScanner.skip_ws_and_comments(source, index, limit)
      return i if i >= limit

      case source.byte_at(i).unsafe_chr
      when '['
        binding_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
        binding_end > i ? binding_end + 1 : i
      when '{'
        binding_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', limit)
        binding_end > i ? binding_end + 1 : i
      when '('
        i
      else
        _, after_symbol = Noir::ClojureScanner.read_symbol(source, i, limit)
        after_symbol
      end
    end

    # Compojure allows an inline regex constraint on a path param:
    # `:id{[0-9]+}` binds `id` and validates it against `[0-9]+`. The
    # constraint is routing metadata, not part of the matched URL, so strip
    # it to keep the endpoint path clean (`/user/:id`, not `/user/:id{[0-9]+}`).
    private def normalize_route_path(route_path : String) : String
      route_path.gsub(/(:[A-Za-z_][\w\-]*)\{[^{}]*\}/, "\\1")
    end

    private def extract_query_param_names(binding : String) : Array(String)
      return [] of String if !binding.starts_with?('[')

      names = [] of String
      inner = binding[1...binding.size - 1]

      # `:as`/`:or` followed by a `{...}` block bind/default the whole
      # request map — keys inside are existing symbols, not query params.
      # Strip those maps before any further harvesting.
      inner_clean = inner.gsub(/:(?:as|or)\s*\{[^{}]*\}/, " ")

      # Compojure's `:<<` applies a coercion fn to the preceding binding,
      # e.g. `[id :<< as-int]` or `[x :<< #(Integer/parseInt %)]`. Neither the
      # operator nor the coercion fn names a request param, so drop both. A fn
      # written as an anonymous `#(...)` reader or a `(fn …)` form must be
      # stripped *before* the bare-symbol rule, otherwise the loose word
      # scanner would harvest the Java class/method names inside it
      # (`Integer`, `parseInt`). Handles one level of nested parens.
      inner_clean = inner_clean.gsub(/:<<\s*#?\([^()]*(?:\([^()]*\)[^()]*)*\)/, " ")
      inner_clean = inner_clean.gsub(/:<<\s+[^\s\[\]{}()]+/, " ")

      # Vector binding may carry inline destructuring sub-maps like
      # `[foo {:keys [bar]}]`. Capture inline `:keys`/`:strs`/`:syms`
      # before stripping the embedded maps from token scanning.
      embedded_keys = extract_destructured_keys(inner_clean)

      # Strip embedded `{...}` blocks so we don't catch token names
      # *inside* destructuring shapes via the loose word scanner.
      inner_no_maps = inner_clean.gsub(/\{[^{}]*\}/, " ")

      skip_next = false
      inner_no_maps.scan(/:?[A-Za-z_][\w\-!?*]*/) do |match|
        token = match[0]

        # `:as` / `:or` bind the whole request map / supply defaults —
        # the following symbol is not a query param.
        if token == ":as" || token == ":or"
          skip_next = true
          next
        end

        # Skip Clojure-style keywords (`:foo`) entirely.
        next if token.starts_with?(':')

        if skip_next
          skip_next = false
          next
        end

        next if names.includes?(token)
        names << token
      end

      # Drop `&` rest-bindings: the symbol immediately after `&` collects
      # remaining args, not a query param. Detect by scanning the cleaned
      # inner so the `:as`/`:or` strip doesn't interfere.
      rest_match = inner_clean.match(/&\s+([A-Za-z_][\w\-!?*]*)/)
      if rest_match
        names.delete(rest_match[1])
      end

      embedded_keys.each do |key|
        next if names.includes?(key)
        names << key
      end

      names
    end

    RING_KEYS = Set{"params", "flash", "session", "headers", "cookies", "query-params", "form-params",
                    "route-params", "multipart-params", "request-method", "uri", "query-string", "scheme",
                    "server-name", "server-port", "remote-addr", "content-type", "content-length"}

    # The outer map destructures the Ring request. Only filter metadata
    # there: {{:keys [session]} :params} really does bind a field named session.
    private def extract_keys_from_map(binding : String, source : String, body_start : Int32, form_end : Int32) : Array(String)
      names = [] of String
      binding = Noir::ClojureScanner.mask_code(binding)
      limit = binding.bytesize - 1
      i = 1
      while i < limit
        key, after_key = Noir::ClojureScanner.read_form_token(binding, i, limit)
        break if key.empty?
        value, i = Noir::ClojureScanner.read_form_token(binding, after_key, limit)
        break if value.empty?
        if key.starts_with?('{')
          if value.in?(":params", ":query-params", ":form-params", ":route-params")
            names.concat(extract_destructured_keys(key))
          end
        elsif value.starts_with?('[')
          keys = extract_destructured_keys("#{key} #{value}")
          if key == ":keys"
            if keys.includes?("params") && body_start < form_end
              body = Noir::ClojureScanner.mask_code(source.byte_slice(body_start, form_end - body_start))
              names.concat(read_params_keys(body))
            end
            keys.reject! { |name| RING_KEYS.includes?(name) }
          end
          names.concat(keys)
        end
      end
      names.uniq
    end

    private def read_params_keys(body : String) : Array(String)
      names = [] of String
      # Avoid following a locally rebound params symbol.
      return names if body.matches?(/\((?:let|fn|loop)\s+\[\s*params\b/)
      body.scan(/\(\s*:([A-Za-z_][\w\-!?*]*)\s+params\s*\)/) { |m| names << m[1] }
      body.scan(/\(\s*let\s+\[\s*(\{[^{}]*\})\s+params(?=[\s,\]])/) do |m|
        names.concat(extract_destructured_keys(m[1]))
      end
      # In (-> params (update :page parse) ...), each update reads
      # its key. Stop at the first step that could replace the map.
      body.scan(/\(\s*->\s+params(?=[\s,(])/) do |m|
        i = m.byte_end(0)
        loop do
          step, i = Noir::ClojureScanner.read_form_token(body, i, body.bytesize)
          update = step.match(/\A\(\s*update\s+:([A-Za-z_][\w\-!?*]*)[\s,]/)
          break unless update
          names << update[1]
        end
      end
      names
    end

    private def extract_destructured_keys(text : String) : Array(String)
      keys = [] of String
      # Match plain `:keys`/`:strs`/`:syms` and namespace-qualified forms
      # like `:my.ns/keys` (the value half drops the namespace at bind time).
      text.scan(/:(?:[A-Za-z_][\w\-.]*\/)?(?:keys|strs|syms)\s+\[([^\]]+)\]/) do |match|
        match[1].scan(/[A-Za-z_][\w\-!?*]*/) do |inner|
          keys << inner[0]
        end
      end
      keys
    end

    private def extract_binding(source : String, index : Int32, limit : Int32) : String?
      i = Noir::ClojureScanner.skip_ws_and_comments(source, index, limit)
      return if i >= limit

      case source.byte_at(i).unsafe_chr
      when '['
        binding_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
        binding_end > i ? source.byte_slice(i, binding_end - i + 1) : nil
      when '{'
        binding_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', limit)
        binding_end > i ? source.byte_slice(i, binding_end - i + 1) : nil
      when '('
        nil
      else
        token, _ = Noir::ClojureScanner.read_symbol(source, i, limit)
        token.empty? ? nil : token
      end
    end

    # The path argument of a route / `context` macro can be a plain string
    # (`"/foo"`) or a vector carrying inline regex constraints
    # (`["/foo/:id" :id #"[0-9]+"]`). For the vector form the path is its first
    # string literal; return the index of the closing `]` so binding/body
    # parsing resumes after the whole vector rather than inside it.
    private def route_path_literal(source : String, index : Int32, limit : Int32) : Tuple(String?, Int32)
      i = Noir::ClojureScanner.skip_ws_and_comments(source, index, limit)
      if i < limit && source.byte_at(i).unsafe_chr == '['
        vec_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
        return {nil, index} if vec_end <= i
        route_path, _ = Noir::ClojureScanner.first_string_literal(source, i + 1, vec_end)
        return {route_path, vec_end}
      end

      Noir::ClojureScanner.first_string_literal(source, index, limit)
    end
  end
end
