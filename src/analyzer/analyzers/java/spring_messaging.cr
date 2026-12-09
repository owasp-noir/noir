require "uri"
require "../../engines/java_engine"
require "../../../miniparsers/spring_message_extractor"

module Analyzer::Java
  class SpringMessaging < Analyzer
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
            (index[type]? || [] of Noir::TreeSitterJavaParameterExtractor::FieldInfo).reject(&.json_ignored?).map do |field|
              Param.new(field.json_name, "", "json")
            end
          end
          address = URI.encode_path_segment(listener.destination)
          details = Details.new(PathInfo.new(path, listener.line))
          endpoint = Endpoint.new("#{listener.protocol}:///#{address}", "SUBSCRIBE", fields.uniq!(&.name), details)
          endpoint.protocol = listener.protocol
          endpoint.kind = "message-consumer"
          endpoint.handler = Handler.new(listener.handler_name, path, listener.handler_line)
          endpoint.metadata = {"destination" => listener.destination}
          endpoint.mark_resolution("destination") unless listener.resolved
          @result << endpoint
        end
      end
      @result
    end
  end
end
