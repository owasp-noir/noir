require "../../engines/scala_engine"

module Analyzer::Scala
  class Scalatra < ScalaEngine
    analyzer_for "scala_scalatra"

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
        root.each_call do |call|
          method = call.function.text
          next unless HTTP_METHODS.includes?(method)
          argument = call.args.first? || next
          route_path = argument.string_value || next
          next unless route_path.starts_with?("/")
          route_path = normalize_scala_route_interpolations(route_path) unless argument.kind == "string"
          owner = call.ancestor("class_definition", "object_definition", "trait_definition").try(&.field("name")).try(&.text)
          full_path = apply_mount_prefix(@mount_prefixes[owner]? || "", route_path)
          endpoint = create_endpoint(full_path, method.upcase, path, call.row + 1)
          Noir::URLPath.add_params(endpoint, route_path, Noir::URLPath::COLON_WORD)
          endpoint.push_param(Param.new("splat", "", "path")) if route_path.includes?('*')
          if body = call.body
            extract_params_from_block(endpoint, Noir::ScalaLexer.new(body.text).code.join)
            attach_route_callees(endpoint, body.text.lchop('{').rchop('}'), path, body.row + 1) if include_callee
          end
          endpoints << endpoint
        end
      end
      endpoints
    end

    private def attach_route_callees(endpoint : Endpoint, body : String, path : String, start_line : Int32)
      callees = Noir::ScalaCalleeExtractor.callees_for_body(body, path, start_line)
      attach_scala_callees(endpoint, callees)
    end

    # Extract parameters from a code block
    private def extract_params_from_block(endpoint : Endpoint, block : String)
      # Extract query parameters: params("name")
      # Note: Only add as query param if it's not already a path param
      block.scan(/params\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |match|
        param_name = match[1]
        # Check if this is already a path parameter
        is_path_param = endpoint.params.any? { |p| p.name == param_name && p.param_type == "path" }
        unless is_path_param
          endpoint.push_param(Param.new(param_name, "", "query"))
        end
      end

      # Extract multiParams: multiParams("tags")
      # Note: Skip if it's "splat" as that's a path param
      block.scan(/multiParams\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |match|
        param_name = match[1]
        # Skip "splat" as it's a path parameter
        next if param_name == "splat"
        endpoint.push_param(Param.new(param_name, "", "query"))
      end

      # Extract request body: parsedBody.extract[User]
      if entity_match = block.match(/parsedBody\.extract\[([^\]]+)\]/)
        endpoint.push_param(Param.new("body", entity_match[1], "json"))
      end

      # Extract request body alternative: request.body
      if block.includes?("request.body") && !endpoint.params.any? { |p| p.name == "body" }
        endpoint.push_param(Param.new("body", "", "json"))
      end

      # Extract headers: request.getHeader("Authorization")
      block.scan(/request\.getHeader\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |match|
        param_name = match[1]
        endpoint.push_param(Param.new(param_name, "", "header"))
      end

      # Extract cookies: cookies.get("session")
      block.scan(/cookies\.get\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |match|
        param_name = match[1]
        endpoint.push_param(Param.new(param_name, "", "cookie"))
      end

      endpoint.params.uniq! { |param| {param.name, param.param_type} }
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
