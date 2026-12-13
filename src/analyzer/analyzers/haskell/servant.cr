require "../../../models/analyzer"
require "../../../miniparsers/haskell_callee_extractor"
require "../../../utils/top_level_split"
require "set"

module Analyzer::Haskell
  class Servant < Analyzer
    analyzer_for "haskell_servant"

    HTTP_METHOD_VERBS = %w[GET POST PUT DELETE PATCH OPTIONS HEAD]

    alias AliasEntry = NamedTuple(base_path: String, source: String, name: String, body: String, line: Int32)
    alias LocalAliasIndex = Hash(Tuple(String, String), AliasEntry)
    alias BaseAliasIndex = Hash(Tuple(String, String), Array(AliasEntry))
    alias HandlerBody = Noir::HaskellCalleeExtractor::FunctionBody
    alias HandlerKey = Tuple(String, String)
    alias HandlerBodies = Hash(HandlerKey, Array(HandlerBody))
    alias ServerBindings = Hash(Tuple(String, String), String)

    WRAPPER_COMBINATORS = Set{"Named", "WithNamedContext", "Sublayout"}
    MAX_ROUTES          = 2000

    SERVANT_VERB_RE = /\b(?:(?:Get|Post|Put|Delete|Patch|Head|Options)(?:NoContent|Created|Accepted|NonAuthoritative|ResetContent|PartialContent)?|Stream(?:Get|Post|Put|Delete|Patch)?|Verb|UVerb|MultiVerb)\b/
    ROOT_VERB_RE    = /\A\s*\(?\s*(?:(?:Get|Post|Put|Delete|Patch|Head|Options)(?:NoContent|Created|Accepted|NonAuthoritative|ResetContent|PartialContent)?\s+'\[|(?:Verb|UVerb|MultiVerb|Stream)\s+'?[A-Z]+|Stream(?:Get|Post|Put|Delete|Patch)\b)/

    def analyze
      all_aliases = [] of AliasEntry
      local_aliases = LocalAliasIndex.new
      base_alias_lists = BaseAliasIndex.new
      alias_names_by_base = Hash(String, Set(String)).new
      include_callee = callees_needed?
      handler_bodies = HandlerBodies.new
      server_bindings = ServerBindings.new

      haskell_files.each do |path|
        next if file_role(path, Noir::FileRole::HASKELL_TEST_DIR).test?

        content = read_file_content(path)
        next if file_role(path, Noir::FileRole::HASKELL_TEST_FILE, content: content).test?

        base_path = configured_base_for(path)
        has_type_decl = content.includes?("type ")
        has_record_route = content.includes?(":-")

        if include_callee
          Noir::HaskellCalleeExtractor.function_bodies(content, path).each do |body|
            key = handler_key(base_path, body[:name])
            (handler_bodies[key] ||= [] of HandlerBody) << body
          end
        end

        next unless has_type_decl || has_record_route || (include_callee && content.includes?("Server"))

        cleaned = Helper.strip_haskell_comments(content)

        if include_callee && cleaned.includes?("Server")
          extract_server_binding_targets_from_cleaned(cleaned).each do |entry|
            server_bindings[{path, entry[:name]}] = entry[:target]
          end
        end

        next unless has_type_decl || has_record_route

        lines = cleaned.lines
        names_set = (alias_names_by_base[base_path] ||= Set(String).new)

        if has_type_decl
          extract_type_aliases(lines).each do |entry|
            record_alias(
              {base_path: base_path, source: path, name: entry[:name], body: entry[:body], line: entry[:line]},
              all_aliases, local_aliases, base_alias_lists, names_set
            )
          end
        end

        # Record-based (`NamedRoutes`) APIs declare each route as a record field
        # `field :: mode :- <route>`. Treat the record as a pseudo type alias
        # whose body is the fields joined with `:<|>`, so the existing
        # expansion/processing pipeline handles it like any other API.
        if has_record_route && cleaned.includes?(":-")
          extract_record_routes(lines).each do |entry|
            record_alias(
              {base_path: base_path, source: path, name: entry[:name], body: entry[:body], line: entry[:line]},
              all_aliases, local_aliases, base_alias_lists, names_set
            )
          end
        end
      end

      referenced_local = Set(Tuple(String, String)).new
      referenced_base = Set(Tuple(String, String)).new
      all_aliases.each do |entry|
        known = alias_names_by_base[entry[:base_path]]?
        next unless known

        referenced_aliases(entry[:body], known).each do |ref_name|
          next if ref_name == entry[:name]

          if local_aliases.has_key?({entry[:source], ref_name})
            referenced_local << {entry[:source], ref_name}
          elsif (list = base_alias_lists[{entry[:base_path], ref_name}]?) && list.size == 1
            referenced_base << {entry[:base_path], ref_name}
          end
        end
      end

      all_aliases.each do |entry|
        base_path = entry[:base_path]
        source = entry[:source]
        name = entry[:name]
        next if referenced_local.includes?({source, name}) || referenced_base.includes?({base_path, name})

        expanded = strip_named_routes(expand_references(entry[:body], local_aliases, base_alias_lists, base_path, source))
        next unless contains_servant_signature?(expanded)

        endpoints = process_api_body(source, entry[:line], expanded)
        attach_servant_callees(name, source, endpoints, handler_bodies, server_bindings) if include_callee
        @result.concat(endpoints)
      end

      @result
    end

    private def haskell_files : Array(String)
      files = get_files_by_extension(".hs")
      lhs = get_files_by_extension(".lhs")
      return files if lhs.empty?
      files + lhs
    end

    private def record_alias(entry : AliasEntry,
                             all_aliases : Array(AliasEntry),
                             local_aliases : LocalAliasIndex,
                             base_alias_lists : BaseAliasIndex,
                             names_set : Set(String))
      all_aliases << entry
      local_aliases[{entry[:source], entry[:name]}] = entry
      (base_alias_lists[{entry[:base_path], entry[:name]}] ||= [] of AliasEntry) << entry
      names_set << entry[:name]
    end

    private def handler_key(base_path : String, name : String) : HandlerKey
      {base_path, name}
    end

    private def extract_server_binding_targets_from_cleaned(cleaned : String) : Array(NamedTuple(name: String, target: String))
      targets = [] of NamedTuple(name: String, target: String)

      cleaned.each_line do |line|
        next unless line.includes?("Server")
        match = line.match(/^\s*([a-z_][A-Za-z0-9_']*)\s*::.*\bServer(?:T)?\b\s*(.*)$/)
        next unless match

        target_match = match[2].strip.match(/\A([A-Z][A-Za-z0-9_']*)\b/)
        targets << {
          name:   match[1],
          target: target_match ? target_match[1] : "",
        }
      end

      targets.uniq
    end

    private def extract_type_aliases(lines : Array(String)) : Array(NamedTuple(name: String, body: String, line: Int32))
      results = [] of NamedTuple(name: String, body: String, line: Int32)

      i = 0
      while i < lines.size
        line = lines[i]
        if line.starts_with?("type ") && (match = line.match(/^type\s+([A-Z][A-Za-z0-9_']*)(?:\s+[a-z][A-Za-z0-9_']*)*\s*=\s*(.*)$/))
          name = match[1]
          first_body = match[2]
          start_line = i + 1
          body_parts = [first_body]
          j = i + 1
          while j < lines.size
            next_line = lines[j]
            if next_line.lstrip.empty?
              # A blank line — which may be a stripped full-line comment sitting
              # between routes — does not necessarily terminate the alias. Peek
              # past the blank run: keep collecting only when a real
              # continuation line follows, otherwise the declaration has ended.
              k = j + 1
              while k < lines.size && lines[k].lstrip.empty?
                k += 1
              end
              break unless k < lines.size && continuation_line?(lines[k])
              j = k
            elsif continuation_line?(next_line)
              body_parts << next_line
              j += 1
            else
              break
            end
          end
          body = body_parts.join("\n").strip
          results << {name: name, body: body, line: start_line}
          i = j
        else
          i += 1
        end
      end

      results
    end

    # Extract `Servant.API.Generic` record-route declarations:
    #
    #   data RecordRoutes mode = RecordRoutes
    #     { version :: mode :- "version" :> Get '[JSON] Int
    #     , echo    :: mode :- "echo" :> Capture "s" String :> Get '[JSON] String
    #     }
    #
    # Each `field :: mode :- <route>` carries one route; the record is returned
    # as a pseudo type alias whose body is the routes joined with `:<|>`, so the
    # downstream alias machinery (reference counting, expansion, processing)
    # treats it exactly like a `type X = ...` API.
    private def extract_record_routes(lines : Array(String)) : Array(NamedTuple(name: String, body: String, line: Int32))
      results = [] of NamedTuple(name: String, body: String, line: Int32)

      i = 0
      while i < lines.size
        line = lines[i]
        unless (line.starts_with?("data ") || line.starts_with?("newtype ")) &&
               (match = line.match(/^(?:data|newtype)\s+([A-Z][A-Za-z0-9_']*)\s+(?:[a-z][A-Za-z0-9_']*\b|\([a-z][A-Za-z0-9_']*\s*::)/))
          i += 1
          next
        end

        name = match[1]
        start_line = i + 1

        # Collect from the declaration through the closing brace of the record.
        open_index = find_record_open_brace(lines, i)
        unless open_index
          i += 1
          next
        end

        block, next_index = collect_record_block(lines, open_index)
        routes = record_field_routes(block)
        unless routes.empty?
          results << {name: name, body: routes.join(" :<|> "), line: start_line}
        end
        i = next_index
      end

      results
    end

    # Locate the `{` that opens the record's field list, scanning at most a few
    # lines past the `data`/`newtype` head (the brace is often on the next line).
    private def find_record_open_brace(lines : Array(String), decl_index : Int32) : Int32?
      i = decl_index
      limit = Math.min(lines.size, decl_index + 4)
      while i < limit
        return i if lines[i].includes?('{')
        # Stop if another top-level declaration starts before any brace.
        return if i > decl_index && !lines[i].lstrip.empty? && !starts_with_whitespace?(lines[i]) && !lines[i].lstrip.starts_with?("=")
        i += 1
      end
      nil
    end

    # Return the text between the record's outermost `{` and matching `}` plus
    # the index of the line after the closing brace.
    private def collect_record_block(lines : Array(String), open_index : Int32) : Tuple(String, Int32)
      buffer = String::Builder.new
      depth = 0
      started = false
      i = open_index
      while i < lines.size
        line = lines[i]
        line.each_char do |char|
          if char == '{'
            depth += 1
            started = true
            next
          elsif char == '}'
            depth -= 1
            next if depth <= 0
          end
          buffer << char if started && depth >= 1
        end
        if started && depth <= 0
          return {buffer.to_s, i + 1}
        end
        buffer << '\n' if started
        i += 1
      end
      {buffer.to_s, i}
    end

    # Split a record body into its per-field route types, keeping only fields of
    # the form `name :: mode :- <route>` and returning the `<route>` part.
    private def record_field_routes(block : String) : Array(String)
      routes = [] of String
      split_top_level(block, ",").each do |field|
        idx = field.index(":-")
        next unless idx
        route = field[(idx + 2)..].strip
        routes << route unless route.empty?
      end
      routes
    end

    # Drop the `NamedRoutes` / `ToServantApi` combinator keyword. After
    # expansion a nested record reference reads `... :> NamedRoutes (<expanded body>)`;
    # removing the bare word leaves `... :> (<expanded body>)`, a plain nested route.
    private def strip_named_routes(body : String) : String
      return body unless body.includes?("NamedRoutes") || body.includes?("ToServantApi")
      body.gsub(/"(?:[^"\\]|\\.)*"|\b(NamedRoutes|ToServantApi)\b/) do |token, match|
        match[1]? ? " " : token
      end
    end

    private def starts_with_whitespace?(line : String) : Bool
      first = line.byte_at?(0)
      return false unless first
      first == ' '.ord || first == '\t'.ord
    end

    private def continuation_line?(line : String) : Bool
      return true if starts_with_whitespace?(line)
      stripped = line.lstrip
      stripped.starts_with?(":<|>") || stripped.starts_with?(":>")
    end

    private def referenced_aliases(body : String, known_names : Set(String)) : Array(String)
      found = Set(String).new
      body.scan(/"(?:[^"\\]|\\.)*"|\b([A-Z][A-Za-z0-9_']*)\b/) do |match|
        name = match[1]?
        next unless name
        found << name if known_names.includes?(name)
      end
      found.to_a
    end

    # `visited` only blocks cycles along one path, not repeated sibling
    # expansions (`type A = B :<|> B` doubles each level -> O(2^N)). Cap the
    # total expanded size so a crafted alias chain can't hang/OOM the scan;
    # real Servant bodies expand to far under this, so output is unchanged.
    MAX_EXPANSION_BYTES = 1_000_000

    private def expand_references(body : String,
                                  local_aliases : LocalAliasIndex,
                                  base_alias_lists : BaseAliasIndex,
                                  base_path : String,
                                  source : String) : String
      do_expand(body, local_aliases, base_alias_lists, base_path, source, Set(String).new, [MAX_EXPANSION_BYTES])
    end

    private def resolve_alias(name : String,
                              local_aliases : LocalAliasIndex,
                              base_alias_lists : BaseAliasIndex,
                              base_path : String,
                              source : String) : AliasEntry?
      if local = local_aliases[{source, name}]?
        return local
      end
      if list = base_alias_lists[{base_path, name}]?
        return list.first if list.size == 1
      end
      nil
    end

    private def do_expand(body : String,
                          local_aliases : LocalAliasIndex,
                          base_alias_lists : BaseAliasIndex,
                          base_path : String,
                          source : String,
                          visited : Set(String),
                          budget : Array(Int32)) : String
      # Match string literals first so path/param names like `"OAuthClientId"`
      # are never rewritten by a type alias of the same name.
      body.gsub(/"(?:[^"\\]|\\.)*"|\b([A-Z][A-Za-z0-9_']*)\b/) do |raw, m|
        name = m[1]?
        next raw unless name
        if budget[0] <= 0
          raw # budget exhausted: leave the reference unexpanded
        elsif !visited.includes?(name) && (target = resolve_alias(name, local_aliases, base_alias_lists, base_path, source))
          visited << name
          sub = target[:body]
          budget[0] -= sub.bytesize
          expanded_sub = do_expand(sub, local_aliases, base_alias_lists, base_path, target[:source], visited, budget)
          visited.delete(name)
          "(#{expanded_sub})"
        else
          raw
        end
      end
    end

    private def contains_servant_signature?(body : String) : Bool
      return true if body.includes?(":<|>")
      return true if body.includes?(":>") && body.matches?(SERVANT_VERB_RE)
      unwrap_route_wrappers(body).matches?(ROOT_VERB_RE)
    end

    private def process_api_body(source : String, line_number : Int32, body : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      flatten_alternatives(body).each do |route|
        if endpoint = process_route(source, line_number, route)
          endpoints << endpoint
        end
      end
      endpoints
    end

    private def attach_servant_callees(api_name : String,
                                       api_source : String,
                                       endpoints : Array(Endpoint),
                                       handler_bodies : HandlerBodies,
                                       server_bindings : ServerBindings)
      leaf_names = server_leaf_names_for(api_name, api_source, endpoints.size, handler_bodies, server_bindings)
      return unless leaf_names

      base_path = configured_base_for(api_source)
      endpoints.zip(leaf_names).each do |endpoint, handler_name|
        handler_body = unique_handler_body(handler_name, base_path, handler_bodies)
        next unless handler_body

        callees = Noir::HaskellCalleeExtractor.callees_for_body(
          handler_body[:body],
          handler_body[:path],
          handler_body[:start_line]
        )
        Noir::HaskellCalleeExtractor.attach_to(endpoint, callees)
      end
    end

    private def server_leaf_names_for(api_name : String,
                                      api_source : String,
                                      endpoint_count : Int32,
                                      handler_bodies : HandlerBodies,
                                      server_bindings : ServerBindings) : Array(String)?
      server_candidate_names(api_name, api_source, server_bindings).each do |server_name|
        binding = body_for_path(server_name, api_source, handler_bodies)
        next unless binding
        next unless root_server_matches_api?(server_name, api_source, api_name, server_bindings)

        visited = Set(Tuple(String, String)).new
        visited << {binding[:path], server_name}
        leaves = flatten_server_expression(binding[:body], handler_bodies, server_bindings, binding[:path], visited)
        next unless leaves
        next unless leaves.size == endpoint_count
        # The server is already confirmed by its `:: Server <api>` binding and an
        # exact leaf/endpoint count match, so require only that at least one leaf
        # names a known function (proving the flatten landed on real handlers).
        # Handlers that are imported, point-free, or collide across modules then
        # simply contribute no callees rather than sinking the whole server —
        # `attach_servant_callees` resolves each leaf independently.
        base_path = configured_base_for(api_source)
        next unless leaves.any? { |leaf| handler_bodies.has_key?(handler_key(base_path, leaf)) }

        return leaves
      end

      nil
    end

    private def server_candidate_names(api_name : String,
                                       api_source : String,
                                       server_bindings : ServerBindings) : Array(String)
      candidates = ["server", "#{lower_camel(api_name)}Server"]

      if api_name.ends_with?("API")
        prefix = api_name[0...(api_name.size - "API".size)]
        candidates << "#{lower_camel(prefix)}Server" unless prefix.empty?
      end

      # Servers are frequently named arbitrarily (`exchangeServer`, `appToServer`)
      # rather than following the `<api>Server` convention. Any binding in the
      # same file whose `:: Server <api>` / `:: ServerT <api>` signature targets
      # this API is a valid server root regardless of its name.
      server_bindings.each do |key, target|
        candidates << key[1] if key[0] == api_source && target == api_name
      end

      candidates.uniq
    end

    private def lower_camel(name : String) : String
      return name if name.empty?

      name[0].downcase.to_s + name[1..]
    end

    private def flatten_server_expression(expression : String,
                                          handler_bodies : HandlerBodies,
                                          server_bindings : ServerBindings,
                                          current_path : String,
                                          visited : Set(Tuple(String, String))) : Array(String)?
      parts = split_top_level(expression, ":<|>")
      leaves = [] of String

      parts.each do |part|
        part_leaves = flatten_server_part(part, handler_bodies, server_bindings, current_path, visited)
        return unless part_leaves

        leaves.concat(part_leaves)
      end

      leaves
    end

    private def flatten_server_part(part : String,
                                    handler_bodies : HandlerBodies,
                                    server_bindings : ServerBindings,
                                    current_path : String,
                                    visited : Set(Tuple(String, String))) : Array(String)?
      name = leaf_value_name(unwrap_parens(part.strip))
      return unless name

      binding = body_for_path(name, current_path, handler_bodies)
      if binding
        key = {current_path, name}
        server_binding = server_bindings.has_key?(key) || server_like_name?(name)
        if (server_binding || binding[:body].includes?(":<|>")) && !visited.includes?(key)
          visited << key
          expanded = flatten_server_expression(binding[:body], handler_bodies, server_bindings, binding[:path], visited)
          visited.delete(key)
          return expanded if expanded && !expanded.empty?
          return if server_binding
        end
      end

      return if server_like_name?(name) || server_binding_name?(name, server_bindings)

      [name]
    end

    # Resolve a single server expression down to the value name that identifies
    # its handler. A bare name is returned as-is; an application keeps its head
    # function (`Handler.rates s` -> `rates`, `mkHandler cfg` -> `mkHandler`).
    # `hoistServer`/`enter` wrap the real server in their last argument, and
    # `return x`/`pure x` produce a constant response from `x`.
    private def leaf_value_name(expr : String) : String?
      return expr if simple_value_name?(expr)

      tokens = expr.split(/\s+/).reject(&.empty?)
      return if tokens.empty?

      head = qualified_tail(tokens[0])
      if {"hoistServer", "hoistServerWithContext", "enter"}.includes?(head) && tokens.size >= 2
        head = qualified_tail(tokens[-1])
      elsif {"return", "pure"}.includes?(head) && tokens.size >= 2
        head = qualified_tail(tokens[1])
      end

      simple_value_name?(head) ? head : nil
    end

    # Strip a module qualifier and stray parentheses: `Mod.Sub.fn` -> `fn`,
    # `(handler` -> `handler`.
    private def qualified_tail(token : String) : String
      token.strip.gsub(/[()]/, "").split('.').last
    end

    private def root_server_matches_api?(server_name : String,
                                         api_source : String,
                                         api_name : String,
                                         server_bindings : ServerBindings) : Bool
      server_bindings[{api_source, server_name}]? == api_name
    end

    private def body_for_path(name : String, path : String, handler_bodies : HandlerBodies) : HandlerBody?
      bodies = handler_bodies[handler_key(configured_base_for(path), name)]?
      return unless bodies

      bodies.find { |body| body[:path] == path }
    end

    private def unique_handler_body(name : String, base_path : String, handler_bodies : HandlerBodies) : HandlerBody?
      bodies = handler_bodies[handler_key(base_path, name)]?
      return unless bodies && bodies.size == 1

      bodies.first
    end

    private def server_like_name?(name : String) : Bool
      name == "server" || name.ends_with?("Server")
    end

    private def server_binding_name?(name : String, server_bindings : ServerBindings) : Bool
      server_bindings.keys.any? { |key| key[1] == name }
    end

    private def simple_value_name?(name : String) : Bool
      !!name.match(/\A[a-z_][A-Za-z0-9_']*\z/)
    end

    private def flatten_alternatives(body : String) : Array(String)
      result = [] of String
      stack = [] of String
      split_top_level(body, ":<|>").reverse_each { |route| stack << route }

      while !stack.empty? && result.size < MAX_ROUTES
        route = stack.pop
        distributed = distribute_route(route)
        if distributed.size > 1 || (distributed.size == 1 && distributed[0] != route)
          distributed.reverse_each { |sub| stack << sub }
        else
          result << route
        end
      end

      result
    end

    private def distribute_route(route : String) : Array(String)
      segments = split_top_level(route, ":>")

      segments.each_with_index do |segment, idx|
        stripped = segment.strip
        inner = unwrap_route_wrappers(stripped)
        next if inner == stripped

        sub_routes = split_top_level(inner, ":<|>")
        next if sub_routes.size <= 1

        results = [] of String
        sub_routes.each do |sub|
          new_segments = segments.dup
          new_segments[idx] = sub
          results << new_segments.join(" :> ")
        end
        return results
      end

      [route]
    end

    private def unwrap_route_wrappers(text : String) : String
      route = unwrap_parens(text)
      while inner = unwrap_wrapper_combinator(route)
        route = unwrap_parens(inner)
      end
      route
    end

    # Unwrap Servant wrapper combinators like `Named "name" (A :> B)` or
    # `WithNamedContext "ctx" '[...] (A :<|> B)` to their parenthesized route body.
    private def unwrap_wrapper_combinator(text : String) : String?
      return unless text.ends_with?(")")
      head, _ = split_head_args(text)
      return unless WRAPPER_COMBINATORS.includes?(head)

      bytes = text.to_slice
      close_idx = bytes.size - 1
      depth = 0
      in_string = false
      open_idx = -1

      # Scan forward to locate the matching `(` for the trailing `)` while
      # respecting string literals.
      i = 0
      while i <= close_idx
        b = bytes[i]
        if in_string
          if b == '\\'.ord && i + 1 <= close_idx
            i += 2
            next
          elsif b == '"'.ord
            in_string = false
          end
        else
          if b == '"'.ord
            in_string = true
          elsif b == '('.ord
            open_idx = i if depth == 0
            depth += 1
          elsif b == ')'.ord
            depth -= 1 if depth > 0
            if depth == 0 && i == close_idx
              break
            elsif depth == 0
              open_idx = -1
            end
          end
        end
        i += 1
      end

      return if open_idx < 0 || depth != 0
      inner = text.byte_slice(open_idx + 1, close_idx - open_idx - 1).strip
      return if inner.empty?
      return inner if inner.includes?(":>") || inner.includes?(":<|>") || inner.matches?(SERVANT_VERB_RE)
      nil
    end

    # Split a route into its `:>` segments, recursing into parenthesised
    # sub-chains. `:>` is right-associative, so `A :> (B :> C)` is the same route
    # as `A :> B :> C`; a nested `NamedRoutes` record expands to a parenthesised
    # `:>` chain that must be spliced in rather than treated as one opaque
    # segment.
    private def flatten_route_segments(raw : String) : Array(String)
      result = [] of String
      split_top_level(raw, ":>").each do |segment|
        seg = unwrap_route_wrappers(segment)
        next if seg.empty?

        if split_top_level(seg, ":>").size > 1
          result.concat(flatten_route_segments(seg))
        else
          result << seg
        end
      end
      result
    end

    private def process_route(source : String, line_number : Int32, route : String) : Endpoint?
      raw = unwrap_parens(route.strip)
      return if raw.empty?

      segments = flatten_route_segments(raw)

      url_parts = [] of String
      params = [] of Param
      method = nil.as(String?)

      segments.each do |segment|
        seg = unwrap_parens(segment.strip)
        next if seg.empty?

        lit = match_string_literal(seg)
        if lit
          url_parts << lit
          next
        end

        head, args = split_head_args(seg)

        case head
        when "Capture", "Capture'"
          name = extract_string_arg(args)
          type = extract_type_arg(args)
          if name
            url_parts << ":#{name}"
            params << Param.new(name, type, "path")
          end
        when "CaptureAll"
          name = extract_string_arg(args)
          type = extract_type_arg(args)
          if name
            url_parts << "*#{name}"
            params << Param.new(name, type, "path")
          end
        when "QueryParam", "QueryParam'", "QueryParams"
          name = extract_string_arg(args)
          type = extract_type_arg(args)
          params << Param.new(name, type, "query") if name
        when "QueryFlag"
          name = extract_string_arg(args)
          params << Param.new(name, "Bool", "query") if name
        when "Header", "Header'"
          name = extract_string_arg(args)
          type = extract_type_arg(args)
          params << Param.new(name, type, "header") if name
        when "ReqBody", "ReqBody'", "StreamBody", "StreamBody'"
          type = extract_type_arg(args)
          params << Param.new("body", type, "body")
        when "MultipartForm", "MultipartForm'"
          # `MultipartForm Mem (MultipartData Mem)` — second positional
          # argument carries the data type; fall back to "Multipart" when
          # not parseable.
          type = extract_multipart_type(args)
          params << Param.new("body", type, "body")
        else
          mapped = http_method_for(head)
          if mapped
            method = mapped
          elsif head == "Verb" || head == "UVerb" || head == "MultiVerb"
            verb = extract_verb_method(args)
            method = verb if verb
          elsif head == "Stream"
            # `Stream 'GET 200 NewlineFraming JSON ...` — first positional
            # token is the HTTP verb (optionally promoted with a leading `'`).
            verb = extract_verb_method(args)
            method = verb if verb
          end
        end
      end

      resolved_method = method
      return unless resolved_method

      url = url_parts.empty? ? "/" : "/#{url_parts.join("/")}"
      details = Details.new(PathInfo.new(source, line_number))
      endpoint_params = params.map { |p| Param.new(p.name, p.value, p.param_type) }
      Endpoint.new(url, resolved_method, endpoint_params, details)
    end

    private def http_method_for(token : String) : String?
      case token
      when "Get", "GetNoContent", "GetAccepted", "GetPartialContent", "GetResetContent", "StreamGet"
        "GET"
      when "Post", "PostNoContent", "PostCreated", "PostAccepted",
           "PostNonAuthoritative", "PostResetContent", "PostPartialContent", "StreamPost"
        "POST"
      when "Put", "PutNoContent", "PutCreated", "PutAccepted", "PutResetContent", "StreamPut"
        "PUT"
      when "Delete", "DeleteNoContent", "DeleteAccepted", "DeleteCreated", "StreamDelete"
        "DELETE"
      when "Patch", "PatchNoContent", "PatchAccepted", "PatchCreated", "StreamPatch"
        "PATCH"
      when "Head", "HeadNoContent"
        "HEAD"
      when "Options", "OptionsNoContent"
        "OPTIONS"
      end
    end

    private def extract_multipart_type(args : String) : String
      remaining = args.strip
      # Skip the first positional argument (typically `Mem` or `Tmp`).
      m = remaining.match(/\A[A-Za-z][A-Za-z0-9_']*\s*(.*)\z/m)
      remaining = m[1] if m
      remaining = remaining.strip
      # The next token is either `(MultipartData Mem)` or a bare type
      # constructor. Strip a leading paren if present.
      remaining = remaining[1..].strip if remaining.starts_with?("(")
      m = remaining.match(/\A([A-Za-z][A-Za-z0-9_']*)/)
      m ? m[1] : "Multipart"
    end

    private def extract_verb_method(args : String) : String?
      m = args.match(/'?\s*([A-Z]+)/)
      return unless m
      verb = m[1]
      verb if HTTP_METHOD_VERBS.includes?(verb)
    end

    private def match_string_literal(segment : String) : String?
      m = segment.match(/\A"((?:[^"\\]|\\.)*)"\z/)
      m ? m[1] : nil
    end

    private def split_head_args(segment : String) : Tuple(String, String)
      # Handle an expanded parameterized verb alias like
      # `(MultiVerb 'GET '[JSON] ...) (Until 'V19)` by peeking inside the
      # leading parenthesized group when it begins with a Servant verb.
      if segment.starts_with?("(")
        if inner = leading_paren_group(segment)
          inner_head, inner_args = split_head_args(inner)
          if http_method_for(inner_head) || inner_head == "Verb" || inner_head == "UVerb" || inner_head == "MultiVerb" || inner_head == "Stream"
            return {inner_head, inner_args}
          end
        end
      end

      bytes = segment.to_slice
      idx = 0
      while idx < bytes.size
        b = bytes[idx]
        break if b == ' '.ord || b == '\t'.ord || b == '\n'.ord || b == '\r'.ord
        idx += 1
      end
      head = segment.byte_slice(0, idx)
      args = idx < bytes.size ? segment.byte_slice(idx).strip : ""
      {head, args}
    end

    private def leading_paren_group(text : String) : String?
      bytes = text.to_slice
      return unless bytes.size > 2 && bytes[0] == '('.ord

      depth = 0
      in_string = false
      i = 0
      while i < bytes.size
        b = bytes[i]
        if in_string
          if b == '\\'.ord && i + 1 < bytes.size
            i += 2
            next
          elsif b == '"'.ord
            in_string = false
          end
        else
          if b == '"'.ord
            in_string = true
          elsif b == '('.ord
            depth += 1
          elsif b == ')'.ord
            depth -= 1
            if depth == 0
              return text.byte_slice(1, i - 1).strip if i < bytes.size - 1
              return
            end
          end
        end
        i += 1
      end
      nil
    end

    private def extract_string_arg(args : String) : String?
      remaining = skip_promoted_lists(args.strip)
      m = remaining.match(/"((?:[^"\\]|\\.)*)"/)
      m ? m[1] : nil
    end

    private def extract_type_arg(args : String) : String
      remaining = skip_promoted_lists(args.strip)
      if m = remaining.match(/\A"(?:[^"\\]|\\.)*"\s*(.*)$/m)
        remaining = m[1].strip
      end
      remaining = skip_promoted_lists(remaining)
      if remaining.starts_with?("[")
        if lm = remaining.match(/\A\[([A-Za-z][A-Za-z0-9_']*)\]/)
          return "[#{lm[1]}]"
        end
      elsif remaining.starts_with?("(")
        remaining = unwrap_parens(remaining)
      end
      m = remaining.match(/\A([A-Za-z][A-Za-z0-9_']*)/)
      m ? m[1] : ""
    end

    private def skip_promoted_lists(input : String) : String
      remaining = input
      while remaining.starts_with?("'[")
        bytes = remaining.to_slice
        depth = 0
        in_string = false
        idx = 1 # start at '['
        while idx < bytes.size
          b = bytes[idx]
          if in_string
            if b == '\\'.ord && idx + 1 < bytes.size
              idx += 2
              next
            elsif b == '"'.ord
              in_string = false
            end
          else
            if b == '"'.ord
              in_string = true
            elsif b == '['.ord
              depth += 1
            elsif b == ']'.ord
              depth -= 1
              if depth == 0
                idx += 1
                break
              end
            end
          end
          idx += 1
        end
        remaining = idx < bytes.size ? remaining.byte_slice(idx).strip : ""
      end
      remaining
    end

    private def unwrap_parens(text : String) : String
      stripped = text.strip
      while stripped.starts_with?("(") && stripped.ends_with?(")") && balanced_outermost?(stripped)
        stripped = stripped[1...-1].strip
      end
      stripped
    end

    private def balanced_outermost?(text : String) : Bool
      return false unless text.starts_with?("(") && text.ends_with?(")")
      depth = 0
      text.each_char_with_index do |c, i|
        if c == '('
          depth += 1
        elsif c == ')'
          depth -= 1
          return false if depth == 0 && i < text.size - 1
        end
      end
      depth == 0
    end

    # Servant type-level API operators. Double quotes only: Haskell's `'` is a
    # tick on promoted constructors (`'[JSON]`) and a primed identifier suffix,
    # never a string delimiter, so treating it as a quote would swallow the
    # rest of every `Get '[JSON] X`. `<>` are deliberately NOT counted as a
    # nest kind even though `:<|>` contains both: Haskell writes no angle
    # generics, and counting them would leave the separator's own `<` on the
    # depth counter and suppress every later split. Per-kind clamped counters
    # and `Empties::DropAll` are taken verbatim from the loop this replaces
    # (three independent `*_depth` variables, each `-= 1 if > 0`, and a final
    # `.map(&.strip).reject(&.empty?)`), both of which are observable on the
    # unbalanced fragments the recursive callers hand it.
    SPLIT_RULES = Noir::TopLevelSplit::Rules.new(
      nest: Noir::TopLevelSplit::Nest::Paren | Noir::TopLevelSplit::Nest::Bracket |
            Noir::TopLevelSplit::Nest::Brace,
      quotes: "\"",
      escape: Noir::TopLevelSplit::Escape::InQuotes,
      strip: true,
      empties: Noir::TopLevelSplit::Empties::DropAll,
      per_kind: true,
      clamp: true,
    )

    # This is the hottest splitter in the file -- called (and recursed into,
    # via flatten_route_segments/distribute_route) on expanded Servant API
    # bodies that can run up to MAX_EXPANSION_BYTES. The hand-rolled loop this
    # replaces materialized `input.chars` up front purely to dodge the O(n^2)
    # that per-character `String#[](Int)` costs on non-ASCII input;
    # `Noir::TopLevelSplit` is forward-only and needs neither the array nor the
    # random access.
    private def split_top_level(input : String, separator : String) : Array(String)
      Noir::TopLevelSplit.split(input, separator, SPLIT_RULES)
    end
  end
end
