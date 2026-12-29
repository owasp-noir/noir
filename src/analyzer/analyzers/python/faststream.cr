require "../../engines/python_engine"
require "../../engines/message_consumer_support"
require "../../../miniparsers/faststream"

module Analyzer::Python
  class FastStream < PythonEngine
    include MessageConsumerSupport
    analyzer_for "python_faststream"

    private def analyze_file(path : ::String, base_path : ::String) : Array(Endpoint)?
      source = read_file_content(path)
      return unless source.includes?("faststream") && source.includes?("subscriber")
      Noir::FastStream.new(Noir::PythonSourceIndex.parse(source)).subscriptions.map do |sub|
        message_consumer(sub.protocol, sub.destination, true, path, sub.line, sub.fields,
          handler: sub.handler.name, handler_line: sub.handler.row + 1)
      end
    end
  end
end
