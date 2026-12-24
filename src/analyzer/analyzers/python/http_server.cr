require "../../engines/python_engine"
require "../../../miniparsers/python_http_dispatch"

module Analyzer::Python
  class HttpServer < PythonEngine
    analyzer_for "python_http_server"

    DO_METHODS = {
      "do_get"     => "GET",
      "do_post"    => "POST",
      "do_put"     => "PUT",
      "do_patch"   => "PATCH",
      "do_delete"  => "DELETE",
      "do_head"    => "HEAD",
      "do_options" => "OPTIONS",
      "do_trace"   => "TRACE",
    }

    STDLIB_SERVER_MARKERS_RE = Regex.union(
      "http.server", "HTTPServer", "BaseHTTPRequestHandler",
      "SimpleHTTPRequestHandler", "wsgiref.simple_server",
    )

    def analyze
      parallel_python_sources do |path, base|
        source = read_file_content(path)
        next unless content_matches?(source, STDLIB_SERVER_MARKERS_RE)
        syntax = Noir::PythonSourceIndex.parse(source)
        lines = source.lines
        syntax.classes.each do |klass|
          next unless klass.bases.any?(&.ends_with?("HTTPRequestHandler"))
          syntax.methods_by_scope[klass.row]?.try &.each do |function|
            method = DO_METHODS[function.name.downcase]? || next
            body = lines[function.row..function.end_row].join('\n')
            branches = Noir::PythonHttpDispatch.branches(body)
            branches.each do |branch|
              url = Noir::URLPath.request_path(branch.path)
              next if url.empty?
              details = Details.new(PathInfo.new(path, function.row + branch.row + 1))
              endpoint = Endpoint.new(url, method, details)
              Noir::PythonHttpDispatch.inputs(body, method, branch, branches).each do |name, type|
                endpoint.push_param(Param.new(name, "", type))
              end
              push_callees_from(endpoint, body, function.row, path, definition_base_path: base, source: source)
              result << endpoint
            end
          end
        end
      end
      result
    end
  end
end
