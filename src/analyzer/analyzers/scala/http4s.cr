require "../../engines/scala_engine"

module Analyzer::Scala
  class Http4s < ScalaEngine
    analyzer_for "scala_http4s"

    HTTP_METHODS = %w[CONNECT DELETE GET HEAD OPTIONS PATCH POST PUT TRACE]
    alias Syntax = Noir::ScalaSyntax
    alias Keys = Hash(String, String)

    # Keep only strings across parses. Local declarations take precedence
    # over shared matcher objects and qualified mounts in the same base.
    private record Index, matchers : Keys = Keys.new, mounts : Keys = Keys.new

    @bases = Hash(String, Index).new
    @files = Hash(String, Index).new

    def analyze
      @bases.clear
      @files.clear
      files = scan_target_files
      files.each do |path|
        isolating_file_errors(path) do
          source = read_file_content(path)
          next unless declarations?(source)
          Syntax.parse(source) do |root|
            local = @files[path] = index_file(root, source)
            shared = @bases[configured_base_for(path)] ||= Index.new
            local.matchers.each { |name, key| shared.matchers[name] ||= key }
            local.mounts.each { |key, prefix| shared.mounts[key] ||= prefix if key.includes?('.') }
          end
        end
      end
      ordered_scan_files(files) { |path| analyze_file(path) }.each { |routes| result.concat(routes) }
      result
    end

    private def declarations?(source : String) : Bool
      source.includes?("QueryParam") && source.includes?("extends") || (source.includes?("Router") && source.includes?("->"))
    end

    private def index_file(root : Syntax, content : String) : Index
      index = Index.new
      if content.includes?("QueryParam")
        root.each("object_definition") do |obj|
          parent = obj.field("extend") || next
          base = parent.field("type") || next
          name = (base.field("type") || base).text
          next unless name.matches?(/\w*QueryParam\w*Matcher\z/)
          key = parent.field("arguments").try(&.children.first?).try(&.literal_key) || next
          id = obj.field("name").try(&.text) || next
          index.matchers[id] = key
        end
      end
      collect_mounts(root, index.mounts) if content.includes?("Router")
      index
    end

    private def collect_mounts(root : Syntax, mounts : Keys)
      instances = Keys.new
      root.each("val_definition", "var_definition") do |node|
        value = node.field("value") || next
        next unless value.kind.in?("instance_expression", "call_expression")
        name = node.field("pattern").try(&.text) || next
        if match = value.function.text.match(/\A(?:new\s+)?(?:\w+\.)*([A-Z]\w*)/)
          instances[name] ||= match[1]
        end
      end
      root.each("call_expression") do |call|
        fn = call.function
        next unless fn.name == "Router" || (fn.name == "apply" && fn.receiver.try(&.name) == "Router")
        call.args.each do |node|
          next unless node.operator == "->"
          prefix = node.field("left").try(&.string_value) || next
          next unless prefix.starts_with?('/')
          target = node.field("right").try(&.function) || next
          key = if receiver = target.receiver.try(&.text)
                  "#{instances[receiver]? || receiver}.#{target.name}"
                else
                  target.text
                end
          mounts[key] ||= prefix
        end
      end
    end

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      return [] of Endpoint unless content.includes?("case") && content.includes?("->") && content.includes?("Root")

      endpoints = [] of Endpoint
      shared = @bases[configured_base_for(path)]?
      include_callee = callees_needed?
      Syntax.parse(content) do |root|
        local = @files[path]? || (index_file(root, content) if declarations?(content))
        root.each("case_clause") do |clause|
          pattern = clause.field("pattern") || next
          data = parse_case_header(pattern, local, shared) || next
          methods, segments, path_params, query_params, binding_name = data
          prefix = mount_for(clause, local, shared)
          full_path = build_full_path(segments, prefix)
          body = clause.field("body")
          body_type = nil
          form_keys = [] of String
          if body && binding_name
            clause.each_in_scope(binding_name, "generic_function") do |generic|
              next if generic.start < body.start
              fn = generic.function
              next unless fn.receiver.try(&.text) == binding_name
              case fn.name
              when "as"
                body_type ||= generic.type_argument
              when "decode"
                next unless generic.type_argument == "UrlForm"
                decode = generic.parent || next
                collect_form_keys(decode, form_keys)
              end
            end
          end

          callees = nil
          if include_callee && body
            text = content.byte_slice(body.start, clause.stop - body.start)
            callees = Noir::ScalaCalleeExtractor.callees_for_body(text, path, body.row + 1)
          end
          methods.each do |method|
            endpoint = Endpoint.new(full_path, method, [] of Param, Details.new(PathInfo.new(path, clause.row + 1)))
            path_params.each { |name| endpoint.push_param(Param.new(name, "", "path")) }
            query_params.each { |name| endpoint.push_param(Param.new(name, "", "query")) }
            form_keys.each { |key| endpoint.push_param(Param.new(key, "", "form")) }
            endpoint.push_param(Param.new("body", body_type.to_s, "json")) if body_type
            attach_scala_callees(endpoint, callees) if callees
            endpoints << endpoint
          end
        end
      end
      endpoints
    end

    private def mount_for(clause : Syntax, local : Index?, shared : Index?) : String?
      return if !local && !shared
      route = clause.binding || return
      owner = clause.ancestor("object_definition", "class_definition", "trait_definition").try(&.field("name")).try(&.text)
      key = "#{owner}.#{route}"
      local.try(&.mounts[key]?) || local.try(&.mounts[route]?) || shared.try(&.mounts[key]?)
    end

    private def collect_form_keys(decode : Syntax, keys : Array(String))
      param = decode.lambda_params.first? || return
      block = decode.body || return
      scope = block.kind == "block" ? block.children.first? : block
      return unless scope
      scope.each_in_scope(param, "call_expression") do |read|
        next unless read.name == "get"
        receiver = read.function.receiver || next
        next unless receiver.name == "values" && receiver.receiver.try(&.text) == param
        read.args.first?.try(&.literal_key).try { |key| keys << key }
      end
    end

    # The Scala grammar associates these infix patterns to the left.
    # Unwind from the optional auth/query suffix to the method and Root.
    private def parse_case_header(pattern : Syntax, local : Index?, shared : Index?)
      methods = [] of String
      segments = [] of String
      path_params = [] of String
      query_params = [] of String
      binding_name = nil
      if pattern.kind == "alternative_pattern"
        variants = pattern.children
        pattern = variants.pop? || return
        variants.each { |variant| add_methods(variant, methods) }
      end
      while pattern.kind == "infix_pattern"
        left = pattern.field("left") || return
        right = pattern.field("right") || return
        case pattern.operator
        when "as"
          # AuthedRoutes binds a user after the path.
        when ":?", "+&"
          add_query_matcher(right, query_params, local, shared)
        when "/"
          segment = right.unwrap_pattern
          if literal = segment.string_value
            segments << literal unless literal.empty?
          else
            name = segment.field("pattern") || segment
            return unless name.kind.in?("identifier", "wildcard")
            segments << "{#{name.text}}"
            path_params << name.text
          end
        when "->"
          return unless right.text == "Root"
          if left.kind == "capture_pattern"
            binding_name = left.field("name").try(&.text)
            left = left.field("pattern") || return
          end
          add_methods(left, methods)
          return if methods.empty?
          return {methods.uniq!, segments.reverse!, path_params.reverse!, query_params.reverse!, binding_name}
        else
          return
        end
        pattern = left
      end
    end

    private def add_methods(pattern : Syntax, methods : Array(String))
      node = pattern.unwrap_pattern
      if node.kind == "wildcard"
        methods << "ANY"
      elsif node.kind.in?("identifier", "alternative_pattern")
        node.each("identifier") do |method|
          verb = method.text
          methods << verb if HTTP_METHODS.includes?(verb)
        end
      end
    end

    private def add_query_matcher(pattern : Syntax, params : Array(String), local : Index?, shared : Index?)
      matcher = pattern.field("type").try(&.text) || return
      key = local.try(&.matchers[matcher]?) || shared.try(&.matchers[matcher]?)
      if !key && (matcher.ends_with?("Matcher") || matcher.includes?("QueryParam"))
        binding = pattern.field("pattern") || return
        key = binding.text if binding.kind == "identifier"
      end
      params << key if key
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
