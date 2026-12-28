require "../../engines/python_engine"
require "../../../miniparsers/python_gradio"

module Analyzer::Python
  class Gradio < PythonEngine
    analyzer_for "python_gradio"

    private def analyze_file(path : ::String, base_path : ::String) : Array(Endpoint)?
      source = read_file_content(path)
      return unless source.includes?("gradio")
      parser = Noir::PythonGradio.new(Noir::PythonSourceIndex.parse(source))
      parser.apis.flat_map do |api|
        details = Details.new(PathInfo.new(path, api.row + 1))
        submit = Endpoint.new(api.path, "POST", [Param.new("data", "", "json")], details)
        if fn = api.handler
          push_callees_from(submit, fn.body, fn.body_row, path, definition_base_path: base_path, source: source)
        end
        # Polling the event stream does not invoke the Python callback again.
        stream = Endpoint.new("#{api.path}/{event_id}", "GET", [Param.new("event_id", "", "path")], details)
        [submit, stream]
      end
    end
  end
end
