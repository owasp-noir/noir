require "../../engines/python_engine"
require "./flask_family"

module Analyzer::Python
  class GoogleFunctionsFramework < PythonEngine
    analyzer_for "python_google_functions_framework"

    # Only explicitly decorated, module-level HTTP targets have a known
    # signature. The framework passes a Flask request as the first argument.
    private def analyze_file(path : ::String, base_path : ::String) : Array(Endpoint)?
      source = read_file_content(path)
      return unless source.includes?("functions_framework") && source.includes?("http")
      syntax = Noir::PythonSourceIndex.parse(source)
      syntax.functions.compact_map do |fn|
        next if fn.scope
        decorators = syntax.bare_decorators[fn.row]? || next
        next unless decorators.any? { |name| syntax.import_target(name, nil, fn.row) == "functions_framework.http" }
        request = fn.params.first? || next
        fields = Noir::PythonRequestFields.extract(fn.body, request.name, FlaskFamily::REQUEST_ATTRIBUTES)
        params = fields.map { |name, type| Param.new(name, "", type) }
        details = Details.new(PathInfo.new(path, fn.row + 1))
        endpoint = Endpoint.new("/#{fn.name}", "ANY", params, details)
        push_callees_from(endpoint, fn.body, fn.body_row, path, definition_base_path: base_path, source: source)
        endpoint
      end
    end
  end
end
