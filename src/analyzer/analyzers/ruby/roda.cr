require "../../engines/ruby_engine"
require "../../../miniparsers/roda_route_extractor"

module Analyzer::Ruby
  class Roda < RubyEngine
    analyzer_for "ruby_roda"

    def analyze
      include_callee = callees_needed?
      parallel_file_scan do |path|
        next unless path.ends_with?(".rb")
        next if ruby_non_production_path?(path)
        source = read_file_content(path)
        next unless source.includes?("route")
        # Alternatives from one handler share body analysis, never endpoint parameters.
        last_handler = -1
        fields = [] of Noir::RubyRequestExtractor::Parameter
        callees = [] of Noir::RubyCalleeExtractor::Entry
        Noir::RodaRouteExtractor.extract(source).each do |route|
          handler = route.handler
          endpoint = Endpoint.new(route.path, route.method, Details.new(PathInfo.new(path, handler.line)))
          route.params.each { |name| endpoint.push_param(Param.new(name, "", "path")) }
          if handler.start_byte != last_handler
            last_handler = handler.start_byte
            fields = Noir::RodaRouteExtractor.parameters(route)
            if include_callee
              callees = Noir::RubyCalleeExtractor.callees_for_body(handler.body.to_s, path, handler.body_line)
            end
          end
          fields.each { |param| endpoint.push_param(Param.new(param.name, "", param.type)) }
          attach_ruby_callees(endpoint, callees) if include_callee
          @result << endpoint
        end
      end
      @result
    end
  end
end
