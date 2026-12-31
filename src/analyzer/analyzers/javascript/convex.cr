require "../../engines/javascript_engine"
require "../../../miniparsers/js_object_config_extractor"
require "../../../miniparsers/js_route_extractor"

module Analyzer::Javascript
  # Convex HTTP actions: `convex/http.ts` builds an `httpRouter()` and
  # registers routes on it as object literals, served on
  # `https://<deployment>.convex.site`:
  #
  #   http.route({ path: "/postMessage", method: "POST", handler })
  #   http.route({ pathPrefix: "/files/", method: "GET", handler })  → /files/*
  #
  # Queries and mutations (the client RPC surface) are not read.
  class Convex < JavascriptEngine
    analyzer_for "js_convex"

    PACKAGE_MARKERS = ["\"convex\":"]
    ROUTER_IMPORT   = /\bhttpRouter\b[^;]*?\bfrom\s*['"]convex\/server['"]|\brequire\s*\(\s*['"]convex\/server['"]\s*\)/
    METHODS         = ["GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"]

    def analyze
      owners = js_package_owners(PACKAGE_MARKERS)

      ordered_scan_files(get_files_by_extensions(DEFAULT_EXTENSIONS)) do |path|
        content = read_file_content(path)
        next unless content.includes?("convex/server") && content.matches?(ROUTER_IMPORT)
        # A source-only checkout still exposes routes when it imports the
        # Convex router. A closest package.json for another framework keeps
        # that package's files out of this scan.
        if owner = js_package_dir(path, owners)
          next unless owners[owner]
        end
        next if js_test_file?(path)

        Noir::JSObjectConfigExtractor.extract(content, ["method", "handler"], path).compact_map do |route|
          method = route.resolved_string("method").try(&.upcase)
          next unless method && METHODS.includes?(method)
          url = route.resolved_string("path") || route.resolved_string("pathPrefix").try { |prefix| "#{prefix}*" }
          next unless url && url.starts_with?('/')
          Endpoint.new(url, method, Details.new(PathInfo.new(path, route.line)))
        end
      end.each { |endpoints| @result.concat(endpoints) }
      @result
    end
  end
end
