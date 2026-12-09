require "../../engines/javascript_engine"
require "../../engines/message_consumer_support"
require "../../../miniparsers/bullmq_extractor"

module Analyzer::Javascript
  class Bullmq < JavascriptEngine
    include MessageConsumerSupport
    analyzer_for "js_bullmq"

    def analyze
      ordered_scan_files(get_files_by_extensions(DEFAULT_EXTENSIONS)) do |path|
        next if file_role(path, Noir::FileRole::TYPESCRIPT_ROUTER_TEST).test?
        source = read_file_content(path)
        next unless source.includes?("bullmq")
        Noir::BullmqExtractor.extract(source, path).map do |worker|
          message_consumer("bullmq", worker.queue, worker.resolved, path, worker.line, worker.params)
        end
      end.each { |endpoints| @result.concat(endpoints) }
      @result
    end
  end
end
