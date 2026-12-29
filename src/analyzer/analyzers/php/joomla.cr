require "../../engines/php_engine"
require "../../../miniparsers/joomla"

module Analyzer::Php
  class Joomla < PhpEngine
    analyzer_for "php_joomla"

    def analyze_file(path : String) : Array(Endpoint)
      return [] of Endpoint unless path.ends_with?(".php")
      source = read_file_content(path)
      return [] of Endpoint unless source.includes?("Joomla\\")
      Noir::Joomla.new(source).routes.map do |route|
        params = Noir::URLPath.params(route.path, Noir::URLPath::BRACE_WORD, unique: true)
        Endpoint.new(route.path, route.method, params, Details.new(PathInfo.new(path, route.line)))
      end
    end
  end
end
