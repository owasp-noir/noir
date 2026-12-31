require "../../engines/javascript_engine"
require "../../../miniparsers/elysia_extractor_ts"
require "../../../miniparsers/js_route_extractor"

module Analyzer::Javascript
  class Elysia < JavascriptEngine
    analyzer_for "js_elysia"

    # Import and CommonJS require calls may contain whitespace around the
    # package name or call parentheses.
    ELYSIA_MARKERS_RE = /\b(?:from\s+['"]elysia['"]|require\s*\(\s*['"]elysia['"]\s*\))/

    SPECIFIER_RE = /\b(?:from|import|require)\b\s*\(?\s*['"]([^'"\n]+)['"]/

    def analyze
      include_callee = callees_needed?
      files = get_files_by_extensions(DEFAULT_EXTENSIONS)
      per_file = ordered_scan_files(files) do |path|
        content = read_file_content(path)
        next unless content.matches?(ELYSIA_MARKERS_RE)
        # `new Elysia().get(...).handle(new Request(...))` in a test is
        # never served. Import-blind: `test_stub_only?` would drop an Elysia
        # server that also imports react or axios.
        next if Noir::JSRouteExtractor.test_file?(path, content)

        Noir::TreeSitterElysiaExtractor.scan(content, include_callee, path)
      end

      # A file that mounts one of these needn't import elysia itself.
      names = per_file.flat_map { |file| Path[file.path].parts.last(2).map(&.partition('.')[0]) }.to_set
      callers = per_file.empty? ? per_file : ordered_scan_files(files - per_file.map(&.path)) do |path|
        content = read_file_content(path)
        next if content.scan(SPECIFIER_RE).none? { |found| found[1].split('/').last(2).any? { |part| names.includes?(part.partition('.')[0]) } }
        next if content.matches?(ELYSIA_MARKERS_RE) || Noir::JSRouteExtractor.test_file?(path, content)
        Noir::TreeSitterElysiaExtractor.scan(content, false, path)
      end

      # A constants or barrel file imports no elysia, so it was skipped above.
      modules = (per_file + callers).to_h { |file| {Noir::PathScope.expand(file.path), file.as(Noir::TreeSitterElysiaExtractor::Source?)} }
      linker = Noir::TreeSitterElysiaExtractor::Linker.new(per_file + callers) do |from, specifier|
        path = Noir::JSHandlerResolver.resolve_specifier(from, specifier)
        path && modules.put_if_absent(Noir::PathScope.expand(path)) do
          Noir::TreeSitterElysiaExtractor.scan(read_file_content(path), false, path) rescue nil
        end
      end
      per_file.zip(linker.routes) { |file, routes| routes.each { |route| @result << build_endpoint(route, file.path, include_callee) } }
      @result
    end

    private def build_endpoint(route : Noir::TreeSitterElysiaExtractor::Route, path : String, include_callee : Bool) : Endpoint
      params = [] of Param
      route.query_params.each { |name| params << Param.new(name, "", "query") }
      route.header_params.each { |name| params << Param.new(name, "", "header") }
      route.cookie_params.each { |name| params << Param.new(name, "", "cookie") }
      params << Param.new("body", "", "json") if route.has_body?

      details = Details.new(PathInfo.new(path, route.line + 1))
      endpoint = Endpoint.new(route.path, route.verb, params, details)
      attach_route_callees(endpoint, route.callees, path) if include_callee
      endpoint
    end

    private def attach_route_callees(endpoint : Endpoint, callees : Array(Noir::JSCalleeExtractor::Entry), path : String)
      callees.each do |name, _callee_path, line|
        endpoint.push_callee(Callee.new(name, path: path, line: line))
      end
    end
  end
end
