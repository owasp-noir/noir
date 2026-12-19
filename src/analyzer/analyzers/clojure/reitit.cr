require "../../../models/analyzer"
require "../../../miniparsers/clojure_callee_extractor"
require "../../../utils/utils"
require "../../../miniparsers/clojure_scanner"
require "../../../utils/url_path"

module Analyzer::Clojure
  # Reitit is data-driven: routes are a vector tree
  # `["/prefix" {:get {...}} ["/child" {:post {...}}] ...]`
  # rather than nested macro calls. The walker descends through
  # vectors, accumulating the prefix, and pulls method handlers
  # out of the route-data map keyed by `:get`/`:post`/etc.
  class Reitit < Analyzer
    analyzer_for "clojure_reitit"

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
      ":any"     => "ANY",
    }

    PARAM_GROUPS = {
      ":query"  => "query",
      ":path"   => "path",
      ":header" => "header",
      ":body"   => "json",
      ":form"   => "form",
    }

    # spec `s/keys` keywords whose map keys are unqualified. `:req` / `:opt`
    # keep the namespace and are not this form.
    SPEC_UNQUALIFIED_KEYS = {":req-un", ":opt-un"}

    # Whole-file detection gate, evaluated once per candidate file.
    # `String#matches?` (PCRE2 JIT) replaces two naive `String#includes?`
    # char scans with a single pass; `Regex.union` auto-escapes each literal,
    # so it is provably equivalent to the OR-of-substrings it replaces.
    REITIT_SOURCE_RE = Regex.union("reitit.", "metosin/reitit")

    def analyze
      include_callee = callees_needed?
      get_files_by_extensions(Noir::ClojureScanner::CLOJURE_EXTENSIONS).each do |path|
        next if Noir::ClojureScanner.test_path?(base_relative_path(path))

        content = read_file_content(path)
        next unless reitit_source?(content)

        function_callees = include_callee ? Noir::ClojureCalleeExtractor.function_callees(content, path) : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)).new
        line_index = Noir::ClojureScanner::LineIndex.new(content)
        walk_forms(content, 0, content.bytesize, "", path, include_callee, function_callees, line_index)
      end

      Fiber.yield
      @result
    end

    private def reitit_source?(content : String) : Bool
      # Any `reitit.*` namespace marks a reitit file. Route data is often
      # split across namespaces that only pull a coercion/middleware ns
      # (`reitit.coercion.spec`, `reitit.ring.coercion`, …) rather than the
      # core/ring/http entry points, so match the family broadly.
      Noir::ClojureScanner.mask_code(content).matches?(REITIT_SOURCE_RE)
    end

    # Iterate forms looking for route-shaped vectors. A vector is
    # route-shaped if its first non-ws element is either a path
    # string (`"/...."`) or another route vector (a list of routes).
    private def walk_forms(source : String,
                           start : Int32,
                           limit : Int32,
                           prefix : String,
                           path : String,
                           include_callee : Bool,
                           function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)),
                           line_index : Noir::ClojureScanner::LineIndex)
      i = start
      while i < limit
        c = source.byte_at(i).unsafe_chr
        case c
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
          symbol, _ = Noir::ClojureScanner.read_symbol(source, Noir::ClojureScanner.skip_ws_and_comments(source, i + 1, form_end), form_end)
          unless Noir::ClojureScanner.comment_form?(symbol) || Noir::ClojureScanner.quote_form?(symbol)
            walk_forms(source, i + 1, form_end, prefix, path, include_callee, function_callees, line_index)
          end
          i = form_end + 1
        when '['
          vec_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
          break if vec_end <= i
          handled = try_process_routes(source, i, vec_end, prefix, path, include_callee, function_callees, line_index)
          walk_forms(source, i + 1, vec_end, prefix, path, include_callee, function_callees, line_index) unless handled
          i = vec_end + 1
        when '{'
          map_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', limit)
          break if map_end <= i
          walk_forms(source, i + 1, map_end, prefix, path, include_callee, function_callees, line_index)
          i = map_end + 1
        else
          i += 1
        end
      end
    end

    private def try_process_routes(source : String,
                                   vec_start : Int32,
                                   vec_end : Int32,
                                   prefix : String,
                                   path : String,
                                   include_callee : Bool,
                                   function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)),
                                   line_index : Noir::ClojureScanner::LineIndex) : Bool
      inner_start = vec_start + 1
      i = Noir::ClojureScanner.skip_ws_and_comments(source, inner_start, vec_end)
      return false if i >= vec_end

      case source.byte_at(i).unsafe_chr
      when '"'
        # Single route node: ["/path" ...body]
        str_end = Noir::ClojureScanner.skip_string(source, i, vec_end)
        return false if str_end <= i
        route_path = Noir::ClojureScanner.decode_string_literal(source.byte_slice(i, str_end - i + 1))
        return false unless route_path.starts_with?("/")
        process_route_vec(source, vec_start, vec_end, prefix, path, include_callee, function_callees, line_index)
        true
      when '['
        # List of routes: [["/a" ...] ["/b" ...]]
        child_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', vec_end)
        return false if child_end <= i
        j = Noir::ClojureScanner.skip_ws_and_comments(source, i + 1, child_end)
        return false if j >= child_end
        return false unless source.byte_at(j).unsafe_chr == '"'
        str_end = Noir::ClojureScanner.skip_string(source, j, child_end)
        return false if str_end <= j
        peek = Noir::ClojureScanner.decode_string_literal(source.byte_slice(j, str_end - j + 1))
        return false unless peek.starts_with?("/")
        process_route_list(source, inner_start, vec_end, prefix, path, include_callee, function_callees, line_index)
        true
      else
        false
      end
    end

    private def process_route_list(source : String,
                                   start : Int32,
                                   limit : Int32,
                                   prefix : String,
                                   path : String,
                                   include_callee : Bool,
                                   function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)),
                                   line_index : Noir::ClojureScanner::LineIndex)
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        c = source.byte_at(i).unsafe_chr
        if c == '['
          vec_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
          break if vec_end <= i
          process_route_vec(source, i, vec_end, prefix, path, include_callee, function_callees, line_index)
          i = vec_end + 1
        else
          i = end_of_value(source, i, limit)
        end
      end
    end

    private def process_route_vec(source : String,
                                  vec_start : Int32,
                                  vec_end : Int32,
                                  prefix : String,
                                  path : String,
                                  include_callee : Bool,
                                  function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)),
                                  line_index : Noir::ClojureScanner::LineIndex)
      i = Noir::ClojureScanner.skip_ws_and_comments(source, vec_start + 1, vec_end)
      return if i >= vec_end
      return unless source.byte_at(i).unsafe_chr == '"'

      str_end = Noir::ClojureScanner.skip_string(source, i, vec_end)
      return if str_end <= i

      route_path = Noir::ClojureScanner.decode_string_literal(source.byte_slice(i, str_end - i + 1))
      new_prefix = Noir::URLPath.absolute_join(prefix, route_path)

      # `["/path" handler]` — a bare handler (symbol / `#'var` / inline
      # `(fn …)`) in the data position is reitit shorthand for
      # `{:handler handler}` and responds to any method. Emit an ANY endpoint so
      # the route is not dropped; a map / child-vector in that position is left
      # to walk_route_body.
      token, _ = Noir::ClojureScanner.read_form_token(source, str_end + 1, vec_end, commas: false)
      if bare_route_handler?(token)
        handler_start = Noir::ClojureScanner.skip_ws_and_comments(source, str_end + 1, vec_end)
        handler_end = end_of_value(source, handler_start, vec_end)
        emit_endpoint(source, handler_start, handler_start, handler_end, new_prefix, "ANY", path, include_callee, function_callees, line_index, nil)
      end

      walk_route_body(source, str_end + 1, vec_end, new_prefix, path, include_callee, function_callees, line_index)
    end

    # A bare route handler in the data position is an inline `(fn …)`/`(partial
    # …)` form, a `#'var`/`'sym` reference, or a plain handler symbol. Maps,
    # child-route vectors, strings and keywords are not handlers.
    private def bare_route_handler?(token : String) : Bool
      return false if token.empty?
      return true if token.starts_with?('(')
      !Noir::ClojureScanner.normalized_handler_symbol(token).nil?
    end

    private def walk_route_body(source : String,
                                start : Int32,
                                limit : Int32,
                                prefix : String,
                                path : String,
                                include_callee : Bool,
                                function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)),
                                line_index : Noir::ClojureScanner::LineIndex)
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        c = source.byte_at(i).unsafe_chr
        case c
        when '{'
          map_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', limit)
          break if map_end <= i
          process_route_data_map(source, i + 1, map_end, prefix, path, include_callee, function_callees, line_index)
          i = map_end + 1
        when '['
          vec_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', limit)
          break if vec_end <= i
          process_route_vec(source, i, vec_end, prefix, path, include_callee, function_callees, line_index)
          i = vec_end + 1
        else
          i = end_of_value(source, i, limit)
        end
      end
    end

    private def process_route_data_map(source : String,
                                       start : Int32,
                                       limit : Int32,
                                       route_path : String,
                                       path : String,
                                       include_callee : Bool,
                                       function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)),
                                       line_index : Noir::ClojureScanner::LineIndex)
      # A route-data-level `:handler` (sibling to the method keys) is the
      # handler reitit uses for any method without its own. Locate it first so
      # method endpoints can fall back to it and so a method-less `:handler`
      # still produces an endpoint.
      data_handler = find_value_range(source, start, limit, ":handler")

      method_found = false
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        key_start = i
        key, after_key = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
        if key.empty?
          i = end_of_value(source, i, limit)
          next
        end

        v_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_key, limit)
        break if v_start >= limit
        val_end = end_of_value(source, v_start, limit)

        if method_name = HTTP_METHODS[key]?
          method_found = true
          emit_endpoint(source, key_start, v_start, val_end, route_path, method_name, path, include_callee, function_callees, line_index, data_handler)
        end

        i = val_end
      end

      # `["/path" {:handler h}]` (no method key) responds to every method.
      # Emit a single ANY endpoint so the route is not dropped entirely.
      if !method_found && (dh = data_handler)
        emit_endpoint(source, dh[0], dh[0], dh[1], route_path, "ANY", path, include_callee, function_callees, line_index, nil)
      end
    end

    # Find the value byte-range of a top-level `target_key` in a map at
    # `[start, limit)`. Nested maps are skipped via `end_of_value`, so only
    # first-level keys are inspected.
    private def find_value_range(source : String, start : Int32, limit : Int32, target_key : String) : Tuple(Int32, Int32)?
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        key, after_key = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
        if key.empty?
          i = end_of_value(source, i, limit)
          next
        end

        v_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_key, limit)
        break if v_start >= limit
        val_end = end_of_value(source, v_start, limit)

        return {v_start, val_end} if key == target_key
        i = val_end
      end
      nil
    end

    private def emit_endpoint(source : String, key_pos : Int32, v_start : Int32, v_end : Int32,
                              route_path : String,
                              method : String,
                              path : String,
                              include_callee : Bool,
                              function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)),
                              line_index : Noir::ClojureScanner::LineIndex,
                              data_handler : Tuple(Int32, Int32)? = nil)
      endpoint = Endpoint.new(route_path, method, Details.new(PathInfo.new(path, Noir::ClojureScanner.line_number_for(source, key_pos, line_index: line_index))))

      Noir::ClojureScanner.extract_path_param_names(route_path).each do |name|
        endpoint.push_param(Param.new(name, "", "path"))
      end

      if v_start < v_end && source.byte_at(v_start).unsafe_chr == '{'
        map_end = Noir::ClojureScanner.find_matching_delimiter(source, v_start, '{', '}', v_end)
        if map_end > v_start
          extract_params_from_method_map(source, v_start + 1, map_end, endpoint, route_path)
        end
      end

      attach_method_callees(endpoint, source, v_start, v_end, path, function_callees, line_index, data_handler) if include_callee

      @result << endpoint
    end

    private def attach_method_callees(endpoint : Endpoint,
                                      source : String,
                                      v_start : Int32,
                                      v_end : Int32,
                                      path : String,
                                      function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)),
                                      line_index : Noir::ClojureScanner::LineIndex,
                                      data_handler : Tuple(Int32, Int32)? = nil)
      return if v_start >= v_end

      if source.byte_at(v_start).unsafe_chr == '{'
        map_end = Noir::ClojureScanner.find_matching_delimiter(source, v_start, '{', '}', v_end)
        return unless map_end > v_start
        attached = attach_handler_map_callees(source, v_start + 1, map_end, endpoint, path, function_callees, line_index)
        # `{:get {:parameters ...}}` carries no method-level handler; fall back
        # to the route-data `:handler` reitit would dispatch to.
        if !attached && (dh = data_handler)
          attach_handler_value(endpoint, source, dh[0], dh[1], path, function_callees, line_index)
        end
      else
        attach_handler_value(endpoint, source, v_start, v_end, path, function_callees, line_index)
      end
    end

    private def attach_handler_map_callees(source : String,
                                           start : Int32,
                                           limit : Int32,
                                           endpoint : Endpoint,
                                           path : String,
                                           function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)),
                                           line_index : Noir::ClojureScanner::LineIndex) : Bool
      attached = false
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        key, after_key = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
        if key.empty?
          i = end_of_value(source, i, limit)
          next
        end

        v_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_key, limit)
        break if v_start >= limit
        val_end = end_of_value(source, v_start, limit)

        if key == ":handler"
          attach_handler_value(endpoint, source, v_start, val_end, path, function_callees, line_index)
          attached = true
        end
        i = val_end
      end
      attached
    end

    private def attach_handler_value(endpoint : Endpoint,
                                     source : String,
                                     value_start : Int32,
                                     value_end : Int32,
                                     path : String,
                                     function_callees : Hash(String, Array(Noir::ClojureCalleeExtractor::Entry)),
                                     line_index : Noir::ClojureScanner::LineIndex)
      token, _ = Noir::ClojureScanner.read_form_token(source, value_start, value_end, commas: false)
      return if token.empty?

      if token.starts_with?('(')
        body = source.byte_slice(value_start, value_end - value_start)
        line = Noir::ClojureScanner.line_number_for(source, value_start, line_index: line_index)
        Noir::ClojureCalleeExtractor.attach_to(endpoint, Noir::ClojureCalleeExtractor.callees_for_body(body, path, line))
      elsif handler_name = Noir::ClojureScanner.normalized_handler_symbol(token)
        if callees = function_callees[handler_name]?
          Noir::ClojureCalleeExtractor.attach_to(endpoint, callees)
        else
          endpoint.push_callee(Callee.new(handler_name, path: path, line: Noir::ClojureScanner.line_number_for(source, value_start, line_index: line_index)))
        end
      end
    end

    private def extract_params_from_method_map(source : String, start : Int32, limit : Int32,
                                               endpoint : Endpoint, route_path : String)
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        key, after_key = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
        if key.empty?
          i = end_of_value(source, i, limit)
          next
        end

        v_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_key, limit)
        break if v_start >= limit
        val_end = end_of_value(source, v_start, limit)

        if key == ":parameters" && v_start < val_end && source.byte_at(v_start).unsafe_chr == '{'
          map_end = Noir::ClojureScanner.find_matching_delimiter(source, v_start, '{', '}', val_end)
          if map_end > v_start
            extract_param_groups(source, v_start + 1, map_end, endpoint, route_path)
          end
        elsif key == ":request" && v_start < val_end && source.byte_at(v_start).unsafe_chr == '{'
          map_end = Noir::ClojureScanner.find_matching_delimiter(source, v_start, '{', '}', val_end)
          if map_end > v_start
            extract_request_params(source, v_start + 1, map_end, endpoint)
          end
        end

        i = val_end
      end
    end

    private def extract_param_groups(source : String, start : Int32, limit : Int32,
                                     endpoint : Endpoint, route_path : String)
      path_param_set = Noir::ClojureScanner.extract_path_param_names(route_path).to_set
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        key, after_key = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
        if key.empty?
          i = end_of_value(source, i, limit)
          next
        end

        v_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_key, limit)
        break if v_start >= limit
        val_end = end_of_value(source, v_start, limit)

        if ptype = PARAM_GROUPS[key]?
          add_group_params(source, v_start, val_end, endpoint, ptype, path_param_set)
        end

        i = val_end
      end
    end

    private def add_group_params(source : String, v_start : Int32, v_end : Int32,
                                 endpoint : Endpoint, ptype : String, path_param_set : Set(String))
      names_from_schema(source, v_start, v_end).each do |name|
        next if name.empty?
        next if ptype == "path" && path_param_set.includes?(name)
        endpoint.push_param(Param.new(name, "", ptype))
      end
    end

    # A parameter schema is a map literal, a malli `[:map …]` vector, or a
    # spec `(s/keys :req-un […])` list. Anything else names no params.
    private def names_from_schema(source : String, v_start : Int32, v_end : Int32) : Array(String)
      return [] of String if v_start >= v_end

      case source.byte_at(v_start).unsafe_chr
      when '{'
        map_end = Noir::ClojureScanner.find_matching_delimiter(source, v_start, '{', '}', v_end)
        return [] of String unless map_end > v_start
        extract_map_keys(source, v_start + 1, map_end)
      when '['
        vec_end = Noir::ClojureScanner.find_matching_delimiter(source, v_start, '[', ']', v_end)
        return [] of String unless vec_end > v_start
        extract_malli_map_keys(source, v_start + 1, vec_end)
      when '('
        list_end = Noir::ClojureScanner.find_matching_delimiter(source, v_start, '(', ')', v_end)
        return [] of String unless list_end > v_start
        extract_spec_keys(source, v_start, list_end)
      else
        [] of String
      end
    end

    # `(s/keys :req-un [::x ::y] :opt-un [::z])`. The `::` is the current
    # namespace; `:req-un` / `:opt-un` publish the unqualified name.
    private def extract_spec_keys(source : String, start : Int32, limit : Int32) : Array(String)
      i = Noir::ClojureScanner.skip_ws_and_comments(source, start + 1, limit)
      return [] of String if i >= limit
      head, after_head = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
      return [] of String unless head == "keys" || head.ends_with?("/keys")

      names = [] of String
      j = after_head
      while j < limit
        j = Noir::ClojureScanner.skip_ws_and_comments(source, j, limit)
        break if j >= limit
        key, after_key = Noir::ClojureScanner.read_symbol(source, j, limit, commas: false)
        if key.empty?
          j = end_of_value(source, j, limit)
          next
        end

        v_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_key, limit)
        break if v_start >= limit
        val_end = end_of_value(source, v_start, limit)
        if SPEC_UNQUALIFIED_KEYS.includes?(key) && v_start < val_end && source.byte_at(v_start).unsafe_chr == '['
          vec_end = Noir::ClojureScanner.find_matching_delimiter(source, v_start, '[', ']', val_end)
          if vec_end > v_start
            names.concat(keyword_names_in(source, v_start + 1, vec_end))
          end
        end
        j = val_end
      end
      names
    end

    private def keyword_names_in(source : String, start : Int32, limit : Int32) : Array(String)
      names = [] of String
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        if source.byte_at(i).unsafe_chr == ':'
          sym, after = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
          name = sym.lstrip(':')
          if slash = name.rindex('/')
            name = name[(slash + 1)..]
          end
          names << name unless name.empty?
          i = after
        else
          i = end_of_value(source, i, limit)
        end
      end
      names
    end

    # `:request {:content {"application/json" {:schema …}}}`. JSON media
    # types contribute body params; other content types are left alone.
    private def extract_request_params(source : String, start : Int32, limit : Int32, endpoint : Endpoint)
      content = find_value_range(source, start, limit, ":content")
      return unless content
      v_start, v_end = content
      return unless v_start < v_end && source.byte_at(v_start).unsafe_chr == '{'
      map_end = Noir::ClojureScanner.find_matching_delimiter(source, v_start, '{', '}', v_end)
      return unless map_end > v_start
      extract_content_schemas(source, v_start + 1, map_end, endpoint)
    end

    private def extract_content_schemas(source : String, start : Int32, limit : Int32, endpoint : Endpoint)
      i = start
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit
        unless source.byte_at(i).unsafe_chr == '"'
          key_end = end_of_value(source, i, limit)
          v_start = Noir::ClojureScanner.skip_ws_and_comments(source, key_end, limit)
          break if v_start >= limit
          i = end_of_value(source, v_start, limit)
          next
        end

        literal_end = Noir::ClojureScanner.skip_string(source, i, limit)
        media = Noir::ClojureScanner.decode_string_literal(source.byte_slice(i, literal_end - i + 1))
        v_start = Noir::ClojureScanner.skip_ws_and_comments(source, literal_end + 1, limit)
        break if v_start >= limit
        val_end = end_of_value(source, v_start, limit)
        add_schema_body(source, v_start, val_end, endpoint) if json_media?(media)
        i = val_end
      end
    end

    private def json_media?(media : String) : Bool
      type = media.split(';').first?.try(&.strip.downcase) || ""
      type == "application/json" || type.ends_with?("+json")
    end

    private def add_schema_body(source : String, v_start : Int32, v_end : Int32, endpoint : Endpoint)
      return unless v_start < v_end && source.byte_at(v_start).unsafe_chr == '{'
      map_end = Noir::ClojureScanner.find_matching_delimiter(source, v_start, '{', '}', v_end)
      return unless map_end > v_start
      schema = find_value_range(source, v_start + 1, map_end, ":schema")
      return unless schema
      names_from_schema(source, schema[0], schema[1]).each do |name|
        next if name.empty?
        endpoint.push_param(Param.new(name, "", "json"))
      end
    end

    # Extract the entry keys of a malli map schema vector
    # `[:map [:x int?] [:y {:optional true} int?]]`. Only a `:map` head names
    # request params; other malli schemas (`[:maybe …]`, `[:vector …]`) are
    # positional and carry none. Each entry is a vector whose first keyword is
    # the key name; an optional properties map after `:map` is skipped.
    private def extract_malli_map_keys(source : String, start : Int32, limit : Int32) : Array(String)
      i = Noir::ClojureScanner.skip_ws_and_comments(source, start, limit)
      head, after_head = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
      return [] of String unless head == ":map"

      keys = [] of String
      j = after_head
      while j < limit
        j = Noir::ClojureScanner.skip_ws_and_comments(source, j, limit)
        break if j >= limit
        if source.byte_at(j).unsafe_chr == '['
          entry_end = Noir::ClojureScanner.find_matching_delimiter(source, j, '[', ']', limit)
          break if entry_end <= j
          if name = first_keyword_in(source, j + 1, entry_end)
            keys << name
          end
          j = entry_end + 1
        else
          j = end_of_value(source, j, limit)
        end
      end
      keys
    end

    # Extract first-level keyword keys (`:foo`, `:ns/foo`) from a map
    # literal at `[start, limit)`. Values are skipped — only the bind
    # name (segment after the last `/`) is recorded.
    private def extract_map_keys(source : String, start : Int32, limit : Int32) : Array(String)
      keys = [] of String
      i = start
      expect_key = true
      while i < limit
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, limit)
        break if i >= limit

        if expect_key
          c = source.byte_at(i).unsafe_chr
          if c == ':'
            sym, after = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
            name = sym.lstrip(':')
            if slash_idx = name.rindex('/')
              name = name[(slash_idx + 1)..]
            end
            keys << name unless name.empty?
            i = after
          else
            # A non-keyword key may still name a param when it's a schema /
            # malli wrapper — `(s/optional-key :page)`, `[:page {:optional
            # true}]`. Pull the first keyword inside the key form as the name.
            key_end = end_of_value(source, i, limit)
            if name = first_keyword_in(source, i, key_end)
              keys << name
            end
            i = Noir::ClojureScanner.skip_ws_and_comments(source, key_end, limit)
            break if i >= limit
            i = end_of_value(source, i, limit)
            next
          end
          expect_key = false
        else
          i = end_of_value(source, i, limit)
          expect_key = true
        end
      end
      keys
    end

    # Return the bind name of the first keyword inside a key form. Schema
    # wraps optional/required keys (`(s/optional-key :page)`) and malli spells
    # them as vectors (`[:page {:optional true}]`); in both the parameter name
    # is the first keyword. Namespace-qualified keywords drop the namespace.
    private def first_keyword_in(source : String, start : Int32, limit : Int32) : String?
      i = start
      while i < limit
        if source.byte_at(i).unsafe_chr == ':'
          sym, _ = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
          name = sym.lstrip(':')
          if slash_idx = name.rindex('/')
            name = name[(slash_idx + 1)..]
          end
          return name unless name.empty?
        end
        i += 1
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
      when '\'', '`'
        end_of_value(source, i + 1, limit)
      when '#'
        # Reader macros: `#{set}`, `#"regex"`, `#_form`, `#(fn ...)`.
        nxt = i + 1 < limit ? source.byte_at(i + 1).unsafe_chr : '\0'
        case nxt
        when '{', '('
          inner_open = nxt
          inner_close = nxt == '{' ? '}' : ')'
          e = Noir::ClojureScanner.find_matching_delimiter(source, i + 1, inner_open, inner_close, limit)
          e > i + 1 ? e + 1 : limit
        when '"'
          e = Noir::ClojureScanner.skip_string(source, i + 1, limit)
          e >= i + 1 ? e + 1 : limit
        else
          _, after = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
          after
        end
      else
        _, after = Noir::ClojureScanner.read_symbol(source, i, limit, commas: false)
        after > i ? after : i + 1
      end
    end
  end
end
