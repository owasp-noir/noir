require "../../engines/python_engine"
require "../../../miniparsers/python_bentoml"

module Analyzer::Python
  class BentoML < PythonEngine
    analyzer_for "python_bentoml"

    TASK_ACTIONS = {"status" => "GET", "get" => "GET", "retry" => "POST", "cancel" => "PUT"}

    private def analyze_file(path : ::String, base_path : ::String) : Array(Endpoint)?
      source = read_file_content(path)
      return unless source.includes?("bentoml")
      endpoints = [] of Endpoint
      Noir::PythonBentoML.new(source).apis.each do |api|
        fn = api.handler
        routes = [api.path]
        routes << Noir::URLPath.absolute_join(api.path, "submit") if api.task
        routes.each do |url|
          params = api.keys.map { |name| Param.new(name, "", "json") }
          endpoint = Endpoint.new(url, "POST", params, Details.new(PathInfo.new(path, fn.row + 1)))
          push_callees_from(endpoint, fn.body, fn.body_row, path, definition_base_path: base_path, source: source)
          endpoints << endpoint
        end
        next unless api.task
        TASK_ACTIONS.each do |action, method|
          url = Noir::URLPath.absolute_join(api.path, action)
          endpoints << Endpoint.new(url, method, [Param.new("task_id", "", "query")], Details.new(PathInfo.new(path, fn.row + 1)))
        end
      end
      endpoints
    end
  end
end
