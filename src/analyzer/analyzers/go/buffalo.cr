require "../../engines/go_engine"
require "../../../miniparsers/go_route_extractor_ts"
require "../../../miniparsers/go_route_extractor_ts/buffalo"

module Analyzer::Go
  class Buffalo < GoEngine
    analyzer_for "go_buffalo"

    def analyze
      extractor = Noir::TreeSitterGoRouteExtractor
      files = cached_go_sources
      dirs = framework_package_dirs(files, Noir::TreeSitterGoRouteExtractor::BUFFALO_PACKAGE)
      resources = Hash(String, Array(String)).new { |h, dir| h[dir] = [] of String }
      files.each do |path, source|
        dir = File.dirname(path)
        next unless dirs.includes?(dir) && source.includes?("func")
        resources[dir] << source if source.matches?(/\b(?:New|Edit|ParamKey)\s*\(/)
      end
      each_framework_route_file(files, dirs, %w[Resource Redirect ANY]) do |path, source, dir|
        extractor.extract_buffalo_routes(source, resources[dir]? || [] of String).each do |route|
          params = Noir::URLPath.params(route.path, Noir::URLPath::BRACE_WITH_CONSTRAINT, unique: true)
          @result << Endpoint.new(route.path, route.method, params, Details.new(PathInfo.new(path, route.line)))
        end
      end
      @result
    end
  end
end
