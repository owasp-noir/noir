require "../../engines/message_consumer_support"
require "../../engines/java_engine"
require "../../../miniparsers/spring_message_extractor"

module Analyzer::Java
  class SpringMessaging < Analyzer
    include MessageConsumerSupport
    analyzer_for "java_spring_messaging"

    def analyze
      dto = Noir::TreeSitterJavaDtoIndex.new
      get_files_by_extension(".java").each do |path|
        next if JavaEngine.test_path?(base_relative_path(path))
        source = read_file_content(path)
        next unless source.includes?("Listener")
        listeners = Noir::SpringMessageExtractor.extract(source)
        next if listeners.empty?
        index = dto.build_for(path, source)
        listeners.each do |listener|
          fields = listener.inputs.flat_map do |type|
            (index[type]? || [] of Noir::TreeSitterJavaParameterExtractor::FieldInfo).reject(&.json_ignored?).map(&.json_name)
          end
          @result << message_consumer(listener.protocol, listener.destination, listener.resolved, path, listener.line,
            fields, handler: listener.handler_name, handler_line: listener.handler_line)
        end
      end
      @result
    end
  end
end
