require "../../engines/go_engine"
require "../../engines/message_consumer_support"
require "../../../miniparsers/go_message_extractor"

module Analyzer::Go
  class Messaging < GoEngine
    include MessageConsumerSupport
    analyzer_for "go_messaging"

    def analyze
      sources = get_files_by_extension(".go").reject { |path| go_test_path?(path) }.to_h { |path| {path, read_file_content(path)} }
      structs = named_handler_scope(sources).structs
      sources.each do |path, source|
        next unless source.includes?(Noir::GoMessageExtractor::NATS) || source.includes?("cloud.google.com/go/pubsub")
        Noir::GoMessageExtractor.extract(source, path, structs).each do |listener|
          @result << message_consumer(listener.protocol, listener.destination, listener.resolved, path, listener.line,
            listener.fields, handler: listener.handler)
        end
      end
      @result
    end
  end
end
