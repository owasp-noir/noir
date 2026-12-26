require "../../engines/specification_engine"

module Analyzer::Specification
  class K8sGatewayApi < SpecificationEngine
    analyzer_for "k8s_gateway_api"

    METHOD_ANY = "ANY"

    def analyze
      each_spec_file_with_details(Noir::LocatorKeys::K8S_GATEWAY_API_SPEC) do |path, details|
        content = read_file_content(path)
        parse_all_yaml_template(content).each { |doc| process_doc(doc, details) }
      end

      @result
    end

    private def process_doc(doc : YAML::Any, details : Details)
      root = doc.as_h?
      return unless root

      kind = root[YAML::Any.new("kind")]?.try(&.as_s?)
      return unless kind.in?("HTTPRoute", "GRPCRoute")

      api_version = root[YAML::Any.new("apiVersion")]?.try(&.as_s?)
      return unless api_version && api_version.starts_with?("gateway.networking.k8s.io/")

      spec = root[YAML::Any.new("spec")]?.try(&.as_h?)
      return unless spec

      hosts = string_list(spec[YAML::Any.new("hostnames")]?)

      rules = spec[YAML::Any.new("rules")]?.try(&.as_a?) || [] of YAML::Any
      rules.each { |rule| process_rule(rule, hosts, details, grpc: kind == "GRPCRoute") }
    end

    private def process_rule(rule : YAML::Any, hosts : Array(String), details : Details, grpc : Bool)
      rule_h = rule.as_h?
      return unless rule_h

      matches = rule_h[YAML::Any.new("matches")]?.try(&.as_a?) || [] of YAML::Any
      # Absent matches select all paths or RPCs. Templated matches
      # (null once untemplated) are unknown, not absent.
      matches = [YAML::Any.new({} of YAML::Any => YAML::Any)] unless rule_h.has_key?(YAML::Any.new("matches"))
      if grpc
        matches.each { |match| emit_grpc_match(match, hosts, details) }
        return
      end

      filters = rule_h[YAML::Any.new("filters")]?.try(&.as_a?) || [] of YAML::Any
      url_rewrite = url_rewrite_from(filters)

      matches.each do |match|
        emit_match(match, hosts, url_rewrite, details)
      end
    end

    # A GRPCRoute selects an RPC by its case-sensitive gRPC :path. Omitted
    # selectors are wildcards, including a match made solely on metadata.
    private def emit_grpc_match(match : YAML::Any, hosts : Array(String), details : Details)
      fields = match.as_h? || return
      service = method = ""
      type = "Exact"
      if selector = fields[YAML::Any.new("method")]?
        h = selector.as_h? || return
        if value = h[YAML::Any.new("type")]?
          type = value.as_s? || return
        end
        if value = h[YAML::Any.new("service")]?
          service = value.as_s? || return
        end
        if value = h[YAML::Any.new("method")]?
          method = value.as_s? || return
        end
        return if service.empty? && method.empty?
      end

      case type
      when "Exact"
        return unless service.empty? || service.matches?(/\A[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*\z/)
        return unless method.empty? || method.matches?(/\A[A-Za-z_]\w*\z/)
        type = "Wildcard" if service.empty? || method.empty?
        path = "/#{service.presence || "*"}/#{method.presence || "*"}"
      when "RegularExpression"
        path = "/#{grpc_pattern(service)}/#{grpc_pattern(method)}"
      else
        return
      end

      params = [] of Param
      collect_matcher_params(fields[YAML::Any.new("headers")]?, "header", params)
      emit_endpoint(path, "POST", type, hosts, details, params, nil, grpc: true)
    end

    private def grpc_pattern(value : String) : String
      value.empty? ? "[^/]+" : "(?:#{value.lchop('^').rchop('$')})"
    end

    private def url_rewrite_from(filters : Array(YAML::Any)) : String?
      filters.each do |filter|
        h = filter.as_h?
        next unless h
        type = h[YAML::Any.new("type")]?.try(&.as_s?)
        next unless type == "URLRewrite"
        rewrite = h[YAML::Any.new("urlRewrite")]?.try(&.as_h?)
        next unless rewrite
        path = rewrite[YAML::Any.new("path")]?.try(&.as_h?)
        next unless path
        if value = path[YAML::Any.new("replaceFullPath")]?.try(&.as_s?)
          return value
        end
        if value = path[YAML::Any.new("replacePrefixMatch")]?.try(&.as_s?)
          return value
        end
      end
    end

    private def emit_match(match : YAML::Any, hosts : Array(String), url_rewrite : String?, details : Details)
      match_h = match.as_h?
      return unless match_h

      path_h = match_h[YAML::Any.new("path")]?.try(&.as_h?) || {} of YAML::Any => YAML::Any
      path_value = path_h[YAML::Any.new("value")]?.try(&.as_s?) || "/"
      path_type = path_h[YAML::Any.new("type")]?.try(&.as_s?) || "PathPrefix"

      method_node = match_h[YAML::Any.new("method")]?
      method = resolve_method(method_node)

      # `headers` / `queryParams` matchers are request conditions the route
      # will not fire without, so they are attack surface in exactly the way a
      # declared param is — the route is unreachable without sending them.
      params = collect_params(match_h)

      # URLRewrite changes the request sent to the backend. It does not
      # create another public route at the rewritten path.
      emit_endpoint(path_value, method, path_type, hosts, details, params, url_rewrite)
    end

    private def collect_params(match_h : Hash(YAML::Any, YAML::Any)) : Array(Param)
      params = [] of Param
      collect_matcher_params(match_h[YAML::Any.new("headers")]?, "header", params)
      collect_matcher_params(match_h[YAML::Any.new("queryParams")]?, "query", params)
      params
    end

    private def collect_matcher_params(node : YAML::Any?, param_type : String, params : Array(Param))
      return if node.nil?
      return unless arr = node.as_a?

      arr.each do |entry|
        next unless entry_h = entry.as_h?
        name = entry_h[YAML::Any.new("name")]?.try(&.as_s?)
        next if name.nil? || name.empty?
        value = entry_h[YAML::Any.new("value")]?.try(&.as_s?) || ""
        params << Param.new(name, value, param_type)
      end
    end

    private def resolve_method(node : YAML::Any?) : String
      return METHOD_ANY if node.nil?
      if str = node.as_s?
        return str.empty? ? METHOD_ANY : str.upcase
      end
      if h = node.as_h?
        ["exact", "prefix", "regex"].each do |kind|
          value = h[YAML::Any.new(kind)]?.try(&.as_s?)
          return value.upcase if value && !value.empty?
        end
      end
      METHOD_ANY
    end

    private def emit_endpoint(path : String, method : String, path_type : String, hosts : Array(String), details : Details, params : Array(Param), url_rewrite : String?, grpc : Bool = false)
      regex = path_type.downcase == "regularexpression" && (grpc || Noir::URLPath.regex_route?(path))
      path = Noir::URLPath.strip_regex_anchors(path) if !grpc && path_type.downcase == "regularexpression"
      hosts = [""] if hosts.empty?
      hosts.each do |host|
        endpoint = Endpoint.new(path, method, params.dup, details)
        endpoint.protocol = "grpc" if grpc
        endpoint.kind = "regex" if regex
        endpoint.add_tag(Tag.new("gateway-path-type", path_type.downcase, "k8s_gateway_api_analyzer"))
        endpoint.add_tag(Tag.new("gateway-host", host, "k8s_gateway_api_analyzer")) unless host.empty?
        endpoint.add_tag(Tag.new("gateway-source", "match", "k8s_gateway_api_analyzer"))
        if url_rewrite && !url_rewrite.empty? && url_rewrite != path
          endpoint.add_tag(Tag.new("gateway-rewrite-path", url_rewrite, "k8s_gateway_api_analyzer"))
        end
        @result << endpoint
      end
    end
  end
end
