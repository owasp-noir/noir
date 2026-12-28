require "../../engines/javascript_engine"
require "../../../miniparsers/keystone"

module Analyzer::Javascript
  class Keystone < JavascriptEngine
    analyzer_for "js_keystone"

    def analyze
      ordered_scan_files(get_files_by_extensions(DEFAULT_EXTENSIONS)) do |path|
        source = read_file_content(path)
        next unless source.includes?(Noir::Keystone::PACKAGE)
        next if Noir::JSRouteExtractor.test_file?(path, source)
        endpoints = [] of Endpoint
        Noir::Keystone.extract(source, path).each do |config|
          if url = config.graphql
            {"GET" => "query", "POST" => "json"}.each do |method, location|
              params = %w[query variables operationName extensions].map { |key| Param.new(key, "", location) }
              endpoint = Endpoint.new(url, method, params, Details.new(PathInfo.new(path, config.line)))
              endpoint.add_tag(Tag.new("graphql", "KeystoneJS", "js_keystone_analyzer"))
              endpoints << endpoint
            end
          end
          if ui = config.ui
            endpoints << Endpoint.new(ui, "GET", Details.new(PathInfo.new(path, config.line)))
          end
        end
        endpoints
      end.each { |endpoints| @result.concat(endpoints) }
      @result
    end
  end
end
