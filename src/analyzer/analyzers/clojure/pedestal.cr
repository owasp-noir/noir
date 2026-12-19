require "../../../models/analyzer"
require "../../../miniparsers/clojure_callee_extractor"
require "../../../utils/utils"
require "../../../miniparsers/clojure_scanner"
require "../../../utils/url_path"

module Analyzer::Clojure
  class Pedestal < Analyzer
    analyzer_for "clojure_pedestal"

    HTTP_METHODS = {
      ":get"     => "GET",
      ":post"    => "POST",
      ":put"     => "PUT",
      ":patch"   => "PATCH",
      ":delete"  => "DELETE",
      ":head"    => "HEAD",
      ":options" => "OPTIONS",
      ":trace"   => "TRACE",
      ":connect" => "CONNECT",
      ":query"   => "QUERY",
      ":any"     => "ANY",
    }

    HELPER_METHODS = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "patch"   => "PATCH",
      "delete"  => "DELETE",
      "head"    => "HEAD",
      "options" => "OPTIONS",
      "trace"   => "TRACE",
      "connect" => "CONNECT",
      "any"     => "ANY",
    }

    # Whole-file detection gate, evaluated once per candidate file.
    # `String#matches?` (PCRE2 JIT) replaces five naive `String#includes?`
    # char scans with a single pass; `Regex.union` auto-escapes each literal,
    # so it is provably equivalent to the OR-of-substrings it replaces.
    PEDESTAL_SOURCE_RE     = Regex.union("io.pedestal", "pedestal.service", "pedestal.route", "defroutes", "table-routes")
    ROUTE_HELPER_NAMESPACE = "io.pedestal.http.route"

    @route_helper_aliases = Set(String).new
    @route_helper_refs = Set(String).new
    @current_line_index : Noir::ClojureScanner::LineIndex?

    def analyze
      include_callee = callees_needed?
      get_files_by_extensions(Noir::ClojureScanner::CLOJURE_EXTENSIONS).each do |path|
        next if Noir::ClojureScanner.test_path?(base_relative_path(path))

        content = read_file_content(path)
        next unless pedestal_source?(content)
        @current_line_index = Noir::ClojureScanner::LineIndex.new(content)
        @route_helper_aliases, @route_helper_refs = route_helper_imports(content)

        # Per-file dedup (the key has no path component); a shared set across
        # files drops legitimate same-method+route endpoints (and their params)
        # from every file after the first.
        seen = Set(String).new
        function_callees = include_callee ? Noir::ClojureCalleeExtractor.function_callees(content, path) : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)).new
        walk_forms(content, 0, content.bytesize, "", path, seen, include_callee, function_callees)

        # Pedestal examples commonly syntax-quote route data so route names
        # are auto-qualified, then register that binding as `::http/routes`.
        # The general walker skips syntax quotes as data; revisit only those
        # route bindings that the service actually registers.
        active_route_vars(content).each do |name|
          syntaxquoted_route_ranges(content, name).each do |start_index, end_index|
            walk_forms(content, start_index, end_index, "", path, seen, include_callee, function_callees)
          end
        end
      end

      Fiber.yield
      @result
    end

    private def pedestal_source?(content : String) : Bool
      Noir::ClojureScanner.mask_code(content).matches?(PEDESTAL_SOURCE_RE)
    end

    private def active_route_vars(source : String) : Set(String)
      names = Set(String).new
      i = 0
      limit = source.bytesize
      while i < limit
        char = source.byte_at(i).unsafe_chr
        case char
        when ';'
          i = Noir::ClojureScanner.skip_comment(source, i, limit)
        when '"'
          i = Noir::ClojureScanner.skip_string(source, i, limit) + 1
        when '\\'
          i = Noir::ClojureScanner.skip_char_literal(source, i, limit) + 1
        when '\'', '`'
          i = Noir::ClojureScanner.end_of_form(source, i, limit)
        when '#'
          i = Noir::ClojureScanner.skip_hash(source, i, limit)
        else
          symbol, after_symbol = Noir::ClojureScanner.read_symbol(source, i, limit)
          if symbol == "::http/routes"
            value_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_symbol, limit)
            route_var, after_value = Noir::ClojureScanner.read_symbol(source, value_start, limit)
            names << Noir::ClojureScanner.base_symbol(route_var) unless route_var.empty?
            i = after_value > value_start ? after_value : value_start + 1
          else
            i = after_symbol > i ? after_symbol : i + 1
          end
        end
      end
      names
    end

    private def syntaxquoted_route_ranges(source : String, route_name : String) : Array(Tuple(Int32, Int32))
      ranges = [] of Tuple(Int32, Int32)
      i = 0
      limit = source.bytesize
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit

        if source.byte_at(i).unsafe_chr == '('
          form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '(', ')', limit)
          break if form_end <= i

          symbol_start = Noir::ClojureScanner.skip_ws_and_comments(source, i + 1, form_end)
          symbol, after_symbol = Noir::ClojureScanner.read_symbol(source, symbol_start, form_end)
          if {"def", "defonce"}.includes?(Noir::ClojureScanner.base_symbol(symbol))
            name_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_symbol, form_end)
            name, after_name = Noir::ClojureScanner.read_symbol(source, name_start, form_end)
            if Noir::ClojureScanner.base_symbol(name) == route_name
              value_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_name, form_end)
              if value_start < form_end && source.byte_at(value_start).unsafe_chr == '`'
                value_end = Noir::ClojureScanner.end_of_form(source, value_start, form_end)
                ranges << {value_start + 1, value_end} if value_end > value_start + 1
              end
            end
          end
          i = form_end + 1
        else
          i = Noir::ClojureScanner.end_of_form(source, i, limit)
        end
      end
      ranges
    end

    private def walk_forms(source : String,
                           start : Int32,
                           limit : Int32,
                           prefix : String,
                           path : String,
                           seen : Set(String),
                           include_callee : Bool,
                           function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)))
      i = start
      while i < limit
        case source.byte_at(i).unsafe_chr
        when ';'
          i = Noir::ClojureScanner.skip_comment(source, i, limit)
        when '"'
          i = Noir::ClojureScanner.skip_string(source, i, limit) + 1
        when '\'', '`'
          i = Noir::ClojureScanner.end_of_form(source, i, limit)
        when '#'
          i = Noir::ClojureScanner.skip_hash(source, i, limit)
        when '('
          form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '(', ')', limit)
          break if form_end <= i
          handled = process_list(source, i, form_end, prefix, path, seen, include_callee, function_callees)
          walk_forms(source, i + 1, form_end, prefix, path, seen, include_callee, function_callees) unless handled
          i = form_end + 1
        when '['
          vec_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
          break if vec_end <= i
          handled = process_route_vector(source, i, vec_end, prefix, path, seen, include_callee, function_callees)
          walk_forms(source, i + 1, vec_end, prefix, path, seen, include_callee, function_callees) unless handled
          i = vec_end + 1
        when '{'
          map_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', limit)
          break if map_end <= i
          handled = process_route_map(source, i, map_end, prefix, path, seen, include_callee, function_callees)
          walk_forms(source, i + 1, map_end, prefix, path, seen, include_callee, function_callees) unless handled
          i = map_end + 1
        else
          i += 1
        end
      end
    end

    private def process_list(source : String, list_start : Int32, list_end : Int32,
                             prefix : String,
                             path : String,
                             seen : Set(String),
                             include_callee : Bool,
                             function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry))) : Bool
      sym_start = Noir::ClojureScanner.skip_ws_and_comments(source, list_start + 1, list_end)
      symbol, after_symbol = Noir::ClojureScanner.read_symbol(source, sym_start, list_end)
      return false if symbol.empty?
      return true if Noir::ClojureScanner.comment_form?(symbol) || Noir::ClojureScanner.quote_form?(symbol)

      base = Noir::ClojureScanner.base_symbol(symbol)
      if method = helper_method(symbol, base)
        route_path, route_literal_end = Noir::ClojureScanner.first_string_literal(source, after_symbol, list_end)
        # Pedestal route helpers take a literal path beginning with `/`
        # (`(route/get "/health" [] handler)`). A namespaced verb whose first
        # string is a full URL — `(client/post "http://host/api" ...)` from
        # clj-http/http-kit — or a log message — `(log/trace "writing event")`
        # — is not a route; let the walker descend over it instead of emitting
        # a phantom endpoint (`join_path` would otherwise force a leading `/`).
        if route_path && route_path.starts_with?("/")
          handler_range = helper_handler_range(source, route_literal_end + 1, list_end)
          emit_endpoint(source, list_start, Noir::URLPath.absolute_join(prefix, route_path), method, path, seen, include_callee, function_callees, handler_range)
          true
        else
          false
        end
      elsif base == "table-routes"
        process_table_routes_call(source, after_symbol, list_end, prefix, path, seen, include_callee, function_callees)
        true
      elsif base == "describe-routes" || base == "routify" || base == "expand-routes" || base == "routes-from"
        walk_forms(source, after_symbol, list_end, prefix, path, seen, include_callee, function_callees)
        true
      else
        false
      end
    end

    private def helper_method(symbol : String, base : String) : String?
      if slash = symbol.rindex('/')
        namespace = symbol[0...slash]
        return unless namespace == ROUTE_HELPER_NAMESPACE || @route_helper_aliases.includes?(namespace)
      else
        return unless @route_helper_refs.includes?(base)
      end
      HELPER_METHODS[base]?
    end

    private def route_helper_imports(source : String) : Tuple(Set(String), Set(String))
      aliases = Set(String).new
      refs = Set(String).new
      i = 0
      limit = source.bytesize
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit

        if source.byte_at(i).unsafe_chr == '('
          form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '(', ')', limit)
          break if form_end <= i

          symbol_start = Noir::ClojureScanner.skip_ws_and_comments(source, i + 1, form_end)
          symbol, after_symbol = Noir::ClojureScanner.read_symbol(source, symbol_start, form_end)
          if {"ns", "clojure.core/ns"}.includes?(symbol) || {"require", "clojure.core/require"}.includes?(symbol)
            scan_route_libspecs(source, after_symbol, form_end, aliases, refs)
          end
          i = form_end + 1
        else
          i = Noir::ClojureScanner.end_of_form(source, i, limit)
        end
      end

      {aliases, refs}
    end

    private def scan_route_libspecs(source : String, start : Int32, limit : Int32,
                                    aliases : Set(String), refs : Set(String))
      i = start
      while i < limit
        case source.byte_at(i).unsafe_chr
        when ';'
          i = Noir::ClojureScanner.skip_comment(source, i, limit)
        when '"'
          i = Noir::ClojureScanner.skip_string(source, i, limit) + 1
        when '\\'
          i = Noir::ClojureScanner.skip_char_literal(source, i, limit) + 1
        when '['
          vector_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
          break if vector_end <= i
          scan_route_libspec(source, i + 1, vector_end, aliases, refs)
          i = vector_end + 1
        else
          i += 1
        end
      end
    end

    private def scan_route_libspec(source : String, start : Int32, limit : Int32,
                                   aliases : Set(String), refs : Set(String))
      namespace_start = Noir::ClojureScanner.skip_ws_and_comments(source, start, limit)
      namespace, after_namespace = Noir::ClojureScanner.read_symbol(source, namespace_start, limit)
      return unless namespace == ROUTE_HELPER_NAMESPACE

      i = after_namespace
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        option, after_option = Noir::ClojureScanner.read_symbol(source, i, limit)
        if option.empty?
          i = end_of_value(source, i, limit)
          next
        end

        value_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_option, limit)
        break if value_start >= limit
        case option
        when ":as"
          alias_name, after_alias = Noir::ClojureScanner.read_symbol(source, value_start, limit)
          aliases << alias_name unless alias_name.empty?
          i = after_alias
        when ":refer"
          if source.byte_at(value_start).unsafe_chr == '['
            vector_end = Noir::ClojureScanner.find_matching_delimiter(source, value_start, '[', ']', limit)
            break if vector_end <= value_start
            scan_route_helper_refs(source, value_start + 1, vector_end, refs)
            i = vector_end + 1
          else
            token, after_token = Noir::ClojureScanner.read_symbol(source, value_start, limit)
            if token == ":all"
              HELPER_METHODS.each_key { |name| refs << name }
              i = after_token
            else
              i = end_of_value(source, value_start, limit)
            end
          end
        else
          i = end_of_value(source, value_start, limit)
        end
      end
    end

    private def scan_route_helper_refs(source : String, start : Int32, limit : Int32, refs : Set(String))
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        symbol, after_symbol = Noir::ClojureScanner.read_symbol(source, i, limit)
        refs << symbol if HELPER_METHODS.has_key?(symbol)
        i = after_symbol > i ? after_symbol : i + 1
      end
    end

    private def process_table_routes_call(source : String, start : Int32, limit : Int32,
                                          prefix : String,
                                          path : String,
                                          seen : Set(String),
                                          include_callee : Bool,
                                          function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)))
      i = Noir::ClojureScanner.skip_ws_and_comments(source, start, limit)
      current_prefix = prefix

      if i < limit && source.byte_at(i).unsafe_chr == '{'
        map_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', limit)
        if map_end > i
          current_prefix = Noir::URLPath.absolute_join(prefix, extract_context(source, i + 1, map_end) || "")
          i = map_end + 1
        end
      end

      i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
      if i < limit && source.byte_at(i).unsafe_chr == '['
        vec_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
        if vec_end > i
          process_table_route_entries(source, i + 1, vec_end, current_prefix, path, seen, include_callee, function_callees)
          return
        end
      elsif i + 1 < limit && source.byte_at(i).unsafe_chr == '#' && source.byte_at(i + 1).unsafe_chr == '{'
        set_end = Noir::ClojureScanner.find_matching_delimiter(source, i + 1, '{', '}', limit)
        if set_end > i + 1
          process_table_route_entries(source, i + 2, set_end, current_prefix, path, seen, include_callee, function_callees)
          return
        end
      end

      walk_forms(source, i, limit, current_prefix, path, seen, include_callee, function_callees)
    end

    private def process_table_route_entries(source : String, start : Int32, limit : Int32,
                                            prefix : String,
                                            path : String,
                                            seen : Set(String),
                                            include_callee : Bool,
                                            function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)))
      i = start
      current_prefix = prefix
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit

        case source.byte_at(i).unsafe_chr
        when '['
          vec_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
          break if vec_end <= i
          process_route_vector(source, i, vec_end, current_prefix, path, seen, include_callee, function_callees)
          i = vec_end + 1
        when '{'
          map_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', limit)
          break if map_end <= i
          if context = extract_context(source, i + 1, map_end)
            current_prefix = Noir::URLPath.absolute_join(prefix, context)
          else
            process_route_map(source, i, map_end, current_prefix, path, seen, include_callee, function_callees)
          end
          i = map_end + 1
        else
          i = end_of_value(source, i, limit)
        end
      end
    end

    private def process_route_vector(source : String, vec_start : Int32, vec_end : Int32,
                                     prefix : String,
                                     path : String,
                                     seen : Set(String),
                                     include_callee : Bool,
                                     function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry))) : Bool
      i = Noir::ClojureScanner.skip_ws_and_comments(source, vec_start + 1, vec_end)
      if i >= vec_end || source.byte_at(i).unsafe_chr != '"'
        if prefix.starts_with?("/")
          walk_route_vector_body(source, i, vec_end, prefix, path, seen, include_callee, function_callees)
          return true
        end

        return false
      end

      str_end = Noir::ClojureScanner.skip_string(source, i, vec_end)
      return false if str_end <= i

      route_path = Noir::ClojureScanner.decode_string_literal(source.byte_slice(i, str_end - i + 1))
      return false unless route_path.starts_with?("/")

      full_path = Noir::URLPath.absolute_join(prefix, route_path)
      body_start = Noir::ClojureScanner.skip_ws_and_comments(source, str_end + 1, vec_end)
      return true if body_start >= vec_end

      value_end = end_of_value(source, body_start, vec_end)
      if value_end > body_start
        token = source.byte_slice(body_start, value_end - body_start)
        if method = route_method(token)
          handler_range = next_value_range(source, value_end, vec_end)
          emit_endpoint(source, body_start, full_path, method, path, seen, include_callee, function_callees, handler_range)
          return true
        end
      end

      walk_route_vector_body(source, body_start, vec_end, full_path, path, seen, include_callee, function_callees)
      true
    end

    private def walk_route_vector_body(source : String, start : Int32, limit : Int32,
                                       route_path : String,
                                       path : String,
                                       seen : Set(String),
                                       include_callee : Bool,
                                       function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)))
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit

        case source.byte_at(i).unsafe_chr
        when '{'
          map_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', limit)
          break if map_end <= i
          process_method_map(source, i + 1, map_end, route_path, path, seen, include_callee, function_callees)
          process_route_map(source, i, map_end, route_path, path, seen, include_callee, function_callees)
          i = map_end + 1
        when '['
          vec_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
          break if vec_end <= i
          process_route_vector(source, i, vec_end, route_path, path, seen, include_callee, function_callees)
          i = vec_end + 1
        when '('
          form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '(', ')', limit)
          break if form_end <= i
          handled = process_list(source, i, form_end, route_path, path, seen, include_callee, function_callees)
          walk_forms(source, i + 1, form_end, route_path, path, seen, include_callee, function_callees) unless handled
          i = form_end + 1
        else
          i = end_of_value(source, i, limit)
        end
      end
    end

    private def process_route_map(source : String, map_start : Int32, map_end : Int32,
                                  prefix : String,
                                  path : String,
                                  seen : Set(String),
                                  include_callee : Bool,
                                  function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry))) : Bool
      context_prefix = Noir::URLPath.absolute_join(prefix, extract_context(source, map_start + 1, map_end) || "")
      verbose = process_verbose_map(source, map_start + 1, map_end, context_prefix, path, seen, include_callee, function_callees)
      path_keyed = process_path_keyed_map(source, map_start + 1, map_end, context_prefix, path, seen, include_callee, function_callees)
      verbose || path_keyed
    end

    private def process_verbose_map(source : String, start : Int32, limit : Int32,
                                    prefix : String,
                                    path : String,
                                    seen : Set(String),
                                    include_callee : Bool,
                                    function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry))) : Bool
      route_path = nil.as(String?)
      route_method = nil.as(String?)
      method_pos = start
      verbs_range = nil.as(Tuple(Int32, Int32)?)
      children_range = nil.as(Tuple(Int32, Int32)?)

      each_map_entry(source, start, limit) do |key, key_pos, value_start, value_end|
        case key
        when ":path"
          if value_start < value_end && source.byte_at(value_start).unsafe_chr == '"'
            str_end = Noir::ClojureScanner.skip_string(source, value_start, value_end)
            route_path = Noir::ClojureScanner.decode_string_literal(source.byte_slice(value_start, str_end - value_start + 1))
          end
        when ":verbs"
          verbs_range = {value_start, value_end}
        when ":method"
          token, _ = Noir::ClojureScanner.read_form_token(source, value_start, value_end)
          if method = route_method(token)
            route_method = method
            method_pos = key_pos
          end
        when ":children"
          children_range = {value_start, value_end}
        end
      end

      route_path_value = route_path
      return false unless route_path_value

      full_path = Noir::URLPath.absolute_join(prefix, route_path_value)
      if range = verbs_range
        v_start, v_end = range
        if v_start < v_end && source.byte_at(v_start).unsafe_chr == '{'
          process_method_map(source, v_start + 1, v_end - 1, full_path, path, seen, include_callee, function_callees)
        end
      elsif method = route_method
        emit_endpoint(source, method_pos, full_path, method, path, seen, include_callee, function_callees, nil)
      end

      if range = children_range
        c_start, c_end = range
        walk_forms(source, c_start, c_end, full_path, path, seen, include_callee, function_callees)
      end

      true
    end

    private def process_path_keyed_map(source : String, start : Int32, limit : Int32,
                                       prefix : String,
                                       path : String,
                                       seen : Set(String),
                                       include_callee : Bool,
                                       function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry))) : Bool
      handled = false
      each_map_entry(source, start, limit) do |key, key_pos, value_start, value_end|
        next unless key.starts_with?('"') && key.ends_with?('"')
        route_path = Noir::ClojureScanner.decode_string_literal(key)
        next unless route_path.starts_with?("/")
        handled = true

        full_path = Noir::URLPath.absolute_join(prefix, route_path)
        if value_start < value_end
          case source.byte_at(value_start).unsafe_chr
          when '{'
            process_method_map(source, value_start + 1, value_end - 1, full_path, path, seen, include_callee, function_callees)
            process_path_keyed_map(source, value_start + 1, value_end - 1, full_path, path, seen, include_callee, function_callees)
          when '['
            walk_forms(source, value_start, value_end, full_path, path, seen, include_callee, function_callees)
          else
            emit_endpoint(source, key_pos, full_path, "ANY", path, seen, include_callee, function_callees, {value_start, value_end})
          end
        end
      end
      handled
    end

    private def process_method_map(source : String, start : Int32, limit : Int32,
                                   route_path : String,
                                   path : String,
                                   seen : Set(String),
                                   include_callee : Bool,
                                   function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)))
      each_map_entry(source, start, limit) do |key, key_pos, value_start, value_end|
        if method = standard_method(key)
          emit_endpoint(source, key_pos, route_path, method, path, seen, include_callee, function_callees, {value_start, value_end})
        end
      end
    end

    private def standard_method(token : String) : String?
      HTTP_METHODS[token]?
    end

    private def route_method(token : String) : String?
      standard_method(token)
    end

    private def each_map_entry(source : String, start : Int32, limit : Int32, &)
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit

        key_pos = i
        key, after_key = Noir::ClojureScanner.read_form_token(source, i, limit)
        break if key.empty?

        value_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_key, limit)
        break if value_start >= limit
        value_end = end_of_value(source, value_start, limit)
        yield key, key_pos, value_start, value_end
        i = value_end
      end
    end

    private def emit_endpoint(source : String, offset : Int32, route_path : String, method : String,
                              path : String,
                              seen : Set(String),
                              include_callee : Bool,
                              function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)),
                              handler_range : Tuple(Int32, Int32)?)
      return unless route_path.starts_with?("/")
      key = "#{method}::#{route_path}"
      return if seen.includes?(key)
      seen << key

      endpoint = Endpoint.new(route_path, method, Details.new(PathInfo.new(path, source_line_number(source, offset))))
      Noir::URLPath.names(route_path, Noir::URLPath::COLON_OR_STAR_HYPHEN).uniq!.each do |name|
        add_param_once(endpoint, name, "path")
      end
      if include_callee && handler_range
        attach_handler_callees(endpoint, source, handler_range[0], handler_range[1], path, function_callees)
      end
      @result << endpoint
    end

    private def helper_handler_range(source : String, start : Int32, limit : Int32) : Tuple(Int32, Int32)?
      # Pedestal helper routes are usually `(route/get "/path" [] handler)`.
      first = next_value_range(source, start, limit)
      return unless first
      next_value_range(source, first[1], limit)
    end

    private def next_value_range(source : String, start : Int32, limit : Int32) : Tuple(Int32, Int32)?
      value_start = Noir::ClojureScanner.skip_ws_and_comments(source, start, limit)
      return if value_start >= limit
      value_end = end_of_value(source, value_start, limit)
      return if value_end <= value_start
      {value_start, value_end}
    end

    private def attach_handler_callees(endpoint : Endpoint,
                                       source : String,
                                       value_start : Int32,
                                       value_end : Int32,
                                       path : String,
                                       function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)))
      token, _ = Noir::ClojureScanner.read_form_token(source, value_start, value_end)
      return if token.empty?

      if token.starts_with?('(')
        body = source.byte_slice(value_start, value_end - value_start)
        line = source_line_number(source, value_start)
        Noir::ClojureCalleeExtractor.attach_to(endpoint, Noir::ClojureCalleeExtractor.callees_for_body(body, path, line))
      elsif handler_name = Noir::ClojureScanner.normalized_handler_symbol(token)
        if callees = function_callees[handler_name]?
          Noir::ClojureCalleeExtractor.attach_to(endpoint, callees)
        else
          endpoint.push_callee(Callee.new(handler_name, path: path, line: source_line_number(source, value_start)))
        end
      end
    end

    private def source_line_number(source : String, offset : Int32) : Int32
      if line_index = @current_line_index
        line_index.line(offset)
      else
        Noir::ClojureScanner.line_number_for(source, offset)
      end
    end

    private def add_param_once(endpoint : Endpoint, name : String, param_type : String)
      endpoint.push_param(Param.new(name, "", param_type))
    end

    private def extract_context(source : String, start : Int32, limit : Int32) : String?
      each_map_entry(source, start, limit) do |key, _key_pos, value_start, value_end|
        next unless {":context", ":io.pedestal.http/context", "::http/context"}.includes?(key)
        next unless value_start < value_end && source.byte_at(value_start).unsafe_chr == '"'
        str_end = Noir::ClojureScanner.skip_string(source, value_start, value_end)
        return Noir::ClojureScanner.decode_string_literal(source.byte_slice(value_start, str_end - value_start + 1))
      end
      nil
    end

    private def end_of_value(source : String, start : Int32, limit : Int32) : Int32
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
      when '\'', '`', '^'
        end_of_value(source, i + 1, limit)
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
  end
end
