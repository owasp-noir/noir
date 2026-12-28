require "../../engines/python_engine"
require "../../../miniparsers/python_socketio"

module Analyzer::Python
  class SocketIO < PythonEngine
    analyzer_for "python_socketio"

    private def analyze_file(path : ::String, base_path : ::String) : Array(Endpoint)?
      source = read_file_content(path)
      return unless source.includes?("socketio")
      parser = Noir::PythonSocketIO.new(Noir::PythonSourceIndex.parse(source))
      parser.events.map do |event|
        prefix = event.namespace.empty? ? "" : "#{event.namespace}/"
        details = Details.new(PathInfo.new(path, event.row + 1))
        endpoint = Endpoint.new("ws://#{prefix}#{event.name}", "SEND", details)
        endpoint.protocol = "ws"
        if fn = event.handler
          push_callees_from(endpoint, fn.body, fn.body_row, path, definition_base_path: base_path, source: source)
        end
        endpoint
      end
    end
  end
end
