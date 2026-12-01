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
        json_body = SinatraJsonBody.new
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
            json_body = SinatraJsonBody.new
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
            params.concat json_body_params(param_lines[index], json_body)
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
    # ponytail: a mapped class's prefix applies from its `class` line to the
    # end of the file (or the next mapped class), not to its exact `end`;
    # good enough for one-app-per-file.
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
        content.scan(RACK_URLMAP_RE) do |um|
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
      return [] of Endpoint unless route_path = path

      verbs = [] of String
      verb_source.scan(/:(get|post|put|patch|delete|head|options)\b/i) do |m|
        verbs << m[1].upcase
      end
      verb_source.scan(/['"](GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)['"]/i) do |m|
        verbs << m[1].upcase
      end
      verb_source.scan(/%[iw][\[\(]([^\]\)]*)[\]\)]/) do |m|
        m[1].split(/\s+/).each do |verb|
          normalized = verb.strip.lchop(":").upcase
          verbs << normalized if HTTP_VERBS.includes?(normalized.downcase)
        end
      end

      verbs.uniq.map { |verb| Endpoint.new(route_path, verb) }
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
        name = (m[1]? || m[2]?).to_s.strip
        params << Param.new(name, "", "query") unless name.empty? || SINATRA_RESERVED_PARAMS.includes?(name)
      end

      content.scan(/params\[\s*(?::(\w+)|['"]([^'"]+)['"])\s*\]/) do |m|
        name = (m[1]? || m[2]?).to_s.strip
        params << Param.new(name, "", "query") unless name.empty? || SINATRA_RESERVED_PARAMS.includes?(name)
      end

      content.scan(/params\.fetch\s*\(\s*(?::(\w+)|['"]([^'"]+)['"])/) do |m|
        name = (m[1]? || m[2]?).to_s.strip
        params << Param.new(name, "", "query") unless name.empty?
      end

      each_rack_env_header(content) do |name|
        params << Param.new(name, "", "header")
      end

      content.scan(/headers\[\s*(?::(\w+)|['"]([^'"]+)['"])\s*\]/) do |m|
        name = (m[1]? || m[2]?).to_s.strip
        params << Param.new(name, "", "header") unless name.empty?
      end

      content.scan(/cookies\[\s*(?::(\w+)|['"]([^'"]+)['"])\s*\]/) do |m|
        name = (m[1]? || m[2]?).to_s.strip
        params << Param.new(name, "", "cookie") unless name.empty?
      end

      params
    end

    # Locals currently bound to the raw request body or its full JSON object.
    private class SinatraJsonBody
      getter raw = Set(String).new
      getter parsed = Set(String).new
    end

    JSON_BODY_ASSIGN_RE  = /(?<![\w.@$])([a-z_]\w*)\s*(\|\|=|=(?![=~>]))/
    JSON_BODY_RAW_RE     = /\Arequest\.body\.read\b(?:\(\s*\))?/
    JSON_BODY_PARSE_RE   = /(?<![\w.:])(?:::)?JSON\.parse!?\s*(\()\s*(request\.body\.read\b(?:\(\s*\))?|[a-z_]\w*)\s*(?=[,)])/
    JSON_BODY_KEY_RE     = /\A\s*(?:\[\s*(?::(\w+)|['"]([^'"]+)['"])\s*\]|\.(?:fetch|dig)\s*\(\s*(?::(\w+)|['"]([^'"]+)['"])\s*(?=[,)]))/
    JSON_BODY_RHS_END_RE = /\A\s*(?:\z|[})]|\b(?:end|if|unless)\b)/
    JSON_BODY_STATEMENTS = Noir::TopLevelSplit::Rules.new

    private def json_body_params(line : String, body : SinatraJsonBody) : Array(Param)
      params = [] of Param
      return params if body.raw.empty? && body.parsed.empty? && !line.includes?("JSON") && !line.includes?("request.body")

      statements = line.includes?(';') ? Noir::TopLevelSplit.split(line, ';', JSON_BODY_STATEMENTS) : [line]
      statements.each do |statement|
        masked = Noir::RubyCalleeExtractor.strip_comment(statement)
        assignment = JSON_BODY_ASSIGN_RE.match(masked)
        parsed_rhs = false

        # Record reads before updating the local: the right-hand side can
        # still read the old value, as in data = data['customer'].
        body.parsed.each do |var|
          next unless masked.includes?(var)
          masked.scan(/(?<![\w.@$])#{Regex.escape(var)}\b/) do |match|
            add_sinatra_json_key(params, statement[match.end(0)..])
          end
        end
        masked.scan(JSON_BODY_PARSE_RE) do |match|
          source = match[2]
          next unless source.starts_with?("request.body.read") || body.raw.includes?(source)
          next unless close = Noir::JvmDelimiter.find_matching_delimiter(masked, match.begin(1), '(', ')')
          add_sinatra_json_key(params, statement[(close + 1)..])
          if assignment && match.begin(0) >= assignment.end(0) && masked[assignment.end(0)...match.begin(0)].blank?
            parsed_rhs = masked[(close + 1)..].matches?(JSON_BODY_RHS_END_RE)
          end
        end

        next unless assignment
        name = assignment[1]
        next if assignment[2] == "||=" && (body.raw.includes?(name) || body.parsed.includes?(name))

        rhs = masked[assignment.end(0)..].lstrip
        raw = JSON_BODY_RAW_RE.match(rhs)
        body.raw.delete(name)
        body.parsed.delete(name)
        body.raw << name if raw && rhs[raw.end(0)..].matches?(JSON_BODY_RHS_END_RE)
        body.parsed << name if parsed_rhs
      end
      params
    end

    private def add_sinatra_json_key(params : Array(Param), suffix : String)
      if match = JSON_BODY_KEY_RE.match(suffix)
        name = (match[1]? || match[2]? || match[3]? || match[4]?).to_s
        params << Param.new(name, "", "json")
      end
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
