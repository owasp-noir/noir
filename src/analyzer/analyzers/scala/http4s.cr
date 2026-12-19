require "../../engines/scala_engine"

module Analyzer::Scala
  class Http4s < ScalaEngine
    analyzer_for "scala_http4s"

    HTTP_METHODS = %w[CONNECT DELETE GET HEAD OPTIONS PATCH POST PUT TRACE]

    # Crystal recompiles an interpolated regex literal on every evaluation
    # (a full PCRE2 JIT compile); the body-type matcher interpolates a
    # discovered binding name, so memoize it per name instead.
    @body_as_regexes = Hash(String, Regex).new

    # `object Name extends QueryParamDecoderMatcher[String]("name")` — the
    # query key is the constructor argument, not the pattern's binding.
    QUERY_MATCHER_DECL_RE = /\bobject\s+(\w+)\s+extends\s+\w*QueryParam\w*Matcher\s*(?:\[[^(]*\])?\s*\(\s*"([^"]+)"\s*\)/

    # Matcher object name => query key, per configured base. Matchers are
    # commonly declared in a shared file, so collect them before the
    # (parallel) per-file scan.
    @query_matcher_keys = Hash(String, Hash(String, String)).new
    @local_query_matcher_keys = Hash(String, Hash(String, String)).new

    # `"/p" -> Owner.member(...)` / `"/p" -> inst.member` (with `val inst =
    # new Owner(...)` beside it) mounts, keyed `Owner.member`, per configured
    # base: the routes and the `Router` usually live in different files.
    QUALIFIED_MOUNT_RE = /"(\/[^"]*)"\s*->\s*([A-Za-z_]\w*)\.([A-Za-z_]\w*)/
    INSTANCE_DECL_RE   = /(?<![.\w])(?:val|var|lazy\s+val)\s+(\w+)\s*(?::\s*[\w\[\], ]+)?=\s*(?:new\s+)?([A-Z]\w*)/
    TYPE_DECL_RE       = /(?<![.\w])(?:object|class|trait)\s+([A-Z]\w*)/
    @qualified_mounts = Hash(String, Hash(String, String)).new

    def analyze
      @local_query_matcher_keys.clear
      @query_matcher_keys.clear
      @qualified_mounts.clear
      scan_target_files.each do |path|
        content = read_file_content(path)
        if content.includes?("QueryParam")
          local_keys = query_matcher_keys(content)
          @local_query_matcher_keys[path] = local_keys
          keys = @query_matcher_keys[configured_base_for(path)] ||= Hash(String, String).new
          local_keys.each { |name, key| keys[name] ||= key }
        end
        if content.includes?("->") && content.includes?("Router")
          mounts = @qualified_mounts[configured_base_for(path)] ||= Hash(String, String).new
          qualified_mounts(content).each { |key, prefix| mounts[key] ||= prefix }
        end
      end
      super
    end

    private def qualified_mounts(content : String) : Hash(String, String)
      code = scala_code_lines(content).join('\n')
      instances = Hash(String, String).new
      code.scan(INSTANCE_DECL_RE) { |m| instances[m[1]] ||= m[2] }
      mounts = Hash(String, String).new
      code.scan(QUALIFIED_MOUNT_RE) do |m|
        owner = instances[m[2]]? || m[2]
        mounts["#{owner}.#{m[3]}"] ||= m[1]
      end
      mounts
    end

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      extract_routes_from_content(path, content, callees_needed?)
    end

    private def query_matcher_keys(content : String) : Hash(String, String)
      keys = Hash(String, String).new
      scala_code_lines(content).join('\n').scan(QUERY_MATCHER_DECL_RE) { |m| keys[m[1]] = m[2] }
      keys
    end

    private def extract_routes_from_content(path : String, content : String, include_callee : Bool) : Array(Endpoint)
      # The parser only accepts same-line `case ... -> Root` headers. Avoid
      # building masked line views when the raw source has no route shape.
      return [] of Endpoint unless content.includes?("case ") && content.includes?("->") && content.includes?("Root")

      endpoints = [] of Endpoint
      lexer = scala_lexer(content)
      lines = content.split('\n')
      code_lines = lexer.code_lines
      masked_lines = lexer.masked_lines
      # This file's own declarations win over the project-wide index.
      local_keys = @local_query_matcher_keys[path]? || (content.includes?("QueryParam") ? query_matcher_keys(content) : Hash(String, String).new)
      matcher_keys = (@query_matcher_keys[configured_base_for(path)]? || Hash(String, String).new).merge(local_keys)

      routes_names = collect_routes_bindings(code_lines)
      mount_prefixes = collect_mount_prefixes(code_lines, routes_names)
      qualified = @qualified_mounts[configured_base_for(path)]?
      declared_types = [] of String

      current_prefix : String? = nil
      pending_def_name : String? = nil

      i = 0
      while i < lines.size
        stripped = code_lines[i]? || ""
        trimmed = stripped.strip

        # The routes value/def header and the `HttpRoutes.of`/`AuthedRoutes.of`
        # builder may sit on different lines (and the builder may be wrapped, as
        # in `def authRoutes = basicAuth(AuthedRoutes.of { … })`), so remember
        # the most recent binding name and attach it when the builder appears.
        stripped.scan(TYPE_DECL_RE) { |m| declared_types << m[1] } if qualified
        if dm = stripped.match(/(?<![.\w])(?:val|def|lazy\s+val)\s+(\w+)\b/)
          pending_def_name = dm[1]
        end
        if (routes_name = pending_def_name) && stripped.matches?(/(?:HttpRoutes|AuthedRoutes)\.of\b/)
          current_prefix = mount_prefixes[routes_name]? || qualified.try { |index| qualified_prefix(index, declared_types, routes_name) }
        end

        if case_line?(trimmed)
          header, end_index = collect_case_header(lines, code_lines, i)
          if data = parse_case_header(header, matcher_keys)
            methods, segments, path_params, query_params, binding_name = data
            full_path = build_full_path(segments, current_prefix)
            body_text = extract_case_body(lines, code_lines, masked_lines, end_index)
            body_type : String? = nil
            if binding_name
              body_as_regex = @body_as_regexes[binding_name] ||= /#{Regex.escape(binding_name)}\s*\.\s*as\s*\[\s*([^\]\s]+)\s*\]/
              if body_match = body_text.match(body_as_regex)
                body_type = body_match[1]
              end
            end

            methods.each do |method|
              endpoint = Endpoint.new(full_path, method, [] of Param, Details.new(PathInfo.new(path, i + 1)))

              path_params.each do |name|
                endpoint.push_param(Param.new(name, "", "path"))
              end

              query_params.each do |name|
                endpoint.push_param(Param.new(name, "", "query"))
              end

              if body_type
                endpoint.push_param(Param.new("body", body_type, "json"))
              end

              if include_callee && !body_text.empty?
                callees = Noir::ScalaCalleeExtractor.callees_for_body(body_text, path, i + 1)
                attach_scala_callees(endpoint, callees)
              end

              endpoints << endpoint
            end
          end

          i = end_index + 1
          next
        end

        i += 1
      end

      endpoints
    end

    private def case_line?(trimmed : String) : Bool
      return false unless trimmed.starts_with?("case ")
      return false unless trimmed.includes?("->")
      !!(trimmed =~ /->\s*Root\b/)
    end

    # Join continuation lines until we find the `=>` that ends the case pattern.
    private def collect_case_header(lines : Array(String), code_lines : Array(String), start : Int32) : Tuple(String, Int32)
      buffer = String.build do |io|
        idx = start
        while idx < lines.size
          stripped = code_lines[idx]? || ""
          io << stripped
          io << ' '
          if stripped.includes?("=>")
            return {buffer_to_header(io.to_s), idx}
          end
          idx += 1
        end
      end
      {buffer_to_header(buffer), lines.size - 1}
    end

    private def buffer_to_header(text : String) : String
      arrow = text.index("=>")
      arrow ? text[0...arrow] : text
    end

    # Parse a joined case header like:
    #   case req @ POST -> Root / "users" / IntVar(id) :? FooMatcher(foo) +& BarMatcher(bar)
    # Returns: methods (1+ for union `GET | POST`), path segments,
    # path params, query params, binding name (or nil).
    private def parse_case_header(header : String, matcher_keys : Hash(String, String))
      cleaned = header.strip
      return unless cleaned.starts_with?("case ")
      body = cleaned[("case ".size)..].strip

      binding_name : String? = nil
      if at_match = body.match(/^(\w+)\s*@\s*/)
        binding_name = at_match[1]
        body = body[at_match[0].size..]
      end

      method_match = body.match(/^(?:\(\s*)?([A-Z]+(?:\s*\|\s*[A-Z]+)*|_)(?:\s*\))?\s*->\s*Root\b/)
      return unless method_match
      methods = if method_match[1] == "_"
                  ["ANY"]
                else
                  method_match[1].split('|').map(&.strip).select { |m| HTTP_METHODS.includes?(m) }
                end
      return if methods.empty?

      remainder = body[method_match[0].size..].strip
      # AuthedRoutes patterns end with `as <user>` — drop it so the trailing
      # binding isn't mistaken for a path segment.
      remainder = remainder.sub(/\s+as\s+\w+\s*$/, "")

      path_part = remainder
      query_part = ""
      if qidx = remainder.index(":?")
        path_part = remainder[0...qidx]
        query_part = remainder[(qidx + 2)..]
      end

      segments, path_params = parse_segments(path_part)
      query_params = parse_query_matchers(query_part, matcher_keys)

      {methods, segments, path_params, query_params, binding_name}
    end

    private def parse_segments(path_part : String) : Tuple(Array(String), Array(String))
      segments = [] of String
      path_params = [] of String

      tokens = path_part.split('/').map(&.strip).reject(&.empty?)
      tokens.each do |tok|
        if literal_match = tok.match(/^"([^"]+)"$/)
          segments << literal_match[1]
        elsif var_match = tok.match(/^\w*Var\s*\(\s*(\w+)\s*\)$/)
          name = var_match[1]
          segments << "{#{name}}"
          path_params << name
        elsif extractor_match = tok.match(/^[A-Z]\w*\s*\(\s*(\w+)\s*\)$/)
          name = extractor_match[1]
          segments << "{#{name}}"
          path_params << name
        elsif ident_match = tok.match(/^[a-z_]\w*$/)
          name = ident_match[0]
          segments << "{#{name}}"
          path_params << name
        end
      end

      {segments, path_params}
    end

    private def parse_query_matchers(query_part : String, matcher_keys : Hash(String, String)) : Array(String)
      params = [] of String
      return params if query_part.empty?

      query_part.scan(/(\w+)\s*\(\s*(\w+)\s*\)/) do |m|
        matcher = m[1]
        # A declared matcher carries its real key; an undeclared one (defined
        # in a dependency) falls back to the binding name.
        name = matcher_keys[matcher]?
        unless name
          next unless matcher.ends_with?("Matcher") || matcher.includes?("QueryParam")
          name = m[2]
        end
        params << name unless params.includes?(name)
      end

      params
    end

    # `Owner.name` mounted anywhere in the base. The nearest type declared
    # above the binding is tried first; a `case class` in between only costs
    # one miss.
    private def qualified_prefix(index : Hash(String, String), declared_types : Array(String), name : String) : String?
      declared_types.reverse_each do |owner|
        if prefix = index["#{owner}.#{name}"]?
          return prefix
        end
      end
      nil
    end

    private def build_full_path(segments : Array(String), prefix : String?) : String
      route_path = segments.empty? ? "/" : "/" + segments.join("/")
      if prefix
        normalized = "#{prefix.rstrip('/')}#{route_path == "/" ? "" : route_path}"
        normalized = "/" if normalized.empty?
        normalized = "/#{normalized}" unless normalized.starts_with?("/")
        return normalized.gsub(%r{/+}, "/")
      end
      route_path
    end

    private def collect_routes_bindings(code_lines : Array(String)) : Set(String)
      names = Set(String).new
      pending : String? = nil
      code_lines.each do |line|
        if dm = line.match(/(?<![.\w])(?:val|def|lazy\s+val)\s+(\w+)\b/)
          pending = dm[1]
        end
        if pending && line.matches?(/(?:HttpRoutes|AuthedRoutes)\.of\b/)
          names << pending
        end
      end
      names
    end

    private def collect_mount_prefixes(code_lines : Array(String), routes_names : Set(String)) : Hash(String, String)
      prefixes = {} of String => String
      # Scan the (already-computed) code-masked view so a `"/x" -> name` that
      # lives inside a `"""…"""` doc or a `/* … */` comment can't register a
      # phantom prefix.
      code_lines.join('\n').scan(/"(\/[^"]*)"\s*->\s*(\w+)/) do |m|
        prefix = m[1]
        name = m[2]
        next unless routes_names.includes?(name)
        prefixes[name] = prefix unless prefixes.has_key?(name)
      end
      prefixes
    end

    # Pull case body text from the line after the `=>` until the next `case ` at the same level
    # or the close of the enclosing brace. Used for body-type and callee extraction.
    private def extract_case_body(lines : Array(String), code_lines : Array(String), masked_lines : Array(String), header_end_index : Int32) : String
      body_lines = [] of String
      brace_depth = 0

      tail = lines[header_end_index]? || ""
      if arrow = tail.index("=>")
        inline = tail[(arrow + 2)..]
        body_lines << inline
        inline_struct = (masked_lines[header_end_index]? || "")[(arrow + 2)..]? || ""
        brace_depth += inline_struct.count('{') - inline_struct.count('}')
      end

      idx = header_end_index + 1
      while idx < lines.size
        line = lines[idx]
        masked = masked_lines[idx]? || ""
        trimmed_masked = masked.strip

        if brace_depth <= 0 && (trimmed_masked.starts_with?("case ") || trimmed_masked == "}")
          break
        end

        body_lines << line
        brace_depth += masked.count('{') - masked.count('}')
        break if brace_depth < 0
        idx += 1
      end

      body_lines.join("\n")
    end
  end
end
