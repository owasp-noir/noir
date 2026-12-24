require "../../engines/scala_engine"

module Analyzer::Scala
  # Finatra HTTP controllers: `get("/users/:id") { request: Request => ... }`
  # inside a class extending `Controller`, with `prefix("/x") { ... }` blocks
  # composing a path prefix.
  # `router.add` prefixes and typed request case classes (`@RouteParam` and `@QueryParam`) are
  # unsupported.
  class Finatra < ScalaEngine
    analyzer_for "scala_finatra"

    METHODS = %w[get post put patch delete head options any]

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      return [] of Endpoint unless content.includes?("com.twitter.finatra.http")

      endpoints = [] of Endpoint
      Noir::ScalaSyntax.parse(content) do |root|
        root.each_call do |call|
          next unless METHODS.includes?(call.name)
          next unless call.function.kind == "identifier" || call.function.text.starts_with?("filter[")
          owner = call.ancestor("class_definition", "object_definition", "trait_definition") || next
          next unless owner.field("extend").try(&.text.matches?(/\bextends\s+(?:[\w.]+\.)?Controller\b/))
          arg = call.args.first? || next
          route_path = arg.string_value || next
          route_path = normalize_scala_route_interpolations(route_path) unless arg.kind == "string"
          parent = call.ancestor("call_expression")
          while scope = parent
            if scope.name == "prefix" && scope.body && (prefix = scope.args.first?.try(&.string_value))
              route_path = Noir::URLPath.join(prefix, route_path)
            end
            parent = scope.ancestor("call_expression")
          end
          url = Noir::URLPath.join("", route_path)
          endpoint = Endpoint.new(url, call.name.upcase, Details.new(PathInfo.new(path, call.row + 1)))
          url.scan(/:(\w+|\*)/) { |pm| endpoint.push_param(Param.new(pm[1], "", "path")) }
          if body = call.body
            body.each_call do |read|
              next unless read.function.text.matches?(/\Arequest\.(?:params(?:\.\w+)?|get(?:Int|Long|Short|Boolean)?Param)\z/)
              key = read.args.first?.try(&.string_value) || next
              next if endpoint.params.any? { |p| p.name == key }
              endpoint.push_param(Param.new(key, "", "query"))
            end
            if callees_needed?
              callees = Noir::ScalaCalleeExtractor.callees_for_body(body.text.lchop('{').rchop('}'), path, body.row + 1)
              attach_scala_callees(endpoint, callees)
            end
          end
          endpoint.params.uniq! { |param| {param.name, param.param_type} }
          endpoints << endpoint
        end
      end
      endpoints
    end
  end
end
