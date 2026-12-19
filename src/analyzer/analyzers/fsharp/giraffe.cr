require "../../../models/analyzer"
require "../../../miniparsers/fsharp_callee_extractor"

module Analyzer::Fsharp
  # Giraffe is a functional web framework on top of ASP.NET Core. Routes
  # are HttpHandler values composed via the `>=>` Kleisli operator and
  # collected with `choose [...]`. Common combinators surfaced here:
  #
  #   * `route "/path"`             — exact path match
  #   * `routeCi "/path"`           — case-insensitive variant
  #   * `routex "regex"`            — regex variant (path is reported verbatim)
  #   * `routef "/users/%i/%s"`     — typed parameters
  #   * `subRoute "/prefix" handler` and friends — mount nested routes
  #
  # HTTP method filters (`GET`, `POST`, etc.) appearing on the same
  # textual line as a route are honored; lines without an explicit
  # method default to a fallback set.
  class Giraffe < Analyzer
    analyzer_for "fs_giraffe"

    FALLBACK_METHODS = ["GET", "POST", "PUT", "DELETE", "PATCH"]

    METHOD_FILTER_RE = /\b(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\s*>=>/
    ROOT_MODULE_RE   = /^\s*module\s+([A-Za-z_][A-Za-z0-9_'.]*)\s*\z/
    NESTED_MODULE_RE = /^\s*module\s+[A-Za-z_][A-Za-z0-9_'.]*\s*=/

    # Keep the shared route-handler stop matcher precompiled; it is probed
    # for every source line while finding handler bodies.
    ROUTE_COMBINATOR      = /(?:route(?:Bind|Ci[fx]?|xp?|f)?|subRoute(?:Ci|f)?)\b/
    ROUTE_HANDLER_STOP_RE = /\A(?:(?:GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\b.*\b#{ROUTE_COMBINATOR}|#{ROUTE_COMBINATOR})/
    # Combinator matchers for the main scan loop below. `\G` (rather than
    # `\A`) anchors each match to the exact byte offset passed to
    # `Regex#match_at_byte_index`, mirroring what `\A` did against a
    # freshly sliced `cleaned[i..]` remainder -- but without the slice.
    SUB_ROUTE_RE             = /\G(subRoute(?:Ci|f)?)\s+@?"((?:\\.|[^"\\]|"")+)"\s*([\(\[])/
    SUB_ROUTE_CHAIN_RE       = /\G(subRoute(?:Ci|f)?)\s+@?"((?:\\.|[^"\\]|"")+)"\s*>=>\s*choose\s*\[/
    SUB_ROUTE_CONST_RE       = /\G(subRoute(?:Ci|f)?)\s+([A-Za-z_][A-Za-z0-9_']*(?:\.[A-Za-z_][A-Za-z0-9_']*)*)\s*([\(\[])/
    SUB_ROUTE_CONST_CHAIN_RE = /\G(subRoute(?:Ci|f)?)\s+([A-Za-z_][A-Za-z0-9_']*(?:\.[A-Za-z_][A-Za-z0-9_']*)*)\s*>=>\s*choose\s*\[/
    # `GET_HEAD` is Giraffe's own Endpoint-Routing combinator for
    # `[ GET; HEAD ]`; it must come first in the alternation so `GET` cannot
    # claim its prefix. `VERB_METHODS` maps a matched token to the verbs it
    # actually applies.
    VERB_CHOOSE_RE = /\G(GET_HEAD|GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\s*>=>\s*choose\s*\[/
    VERB_LIST_RE   = /\G(GET_HEAD|GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\s*\[/
    ROUTE_BIND_RE  = /\GrouteBind(?:\s*<[^>\n]*>)?\s+@?"((?:\\.|[^"\\]|"")+)"/
    ROUTEF_RE      = /\G(?:routef|routeCif)\s+@?"((?:\\.|[^"\\]|"")+)"/
    ROUTE_RE       = /\G(?:routeCix|routexp|routeCi|routex|route)\s+@?"((?:\\.|[^"\\]|"")+)"/
    ROUTE_CONST_RE = /\G(?:routeCix|routexp|routeCi|routex|route)\s+([A-Za-z_][A-Za-z0-9_']*(?:\.[A-Za-z_][A-Za-z0-9_']*)*)/

    # PCRE2 (Crystal's regex backend) re-validates UTF-8 encoding of the
    # subject on every `match_at_byte_index` call by default -- an
    # O(remaining-length) pass, since our scan loop calls it at every
    # character position that O(n²) rather than O(n). `content` (and
    # `cleaned`, built from it) is always sourced through
    # `Analyzer#read_file_content`, which reads with `invalid: :skip`, so
    # both are guaranteed structurally valid UTF-8 already -- the same
    # invariant `String#scan` in the standard library relies on when it
    # sets this same option after its first match. Confirmed empirically:
    # a 4x-larger synthetic file went from ~16.7s to ~0.014s once this was
    # applied to the combinator matchers below (~1000x).
    NO_UTF_CHECK = Regex::MatchOptions::NO_UTF_CHECK

    # Verbs a matched Endpoint-Routing verb token dispatches on. Only tokens
    # that mean more than themselves need an entry.
    VERB_METHODS = {"GET_HEAD" => ["GET", "HEAD"]}

    # Mapping of routef format specifiers to noir path-param types.
    ROUTEF_PARAM_TYPES = {
      'i' => "int",
      'd' => "int64",
      'b' => "bool",
      'c' => "char",
      's' => "string",
      'f' => "float",
      'O' => "guid",
      'u' => "uint64",
    }

    TEST_SOURCES = Noir::FileRole::Convention.new(:test, path: Regex.union("/tests/", "/test/"), name: /Tests?\.fs\z/)

    alias SourceFile = NamedTuple(path: String, content: String, cleaned: String, constants: Hash(String, String))

    def analyze
      include_callee = callees_needed?
      source_files = [] of SourceFile
      shared_constants = {} of String => String
      ambiguous_constants = Set(String).new

      # Index project constants before route extraction so a route in one
      # source file can refer to a path declared in another. Keep only
      # unambiguous bare names in the shared table; each file's own bindings
      # remain available to process_file and take precedence there.
      all_files.each do |path|
        source_path = path.downcase
        next unless source_path.ends_with?(".fs") || source_path.ends_with?(".fsx")
        # Skip .NET test conventions: `/tests/` and `/test/`
        # parent dirs, and `*Tests.fs` filenames. Giraffe's own
        # `tests/Giraffe.Tests/*.fs` accounts for ~218 phantom
        # endpoints — full `webApp` HttpHandler trees built only
        # to exercise the routing combinators.
        next if file_role(path, TEST_SOURCES).test?

        content = read_file_content(path)
        cleaned = strip_fsharp_comments(content)
        constants, public_constants = collect_string_constants(cleaned)
        public_constants.each do |name, value|
          if existing = shared_constants[name]?
            if existing != value
              shared_constants.delete(name)
              ambiguous_constants << name
            end
          elsif !ambiguous_constants.includes?(name)
            shared_constants[name] = value
          end
        end
        source_files << {
          path:      path,
          content:   content,
          cleaned:   cleaned,
          constants: constants,
        }
      end

      source_files.each do |source|
        process_file(source[:path], source[:content], source[:cleaned], include_callee,
          source[:constants], shared_constants)
      end

      @result
    end

    alias SubRouteScope = NamedTuple(prefix: String, end_pos: Int32, params: Array(Param), methods: Array(String)?)

    private def process_file(path : String, content : String, cleaned : String, include_callee : Bool,
                             string_constants : Hash(String, String), shared_constants : Hash(String, String))
      # Address `cleaned` through an `Array(Char)`: integer `String#[](Int)` is
      # O(n) on non-ASCII source (one em-dash defeats single-byte optimization),
      # so the per-character work below — and the literal skip — would be O(n²).
      cleaned_chars = cleaned.chars
      method_text = mask_fsharp_strings(cleaned_chars)
      # Byte offset of every char position (plus one past the end), computed
      # once in O(n). Lets the loop below hand `Regex#match_at_byte_index` a
      # ready byte offset for the *current* position instead of re-slicing
      # `cleaned[i..]` on every iteration — that slice copies O(remaining
      # length) bytes each time, so the O(n) scan becomes O(n²) regardless of
      # ASCII content (confirmed: 4x source size measured ~16x scan time).
      byte_offsets = char_byte_offsets(cleaned_chars)
      # Newline positions in `content`, computed once in O(n) so
      # `line_for_offset` below can binary-search instead of re-walking
      # from the start of the file for every emitted route (see its
      # doc comment for the O(n²) this replaces).
      newline_offsets = collect_newline_offsets(content)
      scope_stack = [] of SubRouteScope
      i = 0
      while i < cleaned.size
        # Drop sub-route scopes whose closing paren has already passed.
        while !scope_stack.empty? && scope_stack.last[:end_pos] <= i
          scope_stack.pop
        end

        # A double quote inside a character literal (for example `'"'`) is
        # not the start of a string. Skip the whole char token so it cannot
        # hide route combinators that follow it.
        if cleaned_chars[i] == '\''
          if char_end = fsharp_char_literal_close(cleaned_chars, i)
            i = char_end + 1
            next
          end
        end

        # No route combinator begins with a quote, so a string literal reached
        # here is not part of one. Jump past it in a single step — walking it
        # character by character (each re-slicing `cleaned[i..]`) is O(n²) and
        # hangs the scan on a multi-kilobyte literal.
        if cleaned_chars[i] == '"'
          i = skip_string_literal(cleaned_chars, i)
          next
        end

        byte_i = byte_offsets[i]
        first_char = cleaned_chars[i]

        # subRoute / subRouteCi / subRoutef "/prefix" (handler)
        # or the Giraffe 6+ Endpoint Routing form: `subRoute "/prefix" [ ... ]`.
        sub_chain_match = if first_char == 's'
                            SUB_ROUTE_CHAIN_RE.match_at_byte_index(cleaned, byte_i, options: NO_UTF_CHECK)
                          end
        if sub_chain_match && token_boundary?(cleaned, i)
          match_end = sub_chain_match.end(0)
          if match_end && push_subroute_scope(scope_stack, cleaned_chars, sub_chain_match[1], sub_chain_match[2], "[", match_end)
            i = match_end
            next
          end
        end

        sub_match = if first_char == 's'
                      SUB_ROUTE_RE.match_at_byte_index(cleaned, byte_i, options: NO_UTF_CHECK)
                    end
        if sub_match && token_boundary?(cleaned, i)
          combinator = sub_match[1]
          raw_prefix = sub_match[2]
          opener = sub_match[3]
          match_end = sub_match.end(0)
          if match_end && push_subroute_scope(scope_stack, cleaned_chars, combinator, raw_prefix, opener, match_end)
            i = match_end
            next
          end
        end

        sub_const_chain_match = if first_char == 's'
                                  SUB_ROUTE_CONST_CHAIN_RE.match_at_byte_index(cleaned, byte_i, options: NO_UTF_CHECK)
                                end
        if sub_const_chain_match && token_boundary?(cleaned, i)
          ident = sub_const_chain_match[2]
          match_end = sub_const_chain_match.end(0)
          prefix = resolve_string_constant(ident, string_constants, shared_constants)
          if match_end && prefix
            if push_subroute_scope(scope_stack, cleaned_chars, sub_const_chain_match[1], prefix, "[", match_end)
              i = match_end
              next
            end
          elsif match_end
            close_pos = find_matching_bracket(cleaned_chars, match_end - 1)
            if close_pos
              i = close_pos + 1
              next
            end
          end
        end

        # A path constant may also supply a mounted route prefix. If it
        # cannot be resolved statically, skip that handler scope so child
        # routes are not reported with a misleading relative path.
        sub_const_match = if first_char == 's'
                            SUB_ROUTE_CONST_RE.match_at_byte_index(cleaned, byte_i, options: NO_UTF_CHECK)
                          end
        if sub_const_match && token_boundary?(cleaned, i)
          combinator = sub_const_match[1]
          ident = sub_const_match[2]
          opener = sub_const_match[3]
          match_end = sub_const_match.end(0)
          prefix = resolve_string_constant(ident, string_constants, shared_constants)
          if match_end && prefix
            if push_subroute_scope(scope_stack, cleaned_chars, combinator, prefix, opener, match_end)
              i = match_end
              next
            end
          elsif match_end
            open_abs = match_end - 1
            close_pos = opener == "(" ? find_matching_paren(cleaned_chars, open_abs) : find_matching_bracket(cleaned_chars, open_abs)
            if close_pos
              i = close_pos + 1
              next
            end
          end
        end

        # `VERB >=> choose [ ... ]` — an HTTP verb applied to an entire
        # `choose` block. This is the canonical Giraffe idiom (e.g.
        # `GET >=> choose [ route "/" ...; route "/ping" ... ]`), and
        # without it every nested route falls back to the full method
        # set. `\s` spans the line break in the common multi-line layout
        # where the verb sits on its own line above `choose [`.
        verb_start = case first_char
                     when 'G', 'P', 'U', 'D', 'H', 'O'
                       true
                     else
                       false
                     end
        verb_choose_match = if verb_start
                              VERB_CHOOSE_RE.match_at_byte_index(cleaned, byte_i, options: NO_UTF_CHECK)
                            end
        if verb_choose_match && verb_list_method_context?(cleaned, i)
          verb = verb_choose_match[1]
          match_end = verb_choose_match.end(0)
          if match_end
            open_bracket_abs = match_end - 1
            close_bracket = find_matching_bracket(cleaned_chars, open_bracket_abs)
            if close_bracket
              scope_stack << {
                prefix:  "",
                end_pos: close_bracket,
                params:  [] of Param,
                methods: VERB_METHODS[verb]? || [verb],
              }
              i = match_end
              next
            end
          end
        end

        # Giraffe Endpoint Routing: `GET [ route "/" h; route "/x" h ]`.
        # The verb token wraps a list of routes. When this form is used,
        # the embedded `route` lines do not carry the verb on their own
        # line, so we push a method-only scope until the matching `]`.
        verb_list_match = if verb_start
                            VERB_LIST_RE.match_at_byte_index(cleaned, byte_i, options: NO_UTF_CHECK)
                          end
        if verb_list_match && verb_list_method_context?(cleaned, i)
          verb = verb_list_match[1]
          match_end = verb_list_match.end(0)
          if match_end
            open_bracket_abs = match_end - 1
            close_bracket = find_matching_bracket(cleaned_chars, open_bracket_abs)
            if close_bracket
              scope_stack << {
                prefix:  "",
                end_pos: close_bracket,
                params:  [] of Param,
                methods: VERB_METHODS[verb]? || [verb],
              }
              i = match_end
              next
            end
          end
        end

        # routeBind<'T> "/p/{firstName}/{lastName}" — named parameters
        # bound to a record's properties. `{name}` placeholders become
        # `:name` path params. The pattern may also carry trailing regex
        # (e.g. `(/?)`), which is reported verbatim.
        bind_match = if first_char == 'r'
                       ROUTE_BIND_RE.match_at_byte_index(cleaned, byte_i, options: NO_UTF_CHECK)
                     end
        if bind_match && token_boundary?(cleaned, i)
          path_pattern = bind_match[1]
          match_end = bind_match.end(0)
          emit_route(path, content, cleaned, method_text, cleaned_chars, i, scope_stack, path_pattern, routef: false, include_callee: include_callee, bind: true, newline_offsets: newline_offsets)
          i = match_end || (i + 1)
          next
        end

        # routef / routeCif "/users/%i/%s" — typed format parameters
        # (routeCif is the case-insensitive variant of routef).
        routef_match = if first_char == 'r'
                         ROUTEF_RE.match_at_byte_index(cleaned, byte_i, options: NO_UTF_CHECK)
                       end
        if routef_match && token_boundary?(cleaned, i)
          path_pattern = routef_match[1]
          match_end = routef_match.end(0)
          emit_route(path, content, cleaned, method_text, cleaned_chars, i, scope_stack, path_pattern, routef: true, include_callee: include_callee, newline_offsets: newline_offsets)
          i = match_end || (i + 1)
          next
        end

        # route / routeCi "/path" exact match, plus the regex variants
        # routex / routeCix / routexp (path reported verbatim). The
        # `routeStartsWith*` prefix guards are intentionally excluded —
        # they filter without defining a complete endpoint.
        route_match = if first_char == 'r'
                        ROUTE_RE.match_at_byte_index(cleaned, byte_i, options: NO_UTF_CHECK)
                      end
        if route_match && token_boundary?(cleaned, i)
          path_pattern = route_match[1]
          match_end = route_match.end(0)
          emit_route(path, content, cleaned, method_text, cleaned_chars, i, scope_stack, path_pattern, routef: false, include_callee: include_callee, newline_offsets: newline_offsets)
          i = match_end || (i + 1)
          next
        end

        # route / routeCi / routex IDENT — the path is supplied via a
        # string constant rather than a literal, e.g. `route Urls.index`
        # where `let index = "/"`. Resolve it against file-level `let`
        # bindings; if the name is unknown, skip without emitting (no
        # phantom endpoint).
        route_const_match = if first_char == 'r'
                              ROUTE_CONST_RE.match_at_byte_index(cleaned, byte_i, options: NO_UTF_CHECK)
                            end
        if route_const_match && token_boundary?(cleaned, i)
          ident = route_const_match[1]
          match_end = route_const_match.end(0)
          resolved = resolve_string_constant(ident, string_constants, shared_constants)
          if resolved
            emit_route(path, content, cleaned, method_text, cleaned_chars, i, scope_stack, resolved, routef: false, include_callee: include_callee, newline_offsets: newline_offsets)
          end
          i = match_end || (i + 1)
          next
        end

        i += 1
      end
    end

    # Precomputes the byte offset of every character position in `chars`
    # (index `chars.size` maps to the total byte length). Computed once in
    # O(n) so the scan loop can look up `Regex#match_at_byte_index`'s start
    # position in O(1) instead of re-deriving it (or re-slicing the string)
    # on every iteration.
    private def char_byte_offsets(chars : Array(Char)) : Array(Int32)
      offsets = Array(Int32).new(chars.size + 1)
      acc = 0
      offsets << acc
      chars.each do |c|
        acc += c.bytesize
        offsets << acc
      end
      offsets
    end

    # Collects `let NAME = "VALUE"` string bindings so routes that
    # reference a path constant (`route Urls.index`) can be resolved.
    # Keyed by the bare binding name (last segment of any qualifier);
    # the first definition wins. Private bindings are returned only in
    # the file-local table. Only direct string literals are captured —
    # concatenations and computed paths are ignored.
    private def collect_string_constants(text : String) : Tuple(Hash(String, String), Hash(String, String))
      consts = {} of String => String
      public_consts = {} of String => String
      code_only = mask_fsharp_strings(text.chars)
      text.scan(/(?:\[\s*<[^>\n]+>\]\s*)?(\blet)\s+(?:\[\s*<[^>\n]+>\]\s*)?((?:(?:mutable|rec|inline|private|internal)\s+)*)([A-Za-z_][A-Za-z0-9_']*)\s*(?::[^=\n]+)?=\s*(@?)"((?:\\.|[^"\\]|"")*)"/) do |m|
        let_start = m.begin(1)
        next unless let_start && code_only[let_start]? == 'l'

        modifiers = m[2]
        name = m[3]
        value = m[5]
        value = value.gsub("\"\"", "\"") if m[4] == "@"
        consts[name] = value unless consts.has_key?(name)
        if !modifiers.includes?("private") && !public_consts.has_key?(name)
          public_consts[name] = value
        end
      end

      if module_name = source_module_name(code_only)
        consts.to_a.each do |name, value|
          consts["#{module_name}.#{name}"] = value
        end
        public_consts.to_a.each do |name, value|
          public_consts["#{module_name}.#{name}"] = value
        end
      end

      {consts, public_consts}
    end

    private def resolve_string_constant(ident : String, local : Hash(String, String),
                                        shared : Hash(String, String)) : String?
      if value = local[ident]?
        return value
      end
      if value = shared[ident]?
        return value
      end

      dot = ident.rindex('.')
      name = dot ? ident[(dot + 1)..] : ident
      local[name]? || shared[name]?
    end

    # A file-level module gives unambiguous names to its constants across
    # source files. Files with nested modules are left to the bare-name
    # fallback until their lexical module scopes can be resolved safely.
    private def source_module_name(text : String) : String?
      root_name = nil
      text.each_line do |line|
        return if NESTED_MODULE_RE.matches?(line)
        if match = ROOT_MODULE_RE.match(line)
          return if root_name
          root_name = match[1]
        end
      end
      root_name
    end

    # True when `offset` begins a fresh token, i.e. the preceding char is
    # not part of an identifier. Guards combinator matches so substrings
    # like the `route` inside `myroute "/x"` are not mistaken for routes.
    private def token_boundary?(text : String, offset : Int32) : Bool
      return true if offset == 0
      prev = text[offset - 1]
      !(prev.alphanumeric? || prev == '_' || prev == '\'' || prev == '.')
    end

    private def current_prefix(scope_stack : Array(SubRouteScope)) : String
      String.build do |io|
        scope_stack.each { |scope| io << scope[:prefix] }
      end
    end

    private def current_prefix_params(scope_stack : Array(SubRouteScope)) : Array(Param)
      params = [] of Param
      scope_stack.each { |s| params.concat(s[:params]) }
      params
    end

    # Innermost scope-supplied HTTP verbs (Endpoint Routing wrapper), if any.
    private def scope_methods(scope_stack : Array(SubRouteScope)) : Array(String)?
      scope_stack.reverse_each do |scope|
        m = scope[:methods]
        return m if m
      end
      nil
    end

    private def push_subroute_scope(scope_stack : Array(SubRouteScope), chars : Array(Char),
                                    combinator : String, raw_prefix : String, opener : String,
                                    match_end : Int32) : Bool
      open_abs = match_end - 1
      close_pos = opener == "(" ? find_matching_paren(chars, open_abs) : find_matching_bracket(chars, open_abs)
      return false unless close_pos

      translated_prefix, prefix_params = if combinator == "subRoutef"
                                           translate_routef(raw_prefix)
                                         else
                                           {raw_prefix, [] of Param}
                                         end
      scope_stack << {
        prefix:  translated_prefix,
        end_pos: close_pos,
        params:  prefix_params,
        methods: nil,
      }
      true
    end

    # Distinguishes a Giraffe Endpoint-Routing `GET [...]` wrapper from
    # an ordinary `GET >=> route ...` chain where `[` appears later on
    # the same line in a literal context. We require the `[` to follow
    # the verb after only whitespace AND for there to be no `>=>`
    # between the verb and the bracket.
    private def verb_list_method_context?(text : String, offset : Int32) : Bool
      # Token-boundary check: must be preceded by start-of-string,
      # whitespace, `[`, `;`, or `,`.
      if offset > 0
        prev = text[offset - 1]
        return false unless prev.whitespace? || prev == '[' || prev == ';' || prev == ',' || prev == '('
      end
      true
    end

    private def emit_route(path : String, content : String, cleaned : String, method_text : String,
                           cleaned_chars : Array(Char),
                           offset : Int32, scope_stack : Array(SubRouteScope),
                           path_pattern : String, routef : Bool, include_callee : Bool,
                           newline_offsets : Array(Int32), bind : Bool = false)
      url, params = if bind
                      translate_route_bind(path_pattern)
                    elsif routef
                      translate_routef(path_pattern)
                    else
                      {path_pattern, [] of Param}
                    end
      full_url = current_prefix(scope_stack) + url
      full_params = current_prefix_params(scope_stack) + params

      method = find_method_for_route(method_text, offset)
      methods = method ? [method] : (scope_methods(scope_stack) || FALLBACK_METHODS)

      line = line_for_offset(newline_offsets, offset)
      details = Details.new(PathInfo.new(path, line))
      callees = include_callee ? callees_for_route(path, content, cleaned, cleaned_chars, offset, newline_offsets) : [] of Noir::FsharpCalleeExtractor::Entry

      methods.each do |verb|
        endpoint_params = full_params.map { |p| Param.new(p.name, p.value, p.param_type) }
        endpoint = Endpoint.new(full_url, verb, endpoint_params, details)
        Noir::FsharpCalleeExtractor.attach_to(endpoint, callees)
        @result << endpoint
      end
    end

    private def callees_for_route(path : String,
                                  content : String,
                                  cleaned : String,
                                  cleaned_chars : Array(Char),
                                  offset : Int32,
                                  newline_offsets : Array(Int32)) : Array(Noir::FsharpCalleeExtractor::Entry)
      body_info = route_handler_body(cleaned, cleaned_chars, offset)
      return [] of Noir::FsharpCalleeExtractor::Entry unless body_info

      body, body_start = body_info
      start_line = line_for_offset(newline_offsets, body_start)
      Noir::FsharpCalleeExtractor.callees_for_body(body, path, start_line)
    end

    # `chars` is the file's `Array(Char)`, materialized once per file by
    # `process_file`: integer `String#[](Int)` is O(n) on non-ASCII source
    # (one multi-byte char defeats the single-byte optimization), so the char
    # walks in the helpers below would be O(n²). This used to re-materialize
    # it per route, which is O(file size) allocated per emitted route.
    private def route_handler_body(text : String, chars : Array(Char), offset : Int32) : Tuple(String, Int32)?
      body_start = route_pattern_end(chars, offset)
      return unless body_start

      route_line_start = line_start_for_offset(text, offset)
      base_indent = indentation_at(chars, route_line_start)
      body_end = route_handler_end(text, body_start, base_indent)
      return if body_end <= body_start

      {text[body_start...body_end], body_start}
    end

    # Walks a materialized `Array(Char)` (built once by `route_handler_body`)
    # so each access is O(1) — integer `String#[]` would be O(n) on non-ASCII
    # source, making this walk O(n²).
    private def route_pattern_end(chars : Array(Char), offset : Int32) : Int32?
      i = offset
      while i < chars.size && identifier_char?(chars[i])
        i += 1
      end

      while i < chars.size && chars[i].whitespace?
        i += 1
      end

      return unless i < chars.size

      quote_index = if chars[i] == '@' && chars[i + 1]? == '"'
                      i + 1
                    elsif chars[i] == '"'
                      i
                    end
      if quote_index
        string_end = find_string_end(chars, quote_index)
        return unless string_end
        return string_end + 1
      end

      # Path supplied as a constant reference (`route Urls.index`): skip
      # the qualified identifier so the handler body that follows is
      # still available for callee extraction.
      if identifier_char?(chars[i])
        j = i
        while j < chars.size && (identifier_char?(chars[j]) || chars[j] == '.' || chars[j] == '\'')
          j += 1
        end
        return j
      end

      nil
    end

    # Scans the shared `Array(Char)` threaded down from `route_handler_body`
    # (via `route_pattern_end`) — see the O(n²) rationale there.
    private def find_string_end(chars : Array(Char), quote_index : Int32) : Int32?
      string_end = skip_string_literal(chars, quote_index)
      return if string_end <= quote_index || chars[string_end - 1]? != '"'

      string_end - 1
    end

    private def route_handler_end(text : String, start : Int32, base_indent : Int32) : Int32
      first_line = true
      line_start = line_start_for_offset(text, start)
      cursor = line_start

      while cursor < text.size
        line_end = text.index('\n', cursor) || text.size
        line = text[cursor...line_end]

        if !first_line && route_handler_stop_line?(line, base_indent)
          return cursor
        end

        first_line = false
        cursor = line_end + 1
      end

      text.size
    end

    private def route_handler_stop_line?(line : String, base_indent : Int32) : Bool
      stripped = line.strip
      return false if stripped.empty?

      indent = indentation_of_line(line)
      return false if indent > base_indent
      return true if stripped.starts_with?("]") || stripped.starts_with?(")")
      return true if stripped.match(/\A(?:GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\b\s*$/)

      !!stripped.match(ROUTE_HANDLER_STOP_RE)
    end

    private def line_start_for_offset(text : String, offset : Int32) : Int32
      return 0 if offset <= 0

      line_start_raw = text.rindex('\n', offset - 1)
      line_start_raw ? line_start_raw + 1 : 0
    end

    # Indexes the shared `Array(Char)` threaded down from
    # `route_handler_body` — see the O(n²) rationale there.
    private def indentation_at(chars : Array(Char), line_start : Int32) : Int32
      count = 0
      i = line_start
      while i < chars.size
        char = chars[i]
        if char == ' '
          count += 1
        elsif char == '\t'
          count += 2
        else
          break
        end
        i += 1
      end
      count
    end

    private def indentation_of_line(line : String) : Int32
      count = 0
      line.each_char do |char|
        if char == ' '
          count += 1
        elsif char == '\t'
          count += 2
        else
          break
        end
      end
      count
    end

    private def identifier_char?(char : Char) : Bool
      char.alphanumeric? || char == '_'
    end

    private def translate_routef(pattern : String) : Tuple(String, Array(Param))
      params = [] of Param
      buffer = String::Builder.new
      i = 0
      counter = Hash(String, Int32).new(0)

      while i < pattern.size
        c = pattern[i]
        if c == '%' && i + 1 < pattern.size
          spec = pattern[i + 1]
          type = ROUTEF_PARAM_TYPES[spec]?
          if type
            # Endpoint Routing lets a specifier name its parameter,
            # `%<type>:<name>` (`routef "/pet/%i:petId"`). Reading the name
            # is what keeps the `:petId` suffix out of the URL — it used to
            # be copied through verbatim, yielding `/pet/:int:petId`.
            explicit_name, i = read_routef_param_name(pattern, i + 2)
            if explicit_name
              name = explicit_name
            else
              counter[type] += 1
              name = counter[type] == 1 ? type : "#{type}_#{counter[type]}"
            end
            buffer << ":#{name}"
            params << Param.new(name, type, "path")
            next
          end
        end
        buffer << c
        i += 1
      end

      {buffer.to_s, params}
    end

    # Reads the optional `:<name>` suffix of a routef specifier starting at
    # `pos` (just past `%x`). Returns `{name, cursor}`; `{nil, pos}` when the
    # specifier is unnamed, so an ordinary literal colon in the pattern
    # (`/time/%i:%i`) is left alone.
    private def read_routef_param_name(pattern : String, pos : Int32) : Tuple(String?, Int32)
      return {nil, pos} unless pos < pattern.size && pattern[pos] == ':'

      start = pos + 1
      return {nil, pos} unless start < pattern.size && (pattern[start].ascii_letter? || pattern[start] == '_')

      finish = start
      while finish < pattern.size && identifier_char?(pattern[finish])
        finish += 1
      end
      {pattern[start...finish], finish}
    end

    # Translates a `routeBind<'T>` pattern, turning `{name}` placeholders
    # into `:name` path params. Property types are unknown at the route
    # site, so each bound segment is reported as a string path param.
    # Non-placeholder text (including trailing regex like `(/?)`) is kept
    # verbatim.
    private def translate_route_bind(pattern : String) : Tuple(String, Array(Param))
      params = [] of Param
      buffer = String::Builder.new
      i = 0

      while i < pattern.size
        c = pattern[i]
        if c == '{'
          close = pattern.index('}', i + 1)
          if close
            name = pattern[(i + 1)...close]
            if !name.empty? && name.each_char.all? { |ch| identifier_char?(ch) }
              buffer << ":#{name}"
              params << Param.new(name, "string", "path")
              i = close + 1
              next
            end
          end
        end
        buffer << c
        i += 1
      end

      {buffer.to_s, params}
    end

    # Walks backwards through `>=>`-connected continuation lines,
    # accumulating preceding text so that an HTTP method filter
    # declared on a previous line still attaches to the route.
    private def find_method_for_route(text : String, route_pos : Int32) : String?
      cursor = route_pos
      collected = String::Builder.new

      loop do
        line_start_raw = cursor > 0 ? text.rindex('\n', cursor - 1) : nil
        line_start = line_start_raw ? line_start_raw + 1 : 0
        line = text[line_start...cursor]
        collected << line
        collected << ' '

        break if line_start == 0

        prev_le = line_start - 1 # position of the '\n' that ended the previous line
        prev_ls_raw = prev_le > 0 ? text.rindex('\n', prev_le - 1) : nil
        prev_ls = prev_ls_raw ? prev_ls_raw + 1 : 0
        prev_line = text[prev_ls...prev_le]
        # Continue across the line break only when the chain is
        # explicitly extended via `>=>` (either trailing or leading).
        if prev_line.rstrip.ends_with?(">=>") || line.lstrip.starts_with?(">=>")
          cursor = prev_le
        else
          break
        end
      end

      window = collected.to_s
      method = nil
      window.scan(METHOD_FILTER_RE) do |match|
        method_start = match.begin(1)
        next unless method_start && token_boundary?(window, method_start)

        method = match[1]
      end
      method
    end

    # Masks string literals while preserving character positions and newlines.
    # Method-filter detection uses this view so text such as `"POST >=>"`
    # cannot assign a verb to a route that follows it.
    private def mask_fsharp_strings(chars : Array(Char)) : String
      result = String::Builder.new
      index = 0

      while index < chars.size
        if chars[index] == '\''
          if finish = fsharp_char_literal_close(chars, index)
            while index <= finish
              result << ' '
              index += 1
            end
          else
            result << chars[index]
            index += 1
          end
        elsif chars[index] == '"'
          finish = skip_string_literal(chars, index)
          while index < finish
            result << (chars[index] == '\n' ? '\n' : ' ')
            index += 1
          end
        else
          result << chars[index]
          index += 1
        end
      end

      result.to_s
    end

    # Returns the index just past the string literal that opens at `open_idx`
    # (which must be a `"`). Handles triple-quoted, verbatim, and ordinary
    # backslash-escaped strings; an unterminated literal returns the end of text.
    # Scans over an `Array(Char)` so each access is O(1) — integer `String#[]`
    # would be O(n) on non-ASCII source, making the skip itself O(n²).
    private def skip_string_literal(chars : Array(Char), open_idx : Int32) : Int32
      size = chars.size
      verbatim = (open_idx > 0 && chars[open_idx - 1] == '@') ||
                 (open_idx > 1 && chars[open_idx - 1] == '$' && chars[open_idx - 2] == '@')
      if !verbatim && open_idx + 2 < size && chars[open_idx + 1] == '"' && chars[open_idx + 2] == '"'
        j = open_idx + 3
        while j + 2 < size
          break if chars[j] == '"' && chars[j + 1] == '"' && chars[j + 2] == '"'
          j += 1
        end
        return j + 2 < size ? j + 3 : size
      end

      j = open_idx + 1
      while j < size
        c = chars[j]
        if verbatim && c == '"' && chars[j + 1]? == '"'
          j += 2
          next
        elsif !verbatim && c == '\\'
          j += 2
          next
        elsif c == '"'
          return j + 1
        end
        j += 1
      end
      size
    end

    private def find_matching_paren(chars : Array(Char), open_idx : Int32) : Int32?
      find_matching_delimiter(chars, open_idx, '(', ')')
    end

    private def find_matching_bracket(chars : Array(Char), open_idx : Int32) : Int32?
      find_matching_delimiter(chars, open_idx, '[', ']')
    end

    # Returns the index of the closing quote if chars[i] opens a genuine F#
    # char literal ('c', '\n', '\\', 'A', '\x41', ...); nil if the apostrophe is
    # a generic type param (`<'T>`) or a tick identifier (`route'`), which must
    # NOT be treated as a string delimiter.
    private def fsharp_char_literal_close(chars : Array(Char), i : Int32) : Int32?
      if i > 0
        prev = chars[i - 1]
        return if prev.alphanumeric? || prev == '_' || prev == '\'' || prev == '<'
      end
      return if i + 1 >= chars.size

      if chars[i + 1] == '\\'
        j = i + 2
        limit = i + 10
        while j < chars.size && j <= limit
          return j if chars[j] == '\''
          j += 1
        end
        nil
      else
        (i + 2 < chars.size && chars[i + 2] == '\'') ? i + 2 : nil
      end
    end

    # Scans the file's `Array(Char)`, materialized once per file by
    # `process_file`. This used to call `text.chars` itself, allocating a
    # fresh array of the whole cleaned file on every `subRoute` / verb-list
    # match — O(file size) per match, so a routing module with many mounts
    # paid O(matches x file size) in allocation alone.
    private def find_matching_delimiter(chars : Array(Char), open_idx : Int32,
                                        opener : Char, closer : Char) : Int32?
      return unless open_idx < chars.size && chars[open_idx] == opener
      depth = 1
      i = open_idx + 1

      while i < chars.size && depth > 0
        c = chars[i]
        # An apostrophe is usually a generic param (<'T>) or a tick identifier
        # (route'), not a string. Only skip it when it opens a real char literal.
        if c == '\''
          i = (close = fsharp_char_literal_close(chars, i)) ? close + 1 : i + 1
          next
        end

        if c == '"'
          i = skip_string_literal(chars, i)
          next
        end

        case c
        when opener
          depth += 1
        when closer
          depth -= 1
          return i if depth == 0
        else
          # ignore
        end
        i += 1
      end

      nil
    end

    private def strip_fsharp_comments(text : String) : String
      result = String::Builder.new
      i = 0
      chars = text.chars
      in_string = false
      in_verbatim_string = false
      in_triple_string = false

      while i < chars.size
        c = chars[i]

        if in_triple_string
          if i + 2 < chars.size && c == '"' && chars[i + 1] == '"' && chars[i + 2] == '"'
            result << c
            result << chars[i + 1]
            result << chars[i + 2]
            i += 3
            in_triple_string = false
          else
            result << c
            i += 1
          end
          next
        elsif in_verbatim_string
          if c == '"' && chars[i + 1]? == '"'
            result << c
            result << chars[i + 1]
            i += 2
          else
            result << c
            i += 1
            in_verbatim_string = false if c == '"'
          end
          next
        elsif in_string
          if c == '\\' && i + 1 < chars.size
            result << c
            result << chars[i + 1]
            i += 2
            next
          elsif c == '"'
            in_string = false
          end
          result << c
          i += 1
          next
        end

        # Interpolated verbatim strings have either `$@"..."` or `@$"..."`.
        if (c == '$' && chars[i + 1]? == '@' && chars[i + 2]? == '"') ||
           (c == '@' && chars[i + 1]? == '$' && chars[i + 2]? == '"')
          result << c
          result << chars[i + 1]
          result << chars[i + 2]
          i += 3
          in_verbatim_string = true
          next
        elsif c == '@' && chars[i + 1]? == '"'
          result << c
          result << chars[i + 1]
          i += 2
          in_verbatim_string = true
          next
        elsif i + 2 < chars.size && c == '"' && chars[i + 1] == '"' && chars[i + 2] == '"'
          result << c
          result << chars[i + 1]
          result << chars[i + 2]
          i += 3
          in_triple_string = true
          next
        elsif c == '"'
          in_string = true
          result << c
          i += 1
          next
        end

        # Apostrophe: a generic param (<'T>) or tick identifier (route') is NOT
        # a string — passing it through verbatim keeps later comments strippable.
        # Only a genuine char literal is copied as an opaque unit.
        if c == '\''
          if close = fsharp_char_literal_close(chars, i)
            (i..close).each { |k| result << chars[k] }
            i = close + 1
          else
            result << c
            i += 1
          end
          next
        end

        # Line comments: //
        if i + 1 < chars.size && c == '/' && chars[i + 1] == '/'
          result << ' '
          result << ' '
          i += 2
          while i < chars.size && chars[i] != '\n'
            result << ' '
            i += 1
          end
          if i < chars.size
            result << chars[i]
            i += 1
          end
          next
        end

        # Block comments: (* ... *) — F# uses these instead of /* */.
        if i + 1 < chars.size && c == '(' && chars[i + 1] == '*'
          depth = 1
          result << ' '
          result << ' '
          i += 2
          while i + 1 < chars.size && depth > 0
            if chars[i] == '(' && chars[i + 1] == '*'
              depth += 1
              result << ' '
              result << ' '
              i += 2
            elsif chars[i] == '*' && chars[i + 1] == ')'
              depth -= 1
              result << ' '
              result << ' '
              i += 2
            else
              result << (chars[i] == '\n' ? '\n' : ' ')
              i += 1
            end
          end
          next
        end

        result << c
        i += 1
      end

      result.to_s
    end

    # Char index of every newline in the analyzed file, in ascending order.
    # Computed once per file (O(n), non-ASCII-safe via `each_char_with_index`)
    # so `line_for_offset` can binary-search it instead of re-walking from
    # the start of the file on every call — see that method's doc comment.
    private def collect_newline_offsets(text : String) : Array(Int32)
      offsets = [] of Int32
      text.each_char_with_index do |c, idx|
        offsets << idx if c == '\n'
      end
      offsets
    end

    # `emit_route` calls this once per matched route (and again per callee
    # extraction), in file order but always against the *same* file. Walking
    # from the start of the file for every call — the previous
    # `Char::Reader.new(content)` implementation — is O(file length) per
    # call, so scanning N routes costs O(N * file length): a file with 4x
    # the routes (and proportionally more content) measured ~16x the scan
    # time. Binary-searching a precomputed, sorted newline-offset table
    # turns each lookup into O(log n).
    private def line_for_offset(newline_offsets : Array(Int32), offset : Int32) : Int32
      return 1 if offset <= 0
      idx = newline_offsets.bsearch_index { |pos| pos >= offset }
      count = idx || newline_offsets.size
      count + 1
    end
  end
end
