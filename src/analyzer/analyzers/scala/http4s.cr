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

    INSTANCE_DECL_RE = /(?:new\s+)?([A-Z]\w*)/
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
      mounts = Hash(String, String).new
      Noir::ScalaSyntax.parse(content) do |root|
        instances = Hash(String, String).new
        root.each("val_definition", "var_definition") do |node|
          name = node.field("pattern").try(&.text) || next
          value = node.field("value").try(&.text) || next
          if match = value.match(INSTANCE_DECL_RE)
            instances[name] ||= match[1]
          end
        end
        root.each("infix_expression") do |node|
          next unless node.operator == "->"
          prefix = node.field("left") || next
          next unless prefix.kind == "string" && prefix.text.starts_with?(%("/))
          target = node.field("right").try(&.function) || next
          member = target.field("field").try(&.text)
          receiver = target.field("value").try(&.text) || target.text
          key = member ? "#{instances[receiver]? || receiver}.#{member}" : receiver
          mounts[key] ||= prefix.text[1...-1]
        end
      end
      mounts
    end

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      extract_routes_from_content(path, content, callees_needed?)
    end

    private def query_matcher_keys(content : String) : Hash(String, String)
      keys = Hash(String, String).new
      Noir::ScalaLexer.new(content).code.join.scan(QUERY_MATCHER_DECL_RE) { |m| keys[m[1]] = m[2] }
      keys
    end

    private def extract_routes_from_content(path : String, content : String, include_callee : Bool) : Array(Endpoint)
      return [] of Endpoint unless content.includes?("case") && content.includes?("->") && content.includes?("Root")

      endpoints = [] of Endpoint
      # This file's own declarations win over the project-wide index.
      local_keys = @local_query_matcher_keys[path]? || (content.includes?("QueryParam") ? query_matcher_keys(content) : Hash(String, String).new)
      matcher_keys = (@query_matcher_keys[configured_base_for(path)]? || Hash(String, String).new).merge(local_keys)

      local_mounts = qualified_mounts(content)
      mounts = @qualified_mounts[configured_base_for(path)]? || local_mounts
      Noir::ScalaSyntax.parse(content) do |root|
        root.each("case_clause") do |clause|
          pattern = clause.field("pattern") || next
          header = "case #{Noir::ScalaLexer.new(pattern.text).code.join.gsub(/\s+/, " ")}"
          if data = parse_case_header(header, matcher_keys)
            methods, segments, path_params, query_params, binding_name = data
            route_name = clause.binding
            owner = clause.ancestor("object_definition", "class_definition", "trait_definition").try(&.field("name")).try(&.text)
            prefix = route_name && (mounts["#{owner}.#{route_name}"]? || local_mounts[route_name]?)
            full_path = build_full_path(segments, prefix)
            body = clause.field("body")
            body_text = body ? content.byte_slice(body.start, clause.stop - body.start) : ""
            i = clause.row
            body_type : String? = nil
            form_keys = body && binding_name && body_text.includes?("UrlForm") ? url_form_keys(body, binding_name) : [] of String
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

              form_keys.each { |key| endpoint.push_param(Param.new(key, "", "form")) }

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
        end
      end
      endpoints
    end

    # req.decode[UrlForm] { form => form.values.get("field") }
    # Bind both the request and the decoded value to their own scopes.
    private def url_form_keys(body : Noir::ScalaSyntax, request : String) : Array(String)
      keys = [] of String
      body.each_call do |decode|
        next unless decode.name == "decode" && decode.function.field("value").try(&.text) == request
        generic = decode.field("function") || next
        next unless generic.kind == "generic_function" && generic.children.last?.try(&.text) == "[UrlForm]"
        param = decode.lambda_params.first? || next
        block = decode.body || next
        block.each_call do |read|
          next unless read.name == "get"
          receiver = read.function.field("value") || next
          next unless receiver.field("field").try(&.text) == "values" && receiver.field("value").try(&.text) == param
          lambda = read.ancestor("lambda_expression") || next
          next unless lambda.start == block.children.first?.try(&.start)
          read.args.first?.try(&.string_value).try { |key| keys << key }
        end
      end
      keys.uniq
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
  end
end
