require "../../engines/python_engine"
require "../../engines/message_consumer_support"
require "../../../miniparsers/celery_extractor"

module Analyzer::Python
  class Celery < PythonEngine
    include MessageConsumerSupport
    analyzer_for "python_celery"

    def analyze
      ordered_scan_files(python_source_files) do |path|
        source = read_file_content(path)
        next unless source.includes?("celery") && source.includes?('@')
        Noir::CeleryExtractor.extract(source).map do |task|
          endpoint = message_consumer("celery", task.name, task.resolved, path, task.line, task.params, handler: task.handler)
          if queue = task.queue
            endpoint.metadata.try { |data| data["queue"] = queue }
          end
          endpoint
        end
      end.each { |endpoints| @result.concat(endpoints) }
      @result
    end
  end
end
