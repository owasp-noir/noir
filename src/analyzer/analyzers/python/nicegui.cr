require "../../engines/python_engine"
require "../../../miniparsers/python_nicegui"

module Analyzer::Python
  class NiceGUI < PythonEngine
    analyzer_for "python_nicegui"

    private def analyze_file(path : ::String, base_path : ::String) : Array(Endpoint)?
      source = read_file_content(path)
      return unless source.includes?("nicegui")
      syntax = Noir::PythonSourceIndex.parse(source)
      Noir::PythonNiceGUI.new(syntax).routes.map do |route|
        params = Noir::URLPath.params(route.path, Noir::URLPath::BRACE_WORD, unique: true)
        route.query.each { |name| params << Param.new(name, "", "query") }
        endpoint = Endpoint.new(route.path, route.method, params, Details.new(PathInfo.new(path, route.row + 1)))
        if fn = route.handler
          push_callees_from(endpoint, fn.body, fn.body_row, path, definition_base_path: base_path, source: source)
        end
        endpoint
      end
    end
  end
end
