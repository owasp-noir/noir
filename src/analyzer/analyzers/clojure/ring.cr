require "../../../models/analyzer"
require "../../../utils/utils"
require "../../../miniparsers/clojure_scanner"

module Analyzer::Clojure
  # Generic Ring handler analyzer — extracts endpoints from Clojure code that
  # dispatches directly on `(:uri request)` / `(:request-method request)` via
  # `case`, `condp`, or `cond`, without going through Compojure's routing macros.
  class Ring < Analyzer
    analyzer_for "clojure_ring"

    METHOD_KEYWORDS = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "delete"  => "DELETE",
      "patch"   => "PATCH",
      "head"    => "HEAD",
      "options" => "OPTIONS",
      "any"     => "ANY",
    }

    # Whole-file detection gates, evaluated once per candidate file.
    # `String#matches?` (PCRE2 JIT) replaces the naive `String#includes?`
    # char scans with a single pass; `Regex.union` auto-escapes each literal,
    # so each is provably equivalent to the OR-of-substrings it replaces.
    RING_EXCLUDE_RE = Regex.union("compojure.core", "defroutes")
    RING_SIGNAL_RE  = Regex.union(":request-method", ":uri")

    def analyze
      get_files_by_extensions(Noir::ClojureScanner::CLOJURE_EXTENSIONS).each do |path|
        next if Noir::ClojureScanner.test_path?(base_relative_path(path))

        content = read_file_content(path)
        next unless ring_source?(content)

        seen = Set(String).new
        line_index = Noir::ClojureScanner::LineIndex.new(content)
        walk_forms(content, 0, content.bytesize, path, seen, line_index, nil)
      end

      Fiber.yield
      @result
    end

    private def ring_source?(content : String) : Bool
      # Compojure files are handled by the Compojure analyzer; skipping them
      # avoids double extraction when both analyzers run on the same project.
      code = Noir::ClojureScanner.mask_code(content)
      return false if code.matches?(RING_EXCLUDE_RE)
      code.matches?(RING_SIGNAL_RE)
    end

    # `case`/`condp` clauses use literal vector keys like `[:get "/users"]`.
    private def vector_dispatch(source : String, start_index : Int32, end_index : Int32) : Tuple(String, String)?
      method_start = Noir::ClojureScanner.skip_ws_and_comments(source, start_index + 1, end_index)
      method_token, after_method = Noir::ClojureScanner.read_symbol(source, method_start, end_index)
      return unless method_token.starts_with?(':')

      method = METHOD_KEYWORDS[method_token[1..].downcase]?
      return unless method

      route_start = Noir::ClojureScanner.skip_ws_and_comments(source, after_method, end_index)
      return if route_start >= end_index || source.byte_at(route_start).unsafe_chr != '"'

      route_end = Noir::ClojureScanner.skip_string(source, route_start, end_index)
      return if source.byte_at(route_end).unsafe_chr != '"'

      trailing = Noir::ClojureScanner.skip_ws_and_comments(source, route_end + 1, end_index)
      return unless trailing == end_index

      route = Noir::ClojureScanner.decode_string_literal(source.byte_slice(route_start, route_end - route_start + 1))
      {method, route}
    end

    # Walks Clojure forms looking for `(= "/path" (:uri ...))` comparisons.
    # When inside an `(and ...)` form, captures the sibling
    # `(= :method (:request-method ...))` so each branch carries its own
    # method instead of bleeding across `cond` clauses.
    private def walk_forms(source : String, start_index : Int32, end_index : Int32,
                           path : String, seen : Set(String), line_index : Noir::ClojureScanner::LineIndex, and_method : String?)
      i = start_index
      while i < end_index
        case source.byte_at(i).unsafe_chr
        when ';'
          i = Noir::ClojureScanner.skip_comment(source, i, end_index)
        when '"'
          i = Noir::ClojureScanner.skip_string(source, i, end_index) + 1
        when '\\'
          i = Noir::ClojureScanner.skip_char_literal(source, i, end_index) + 1
        when '\'', '`'
          i = Noir::ClojureScanner.end_of_form(source, i, end_index)
        when '#'
          i = Noir::ClojureScanner.skip_hash(source, i, end_index)
        when '('
          form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '(', ')', end_index)
          break if form_end <= i

          symbol_start = Noir::ClojureScanner.skip_ws_and_comments(source, i + 1, form_end, commas: false)
          symbol, after_symbol = Noir::ClojureScanner.read_symbol(source, symbol_start, form_end, commas: false)

          base = Noir::ClojureScanner.base_symbol(symbol)

          case base
          when "comment", "quote"
            unless Noir::ClojureScanner.comment_form?(symbol) || Noir::ClojureScanner.quote_form?(symbol)
              walk_forms(source, after_symbol, form_end, path, seen, line_index, and_method)
            end
          when "and"
            inner_method = scan_method_in(source, after_symbol, form_end)
            walk_forms(source, after_symbol, form_end, path, seen, line_index, inner_method)
          when "="
            if route = uri_equality_route(source, after_symbol, form_end)
              method = and_method || "GET"
              emit_endpoint(source, path, i, method, route, seen, line_index)
            else
              walk_forms(source, after_symbol, form_end, path, seen, line_index, and_method)
            end
          when "case", "condp"
            extract_uri_case_dispatch(source, base, after_symbol, form_end, path, seen, line_index)
            walk_forms(source, after_symbol, form_end, path, seen, line_index, and_method)
          else
            walk_forms(source, after_symbol, form_end, path, seen, line_index, and_method)
          end

          i = form_end + 1
        when '['
          form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', end_index)
          if form_end > i
            if dispatch = vector_dispatch(source, i, form_end)
              method, route = dispatch
              emit_endpoint(source, path, i, method, route, seen, line_index)
              i = form_end + 1
            else
              i += 1
            end
          else
            i += 1
          end
        else
          i += 1
        end
      end
    end

    # `(case (:uri request) "/a" h1 "/b" h2 default)` and
    # `(condp = (:uri request) "/a" h1 "/b" h2 default)` dispatch directly on
    # the request URI with bare string keys. Only fires when the dispatch value
    # is a `(:uri ...)` accessor (and, for condp, the predicate is `=`), so a
    # `case` on any other value never produces phantom routes. Each clause key
    # in *key position* that is a `/`-rooted string literal — or a list of them
    # `("/a" "/b")` for fall-through — becomes a GET endpoint.
    private def extract_uri_case_dispatch(source : String, base : String, start : Int32, limit : Int32,
                                          path : String, seen : Set(String), line_index : Noir::ClojureScanner::LineIndex)
      i = Noir::ClojureScanner.skip_ws_and_comments(source, start, limit, commas: false)

      if base == "condp"
        pred, after_pred = read_form_token(source, i, limit)
        return unless pred == "="
        i = after_pred
      end

      dispatch, after_dispatch = read_form_token(source, i, limit)
      return unless uri_accessor?(dispatch)

      emit_string_clause_keys(source, after_dispatch, limit, path, seen, line_index)
    end

    # Walk `key value key value … [default]` clauses, emitting an endpoint for
    # every key-position `/`-rooted string. Values (handler forms) are skipped
    # so a handler that happens to return a `/`-string is never a route.
    private def emit_string_clause_keys(source : String, start : Int32, limit : Int32,
                                        path : String, seen : Set(String), line_index : Noir::ClojureScanner::LineIndex)
      i = Noir::ClojureScanner.skip_ws_and_comments(source, start, limit, commas: false)
      is_key = true
      while i < limit
        token, after = read_form_token(source, i, limit)
        break if token.empty?

        if is_key
          if token.starts_with?('"')
            route = Noir::ClojureScanner.decode_string_literal(token)
            emit_endpoint(source, path, i, "GET", route, seen, line_index) if route.starts_with?('/')
          elsif token.starts_with?('(')
            # Fall-through list of keys: `("/a" "/b")` — each string is a route.
            emit_list_string_keys(source, i + 1, Noir::ClojureScanner.find_matching_delimiter(source, i, '(', ')', limit), path, seen, line_index)
          end
        end

        is_key = !is_key
        i = after
      end
    end

    private def emit_list_string_keys(source : String, start : Int32, limit : Int32, path : String, seen : Set(String), line_index : Noir::ClojureScanner::LineIndex)
      i = Noir::ClojureScanner.skip_ws_and_comments(source, start, limit, commas: false)
      while i < limit
        token, after = read_form_token(source, i, limit)
        break if token.empty?
        if token.starts_with?('"')
          route = Noir::ClojureScanner.decode_string_literal(token)
          emit_endpoint(source, path, i, "GET", route, seen, line_index) if route.starts_with?('/')
        end
        i = after
      end
    end

    # Within an `(= ...)` form, detect a comparison between a literal URI
    # string and a `(:uri ...)` request-map accessor (either order).
    private def uri_equality_route(source : String, start_index : Int32, end_index : Int32) : String?
      tokens = read_two_tokens(source, start_index, end_index)
      return unless tokens

      first, second = tokens
      if first.starts_with?('"') && uri_accessor?(second)
        Noir::ClojureScanner.decode_string_literal(first)
      elsif uri_accessor?(first) && second.starts_with?('"')
        Noir::ClojureScanner.decode_string_literal(second)
      end
    end

    # Within an `(and ...)` body, locate a sibling
    # `(= :method (:request-method ...))` comparison to attach as the branch
    # method. Only direct children of the `and` are inspected so nested
    # forms don't poison the lookup.
    private def scan_method_in(source : String, start_index : Int32, end_index : Int32) : String?
      i = Noir::ClojureScanner.skip_ws_and_comments(source, start_index, end_index, commas: false)
      while i < end_index
        case source.byte_at(i).unsafe_chr
        when ';'
          i = Noir::ClojureScanner.skip_comment(source, i, end_index)
        when '"'
          i = Noir::ClojureScanner.skip_string(source, i, end_index) + 1
        when '('
          form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '(', ')', end_index)
          break if form_end <= i

          sym_start = Noir::ClojureScanner.skip_ws_and_comments(source, i + 1, form_end, commas: false)
          symbol, after_symbol = Noir::ClojureScanner.read_symbol(source, sym_start, form_end, commas: false)
          if Noir::ClojureScanner.base_symbol(symbol) == "="
            if method = method_equality(source, after_symbol, form_end)
              return method
            end
          end

          i = form_end + 1
        else
          i += 1
        end
        i = Noir::ClojureScanner.skip_ws_and_comments(source, i, end_index, commas: false)
      end
      nil
    end

    private def method_equality(source : String, start_index : Int32, end_index : Int32) : String?
      tokens = read_two_tokens(source, start_index, end_index)
      return unless tokens

      first, second = tokens
      if (kw = method_keyword(first)) && request_method_accessor?(second)
        METHOD_KEYWORDS[kw]?
      elsif request_method_accessor?(first) && (kw = method_keyword(second))
        METHOD_KEYWORDS[kw]?
      end
    end

    private def method_keyword(token : String) : String?
      return unless token.starts_with?(':')
      lower = token[1..].downcase
      METHOD_KEYWORDS.has_key?(lower) ? lower : nil
    end

    private def uri_accessor?(token : String) : Bool
      token == "(:uri" || token.starts_with?("(:uri ") || token.starts_with?("(:uri\t") || token.starts_with?("(:uri\n")
    end

    private def request_method_accessor?(token : String) : Bool
      token == "(:request-method" || token.starts_with?("(:request-method ") || token.starts_with?("(:request-method\t") || token.starts_with?("(:request-method\n")
    end

    private def read_two_tokens(source : String, start_index : Int32, end_index : Int32) : Tuple(String, String)?
      first, after_first = read_form_token(source, start_index, end_index)
      return if first.empty?
      second, _ = read_form_token(source, after_first, end_index)
      return if second.empty?
      {first, second}
    end

    # Reads the next form-shaped token: a `(...)` form, a `"..."` string,
    # or a bare symbol/keyword. Returns the raw substring plus the index
    # immediately after it (whitespace skipped).
    private def read_form_token(source : String, start_index : Int32, end_index : Int32) : Tuple(String, Int32)
      i = Noir::ClojureScanner.skip_ws_and_comments(source, start_index, end_index, commas: false)
      return {"", i} if i >= end_index

      char = source.byte_at(i).unsafe_chr
      case char
      when '('
        form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '(', ')', end_index)
        if form_end > i
          token = source.byte_slice(i, form_end - i + 1)
          {token, Noir::ClojureScanner.skip_ws_and_comments(source, form_end + 1, end_index, commas: false)}
        else
          {"", i}
        end
      when '['
        form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '[', ']', end_index)
        if form_end > i
          token = source.byte_slice(i, form_end - i + 1)
          {token, Noir::ClojureScanner.skip_ws_and_comments(source, form_end + 1, end_index, commas: false)}
        else
          {"", i}
        end
      when '{'
        form_end = Noir::ClojureScanner.find_matching_delimiter(source, i, '{', '}', end_index)
        if form_end > i
          token = source.byte_slice(i, form_end - i + 1)
          {token, Noir::ClojureScanner.skip_ws_and_comments(source, form_end + 1, end_index, commas: false)}
        else
          {"", i}
        end
      when '"'
        str_end = Noir::ClojureScanner.skip_string(source, i, end_index)
        token = source.byte_slice(i, str_end - i + 1)
        {token, Noir::ClojureScanner.skip_ws_and_comments(source, str_end + 1, end_index, commas: false)}
      else
        sym, after = Noir::ClojureScanner.read_symbol(source, i, end_index, commas: false)
        {sym, Noir::ClojureScanner.skip_ws_and_comments(source, after, end_index, commas: false)}
      end
    end

    private def emit_endpoint(content : String, path : String, offset : Int32, method : String, route : String,
                              seen : Set(String), line_index : Noir::ClojureScanner::LineIndex)
      return unless route.starts_with?('/')
      key = "#{method} #{route}"
      return if seen.includes?(key)
      seen << key

      line = Noir::ClojureScanner.line_number_for(content, offset, line_index: line_index)
      endpoint = Endpoint.new(route, method, Details.new(PathInfo.new(path, line)))

      Noir::ClojureScanner.extract_path_param_names(route).each do |name|
        endpoint.push_param(Param.new(name, "", "path"))
      end

      @result << endpoint
    end
  end
end
