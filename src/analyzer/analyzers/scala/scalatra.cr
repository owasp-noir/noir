require "../../engines/scala_engine"

module Analyzer::Scala
  class Scalatra < ScalaEngine
    analyzer_for "scala_scalatra"

    alias Syntax = Noir::ScalaSyntax

    HTTP_METHODS = %w[get post put delete patch head options]

    # Servlet/filter class name -> mount prefix, harvested from
    # `context.mount(new XController, "/prefix")` in ScalatraBootstrap.
    @mount_prefixes = {} of String => String

    def analyze
      @mount_prefixes = build_mount_prefixes
      ordered_file_scan { |path| analyze_file(path) }.each do |file_endpoints|
        result.concat(file_endpoints)
      end
      result
    end

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      # Finatra controllers share the `get("/x") { ... }` DSL; scala_finatra owns them.
      return [] of Endpoint if content.includes?("com.twitter.finatra.http")
      return [] of Endpoint unless content.includes?('"') && HTTP_METHODS.any? { |verb| content.includes?(verb) }
      extract_routes_from_content(path, content, callees_needed?)
    end

    # Scalatra (like a servlet container) mounts each servlet/filter at a base
    # path in ScalatraBootstrap; without it every route is reported relative to
    # its servlet (`/:id`) instead of the served path (`/hackers-api/:id`).
    private def build_mount_prefixes : Hash(String, String)
      map = {} of String => String
      scan_target_files.each do |path|
        begin
          content = read_file_content(path)
        rescue
          next
        end
        next unless content.includes?("mount")

        Noir::ScalaSyntax.parse(content) do |root|
          root.each_call do |call|
            next unless call.name == "mount"
            args = call.args
            target = args.first?.try(&.text.match(/\A(?:new\s+)?([A-Za-z_][\w.]*)/)) || next
            prefix = args[1]?.try(&.string_value) || next
            map[target[1].split('.').last] ||= prefix.rstrip("/*")
          end
        end
      end
      map
    end

    private def extract_routes_from_content(path : String, content : String, include_callee : Bool) : Array(Endpoint)
      endpoints = [] of Endpoint
      Noir::ScalaSyntax.parse(content) do |root|
        root.each("call_expression") do |call|
          # A route applies a second argument list (usually a block).
          # A lone get("/key") can be an ordinary lookup. Checking the
          # function here also avoids a parent lookup for every call.
          registration = call.field("function") || next
          next unless registration.kind == "call_expression"
          fn = registration.function
          next unless fn.kind == "identifier"
          method = fn.text
          next unless HTTP_METHODS.includes?(method)
          argument = registration.args.first? || next
          body = call.body || call.field("arguments") || next
          route_path = argument.string_value || next
          next unless route_path.starts_with?("/")
          route_path = normalize_scala_route_interpolations(route_path) unless argument.kind == "string"
          owner = call.ancestor("class_definition", "object_definition", "trait_definition").try(&.field("name")).try(&.text)
          full_path = apply_mount_prefix(@mount_prefixes[owner]? || "", route_path)
          endpoint = create_endpoint(full_path, method.upcase, path, call.row + 1)
          Noir::URLPath.add_params(endpoint, route_path, Noir::URLPath::COLON_WORD)
          endpoint.push_param(Param.new("splat", "", "path")) if route_path.includes?('*')
          extract_params_from_block(endpoint, body)
          attach_route_callees(endpoint, body.text.lchop('{').rchop('}'), path, body.row + 1) if include_callee
          endpoints << endpoint
        end
      end
      endpoints
    end

    private def attach_route_callees(endpoint : Endpoint, body : String, path : String, start_line : Int32)
      callees = Noir::ScalaCalleeExtractor.callees_for_body(body, path, start_line)
      attach_scala_callees(endpoint, callees)
    end

    private def extract_params_from_block(endpoint : Endpoint, body : Syntax)
      raw_body = false
      body_type = nil
      body.each("call_expression", "generic_function", "field_expression") do |node|
        case node.kind
        when "field_expression"
          raw_body = true if node.field("field").try(&.text) == "body" && node.receiver.try(&.reference?("request"))
        when "generic_function"
          fn = node.function
          if fn.name == "extract" && fn.receiver.try(&.reference?("parsedBody"))
            body_type ||= node.type_argument
          end
        when "call_expression"
          fn = node.function
          name = fn.name
          source = if name.in?("get", "getOrElse", "apply")
                     fn.receiver || next
                   else
                     fn
                   end
          type = if source.reference?("params") || source.reference?("multiParams")
                   "query"
                 elsif source.reference?("cookies")
                   "cookie"
                 elsif name.in?("getHeader", "getHeaders") && fn.receiver.try(&.reference?("request"))
                   "header"
                 else
                   next
                 end
          key = node.args.first?.try(&.literal_key) || next
          next if type == "query" && endpoint.params.any? { |p| p.name == key && p.param_type == "path" }
          endpoint.push_param(Param.new(key, "", type))
        end
      end
      endpoint.push_param(Param.new("body", body_type.to_s, "json")) if body_type || raw_body
    end

    private def apply_mount_prefix(prefix : String, route : String) : String
      return route if prefix.empty?
      return prefix if route == "/" || route.empty?
      "#{prefix}/#{route.lstrip('/')}"
    end

    # Create an endpoint with the given path and method
    private def create_endpoint(path : String, method : String, source : String, line_number : Int32)
      details = Details.new(PathInfo.new(source, line_number))
      params = [] of Param

      Endpoint.new(path, method, params, details)
    end
  end
end
