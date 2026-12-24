require "../../engines/ruby_engine"
require "../../../miniparsers/roda_route_extractor"
require "../../../miniparsers/ruby_request_extractor"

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
        Noir::RodaRouteExtractor.extract(source).each do |route|
          handler = route.handler
          endpoint = Endpoint.new(route.path, route.method, Details.new(PathInfo.new(path, handler.line)))
          route.params.each { |name| endpoint.push_param(Param.new(name, "", "path")) }
          if body = handler.body
            collections = {"params" => "query", "#{route.request}.params" => "query", "#{route.request}.cookies" => "cookie"}
            Noir::RubyRequestExtractor.extract(body, collections).each do |param|
              endpoint.push_param(Param.new(param.name, "", param.type))
            end
            if include_callee
              callees = Noir::RubyCalleeExtractor.callees_for_body(body, path, handler.body_line)
              attach_ruby_callees(endpoint, callees)
            end
          end
          @result << endpoint
        end
      end
      @result
    end
  end
end
