require "../../../miniparsers/python_registration_extractor"
require "../../../miniparsers/python_route_extractor_ts"
require "../../engines/python_engine"

module Analyzer::Python
  class Robyn < PythonEngine
    analyzer_for "python_robyn"

    # Reference: https://robyn.tech/documentation
    #
    # Robyn is a Rust-backed Python web framework whose route registration
    # mirrors FastAPI's decorator shape but with two notable differences:
    #
    #   1. Path-param syntax uses `:name` instead of `{name}` — normalize
    #      to Noir's `{name}` convention so URL matching aligns with the
    #      rest of the analyzers.
    #   2. Sub-routing is `SubRouter(__file__, "/prefix")` + `app.include_router(sub)`;
    #      the prefix is a positional argument (not `prefix=` like FastAPI).
    #
    # Param extraction is best-effort:
    #   * Path params come from `:name` segments in the URL.
    #   * Body params come from `request.json()` keys when accessed via
    #     bracket / `.get()` notation.

    HTTP_METHOD_DECORATORS = %w[get post put patch delete head options trace]
    WEBSOCKET_ATTRIBUTES   = {"websocket" => "GET"}

    def analyze
      router_prefixes_by_base = Hash(::String, Hash(::String, ::String)).new
      each_python_source do |path, current_base_path|
        router_prefixes = router_prefixes_by_base[current_base_path] ||= {"app" => ""}

        # Prefer the detector-cached content over a fresh disk read;
        # falls back to File.read (same encoding: utf-8, invalid: :skip)
        # when the file wasn't cached.
        file_content = read_file_content(path)
        next unless file_content.includes?("robyn")
        lines = file_content.lines

        syntax = Noir::PythonSourceIndex.parse(file_content)
        functions = syntax.function_rows
        Noir::PythonRegistrationExtractor.instances(syntax, %w[Robyn SubRouter], "robyn").each do |instance|
          prefix = instance.call.try(&.argument(1, "prefix")).try(&.literal) if instance.constructor == "SubRouter"
          router_prefixes[instance.name] = Noir::URLPath.normalize(prefix.to_s, Noir::URLPath::COLON_SEGMENT_ASCII, rooted: false)
        end
        scan_include_routers(syntax, router_prefixes)

        # Decorator-driven routes via tree-sitter (handles multi-line
        # decorator headers cleanly).
        Noir::TreeSitterPythonRouteExtractor.extract_decorations(file_content, nil, WEBSOCKET_ATTRIBUTES).each do |deco|
          next unless router_prefixes.has_key?(deco.router_name)
          attr = deco.attribute_name.downcase
          next unless attr.in?(HTTP_METHOD_DECORATORS) || attr == "websocket"

          http_method = attr == "websocket" ? "GET" : attr.upcase
          prefix = router_prefixes[deco.router_name]
          route_path = Noir::URLPath.normalize(deco.path, Noir::URLPath::COLON_SEGMENT_ASCII, rooted: false)
          full_path = Noir::URLPath.join(prefix, route_path, :chomp_prefix)

          params = [] of Param
          # `:name` and `{name}` segments are path params.
          full_path.scan(/\{([A-Za-z_][A-Za-z0-9_]*)\}/) do |m|
            params << Param.new(m[1], "", "path")
          end

          def_index = deco.def_line
          if function = functions[def_index]?
            Noir::TreeSitterPythonRouteExtractor.extract_request_params(function.body, "request", direct_json_method: "json").each do |name, type|
              params << Param.new(name, "", type)
            end
          end

          details = Details.new(PathInfo.new(path, deco.decorator_line + 1))
          endpoint = Endpoint.new(full_path, http_method, params, details)
          endpoint.protocol = "ws" if attr == "websocket"
          endpoint.handler = handler_at(lines, def_index, path) if def_index >= 0
          result << endpoint
        end
      end

      Fiber.yield
      result
    end

    # `parent.include_router(child)` composes nested SubRouter prefixes.
    # The root Robyn app usually has an empty prefix, but real apps also
    # nest routers, e.g. `api.include_router(admin)`, which should place
    # `admin` routes under `/api/admin`.
    private def scan_include_routers(syntax : Noir::PythonSourceIndex, router_prefixes : Hash(::String, ::String))
      includes = syntax.calls.compact_map do |call|
        next unless call.name == "include_router"
        child = call.argument(0, "router") || next
        next unless child.kind == "identifier"
        {call.receiver, child.value}
      end

      changed = true
      iterations = 0
      while changed && iterations < includes.size
        changed = false
        iterations += 1

        includes.each do |parent, child|
          parent_prefix = router_prefixes[parent]?
          child_prefix = router_prefixes[child]?
          next if parent_prefix.nil? || child_prefix.nil? || parent_prefix.empty?
          next if child_prefix == parent_prefix || child_prefix.starts_with?("#{parent_prefix}/")

          composed_prefix = Noir::URLPath.normalize(Noir::URLPath.join(parent_prefix, child_prefix, :chomp_prefix), Noir::URLPath::COLON_SEGMENT_ASCII, rooted: false)
          next if composed_prefix == child_prefix

          router_prefixes[child] = composed_prefix
          changed = true
        end
      end
    end
  end
end
