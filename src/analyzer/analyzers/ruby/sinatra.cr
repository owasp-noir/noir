require "../../engines/ruby_engine"
require "../../../utils/call_fold"
require "../../../utils/jvm_delimiter"
require "../../../utils/top_level_split"

module Analyzer::Ruby
  class Sinatra < RubyEngine
    analyzer_for "ruby_sinatra"

    def analyze
      include_callee = callees_needed?
      rack_mounts = build_rack_mounts

      parallel_file_scan do |path|
        next unless path.ends_with?(".rb") || path.ends_with?(".ru")
        next if ruby_non_production_path?(path)
        content = ruby_source(path)
        next unless ruby_sinatra_route_candidate?(content)
        # `get "/books", to: "books.index"` inside a Rails or Hanami route
        # table is the same line as a Sinatra route to a line-based matcher.
        # Sinatra has no `config/routes.rb` convention of its own, so a file
        # that is unmistakably one of theirs is never also a Sinatra app —
        # pre-fix this read Rails' and Hanami's route tables as Sinatra
        # routes, interpolations and all (`GET /#{ENV.fetch(`).
        next if rails_router_source?(content) || hanami_router_source?(content)
        lines = content.each_line.to_a
        # Params are read off a folded view, so a wrapped `params.fetch(`
        # / `:q` / `)` reads like the one-line form.
        param_lines = Noir::CallFold.fold(lines) do |l|
          l.valid_encoding? ? Noir::RubyCalleeExtractor.strip_comment(l, preserve_strings: true) : ""
        end
        active_route_endpoints = [] of Endpoint
        active_route_depth = nil.as(Int32?)
        prefix_stack = [] of NamedTuple(depth: Int32, path: String)
        mount_prefix = ""
        depth = 0
        json_body = RubyJsonBody.new
        lines.each_with_index do |line, index|
          next unless line.valid_encoding?
          # Skip Ruby comment lines — `sinatra-contrib/lib/sinatra/
          # namespace.rb` and similar library sources keep DSL
          # examples (`#     get '/dashboard' do`) inside RDoc
          # comments. They look identical to real route
          # registrations to the line-based matcher.
          stripped = Noir::RubyCalleeExtractor.strip_comment(line, preserve_strings: true).strip
          next if stripped.empty? || stripped.starts_with?('#')

          line_delta = sinatra_depth_delta(line)

          # A modular app's routes live under whatever `config.ru` maps
          # its class to.
          if !rack_mounts.empty? && (cm = stripped.match(RACK_CLASS_DEF_RE))
            mount_prefix = rack_mount_prefix(rack_mounts, path, cm[1]) || mount_prefix
          end

          if ns = stripped.match(/^namespace\s*\(?\s*['"]([^'"]+)['"]\s*\)?\s*(?:do\b|\{)/)
            prefix_stack << {depth: depth + 1, path: ns[1]}
          end

          route_endpoints = line_to_endpoints(stripped)
          unless route_endpoints.empty?
            # A body parsed in an earlier route is not this route's body.
            json_body = RubyJsonBody.new
            route_endpoints.each do |endpoint|
              endpoint.url = sinatra_prefixed_path(prefix_stack, endpoint.url, mount_prefix)
              details = Details.new(PathInfo.new(path, index + 1))
              endpoint.details = details
              attach_do_block_callees(endpoint, lines, index, path) if include_callee
              @result << endpoint
            end

            if line_delta > 0
              active_route_endpoints = route_endpoints
              active_route_depth = depth + 1
            else
              active_route_endpoints = [] of Endpoint
              active_route_depth = nil
            end
          end

          target_endpoints = if route_endpoints.empty?
                               if (route_depth = active_route_depth) && !active_route_endpoints.empty? && depth >= route_depth
                                 active_route_endpoints
                               else
                                 [] of Endpoint
                               end
                             else
                               route_endpoints
                             end

          unless target_endpoints.empty?
            params = line_to_params(param_lines[index].lstrip)
            params.concat ruby_json_body_params(param_lines[index], json_body)
            target_endpoints.each do |endpoint|
              params.each { |param| endpoint.push_param(param) }
            end
          end

          depth += line_delta
          while !prefix_stack.empty? && prefix_stack.last[:depth] > depth
            prefix_stack.pop
          end
          if (route_depth = active_route_depth) && depth < route_depth
            active_route_endpoints = [] of Endpoint
            active_route_depth = nil
          end
        end
      end

      @result
    end

    # One `config.ru` mapping: the class it runs and the path it is mapped
    # at, scoped to the rackup file's directory tree.
    record RackMount, root : String, klass : String, prefix : String

    RACK_MAP_RE       = /^map\s*\(?\s*['"]([^'"]*)['"]\s*\)?\s*(?:do\b|\{)/
    RACK_RUN_RE       = /^run\s*\(?\s*(?:::)?([A-Z][\w:]*)\s*\)?\s*$/
    RACK_URLMAP_RE    = /Rack::URLMap\.new\s*\(([^)]*)\)/m
    RACK_URLMAP_PAIR  = /['"]([^'"]*)['"]\s*=>\s*(?:::)?([A-Z][\w:]*)/
    RACK_CLASS_DEF_RE = /^class\s+(?:::)?([A-Z][\w:]*)/
    # The `run` of a one-line `map('/users') { run UsersController }`.
    RACK_INLINE_RUN_RE = /\brun\s*\(?\s*(?:::)?([A-Z][\w:]*)/

    # `map "/api/v1" do run Api end` and `run Rack::URLMap.new("/x" => App)`
    # in every rackup file. Class names compare on their last `::` segment.
    # The prefix extends from the class declaration to the next mapped class or the end of the file.
    private def build_rack_mounts : Array(RackMount)
      mounts = [] of RackMount
      get_files_by_extension(".ru").each do |path|
        content = ruby_source(path)
        next unless content.includes?("map") || content.includes?("URLMap")
        root = File.dirname(path)
        maps = [] of NamedTuple(depth: Int32, path: String)
        depth = 0
        content.each_line do |line|
          stripped = Noir::RubyCalleeExtractor.strip_comment(line, preserve_strings: true).strip
          if mm = stripped.match(RACK_MAP_RE)
            maps << {depth: depth + 1, path: mm[1]}
            rm = mm.post_match.match(RACK_INLINE_RUN_RE)
          else
            rm = stripped.match(RACK_RUN_RE)
          end
          if rm
            prefix = sinatra_prefixed_path(maps, "")
            mounts << RackMount.new(root, rm[1].split("::").last, prefix) unless prefix == "/"
          end
          depth += sinatra_depth_delta(line)
          while !maps.empty? && maps.last[:depth] > depth
            maps.pop
          end
        end
        urlmap_source = content.lines.map do |raw_line|
          Noir::RubyCalleeExtractor.strip_comment(raw_line, preserve_strings: true)
        end.join("\n")
        urlmap_source.scan(RACK_URLMAP_RE) do |um|
          next unless ruby_code_position?(urlmap_source, um.byte_begin(0))

          um[1].scan(RACK_URLMAP_PAIR) do |pair|
            prefix = sinatra_prefixed_path([] of NamedTuple(depth: Int32, path: String), pair[1])
            mounts << RackMount.new(root, pair[2].split("::").last, prefix) unless prefix == "/"
          end
        end
      end
      mounts
    end

    # nil for a class no rackup file maps (a nested helper class keeps the
    # enclosing app's prefix).
    private def rack_mount_prefix(mounts : Array(RackMount), path : String, klass : String) : String?
      name = klass.split("::").last
      mounts.find { |m| m.klass == name && path.starts_with?("#{m.root}/") }.try(&.prefix)
    end

    private def line_to_endpoints(content : String) : Array(Endpoint)
      route_endpoints = route_call_to_endpoints(content)
      return route_endpoints unless route_endpoints.empty?

      endpoint = line_to_endpoint(content)
      endpoint.method.empty? ? ([] of Endpoint) : [endpoint]
    end

    private def route_call_to_endpoints(content : String) : Array(Endpoint)
      leading = content.lstrip
      return [] of Endpoint unless leading.starts_with?("route")
      return [] of Endpoint if leading.size > 5 && (leading[5].alphanumeric? || leading[5] == '_')

      path = nil.as(String?)
      verb_source = leading
      leading.scan(/['"]([^'"]+)['"]/) do |m|
        candidate = m[1]
        if candidate.starts_with?("/")
          path = candidate
          verb_source = leading[0, m.begin(0) || 0]
          break
        end
      end
      if path.nil? && (regex = sinatra_route_regex(leading))
        regex_path = sinatra_regex_pattern_path(normalize_ruby_interpolation(regex[0]))
        path = regex_path if regex_path.starts_with?('/')
        verb_source = leading[0, regex[1]]
      end
      return [] of Endpoint unless route_path = path

      verbs = [] of String
      verb_source.scan(/:(get|post|put|patch|delete|head|options)\b/i) do |m|
        verbs << m[1].upcase
      end
      verb_source.scan(/['"](GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)['"]/i) do |m|
        verbs << m[1].upcase
      end
      verbs.concat(sinatra_percent_verbs(verb_source))

      verbs.uniq.map { |verb| Endpoint.new(route_path, verb) }
    end

    # Sinatra also accepts regexp patterns through `route :get, %r{/posts/(?<slug>...)}`.
    # Named captures are exposed as path placeholders so the route remains
    # useful to callers that cannot execute Ruby regexes.
    # `%r` accepts any Ruby percent-literal delimiter, with paired delimiters
    # nesting. The shared reader also keeps escaped closers and braces inside
    # regexp character classes from truncating the route.
    private def sinatra_route_regex(source : String) : Tuple(String, Int32)?
      offset = 0
      while marker = source.byte_index("%r", offset)
        if ruby_code_position?(source, marker) && (literal = ruby_percent_literal_body(source, marker, 'r'))
          return {literal[0], marker}
        end
        offset = marker + 2
      end
      nil
    end

    # Map Ruby regexp captures to URL placeholders without letting nested
    # groups or parentheses inside character classes corrupt the path. A
    # capturing group contributes one route segment; non-capturing and
    # lookaround groups remain intact and any captures inside them are read.
    private def sinatra_regex_pattern_path(pattern : String) : String
      capture_index = 0
      copy_from = 0
      index = 0
      escaped = false
      in_character_class = false
      path = String.build do |io|
        while index < pattern.bytesize
          byte = pattern.byte_at(index)
          if escaped
            escaped = false
          elsif byte == '\\'.ord
            escaped = true
          elsif in_character_class
            in_character_class = false if byte == ']'.ord
          elsif byte == '['.ord
            in_character_class = true
          elsif byte == '('.ord
            if name = sinatra_regex_capture_name(pattern, index)
              if close = sinatra_regex_group_close(pattern, index)
                io << pattern.byte_slice(copy_from, index - copy_from)
                io << ':' << name
                index = close + 1
                copy_from = index
                next
              end
            elsif !sinatra_regex_group_non_capturing?(pattern, index)
              if close = sinatra_regex_group_close(pattern, index)
                capture_index += 1
                io << pattern.byte_slice(copy_from, index - copy_from)
                io << ":param#{capture_index}"
                index = close + 1
                copy_from = index
                next
              end
            end
          end
          index += 1
        end
        io << pattern.byte_slice(copy_from, pattern.bytesize - copy_from)
      end
      path = path.gsub("\\/", "/").lchop("\\A").lchop("^")
      if path.ends_with?("\\z") || path.ends_with?("\\Z")
        path = path.byte_slice(0, path.bytesize - 2) if sinatra_regex_backslashes_before(path, path.bytesize - 1).odd?
      end
      if path.ends_with?('$')
        path = path.byte_slice(0, path.bytesize - 1) if sinatra_regex_backslashes_before(path, path.bytesize - 1).even?
      end
      path
    end

    private def sinatra_regex_backslashes_before(pattern : String, index : Int32) : Int32
      count = 0
      cursor = index - 1
      while cursor >= 0 && pattern.byte_at(cursor) == '\\'.ord
        count += 1
        cursor -= 1
      end
      count
    end

    private def sinatra_regex_group_close(pattern : String, open_index : Int32) : Int32?
      depth = 0
      escaped = false
      in_character_class = false
      index = open_index
      while index < pattern.bytesize
        byte = pattern.byte_at(index)
        if escaped
          escaped = false
        elsif byte == '\\'.ord
          escaped = true
        elsif in_character_class
          in_character_class = false if byte == ']'.ord
        elsif byte == '['.ord
          in_character_class = true
        elsif byte == '('.ord
          depth += 1
        elsif byte == ')'.ord
          depth -= 1
          return index if depth == 0
        end
        index += 1
      end
      nil
    end

    private def sinatra_regex_capture_name(pattern : String, open_index : Int32) : String?
      return if open_index + 3 >= pattern.bytesize || pattern.byte_at(open_index + 1) != '?'.ord

      name_start = case pattern.byte_at(open_index + 2)
                   when '<'.ord, '\''.ord then open_index + 3
                   else                        return
                   end
      name_end = name_start
      while name_end < pattern.bytesize
        byte = pattern.byte_at(name_end)
        break if byte == '>'.ord || byte == '\''.ord
        return unless byte.unsafe_chr.ascii_alphanumeric? || byte == '_'.ord
        name_end += 1
      end
      return if name_end == name_start || name_end >= pattern.bytesize
      expected_close = pattern.byte_at(open_index + 2) == '<'.ord ? '>'.ord : '\''.ord
      return unless pattern.byte_at(name_end) == expected_close
      pattern.byte_slice(name_start, name_end - name_start)
    end

    private def sinatra_regex_group_non_capturing?(pattern : String, open_index : Int32) : Bool
      open_index + 1 < pattern.bytesize && pattern.byte_at(open_index + 1) == '?'.ord
    end

    private def sinatra_percent_verbs(source : String) : Array(String)
      verbs = [] of String
      offset = 0
      while marker = source.byte_index('%', offset)
        kind = marker + 1 < source.bytesize ? source.byte_at(marker + 1).unsafe_chr : '\0'
        if kind.in?('i', 'w') && ruby_code_position?(source, marker) && (literal = ruby_percent_literal_body(source, marker, kind))
          literal[0].split(/\s+/).each do |verb|
            normalized = verb.strip.lchop(":").upcase
            verbs << normalized if HTTP_VERBS.includes?(normalized.downcase)
          end
          offset = literal[1] + 1
        else
          offset = marker + 1
        end
      end
      verbs
    end

    # `params[:splat]` (the `*` wildcard matches) and `params[:captures]`
    # (regex route captures) are Sinatra's framework bindings for the
    # route pattern itself, not user-supplied query fields — the `*`/regex
    # segment is already modeled in the URL.
    SINATRA_RESERVED_PARAMS = Set{"splat", "captures"}

    private def line_to_params(content : String) : Array(Param)
      params = [] of Param

      # Every pattern below is a subscript read (`...[ ... ]`) except
      # `params.fetch(...)`. A line carrying neither a `[` nor `fetch` cannot
      # match any of the six regexes, so skip them wholesale — this runs on
      # every line of every `.rb` file the whole-tree Sinatra scan walks.
      return params unless content.includes?('[') || content.includes?("fetch")

      content.scan(/param\[\s*(?::(\w+)|['"]([^'"]+)['"])\s*\]/) do |m|
        next unless ruby_code_position?(content, m.byte_begin(0))

        name = (m[1]? || m[2]?).to_s.strip
        params << Param.new(name, "", "query") unless name.empty? || SINATRA_RESERVED_PARAMS.includes?(name)
      end

      content.scan(/params\[\s*(?::(\w+)|['"]([^'"]+)['"])\s*\]/) do |m|
        next unless ruby_code_position?(content, m.byte_begin(0))

        name = (m[1]? || m[2]?).to_s.strip
        params << Param.new(name, "", "query") unless name.empty? || SINATRA_RESERVED_PARAMS.includes?(name)
      end

      content.scan(/params\.fetch\s*\(\s*(?::(\w+)|['"]([^'"]+)['"])/) do |m|
        next unless ruby_code_position?(content, m.byte_begin(0))

        name = (m[1]? || m[2]?).to_s.strip
        params << Param.new(name, "", "query") unless name.empty?
      end

      each_rack_env_header(content) do |name|
        params << Param.new(name, "", "header")
      end

      content.scan(/headers\[\s*(?::(\w+)|['"]([^'"]+)['"])\s*\]/) do |m|
        next unless ruby_code_position?(content, m.byte_begin(0))

        name = (m[1]? || m[2]?).to_s.strip
        params << Param.new(name, "", "header") unless name.empty?
      end

      content.scan(/cookies\[\s*(?::(\w+)|['"]([^'"]+)['"])\s*\]/) do |m|
        next unless ruby_code_position?(content, m.byte_begin(0))

        name = (m[1]? || m[2]?).to_s.strip
        params << Param.new(name, "", "cookie") unless name.empty?
      end

      params
    end

    private def sinatra_prefixed_path(prefix_stack : Array(NamedTuple(depth: Int32, path: String)), path : String, mount_prefix : String = "") : String
      parts = [] of String
      parts.concat(Noir::URLPath.trimmed_segments(mount_prefix))
      prefix_stack.each { |entry| parts.concat(Noir::URLPath.trimmed_segments(entry[:path])) }
      parts.concat(Noir::URLPath.trimmed_segments(path))
      parts.empty? ? "/" : "/#{parts.join("/")}"
    end

    # Net change in block nesting contributed by a single line. Unlike a
    # naive `{`/`do` open vs `}`/`end` close tally, this:
    #   * blanks string interiors first, so `#{...}` interpolation and
    #     any DSL keyword that merely appears inside a string literal
    #     never skew the count;
    #   * credits statement-position keyword blocks (`if`, `unless`,
    #     `case`, `begin`, `while`, `until`, `for`, `class`, `module`,
    #     `def`) with the `+1` their matching `end` will later subtract.
    # The previous open/close split counted every `end` as a close while
    # ignoring the `if`/`case`/… that opened it. A single multi-line `if`
    # inside a route body therefore popped the surrounding `namespace`
    # prefix early — gollum dropped `/gollum` from ~17 real routes
    # (`/gollum/last_commit_info` surfaced as `/last_commit_info`). Modifier
    # forms (`forbid unless x`, `return if y`) sit mid-line, never at a
    # statement boundary, so they are correctly left uncounted.
    # One `end` (-1) is the only closer; `do` (+1) and any statement-position
    # keyword block (+1) are the openers. The three matchers are folded into a
    # single ordered-alternation scan so each line takes one regex pass instead
    # of three — this is the hottest per-line call in the whole-tree scan. The
    # `\bend\b`/`\bdo\b` alternatives capture exactly "end"/"do"; the keyword
    # alternative captures its `;`/leading-space prefix too, so the closer is
    # identified by an exact-string test and everything else is an opener.
    SINATRA_DEPTH_TOKEN_RE = /\bend\b|\bdo\b|(?:^|;)\s*(?:if|unless|case|begin|while|until|for|class|module|def)\b/

    private def sinatra_depth_delta(line : String) : Int32
      structure = Noir::RubyCalleeExtractor.strip_comment(line, preserve_strings: false)
      delta = structure.count('{') - structure.count('}')
      structure.scan(SINATRA_DEPTH_TOKEN_RE) do |m|
        delta += m[0] == "end" ? -1 : 1
      end
      delta
    end
  end
end
