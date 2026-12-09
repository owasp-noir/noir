require "../../engines/specification_engine"
require "../../../miniparsers/graphql_operation_parser"

module Analyzer::Specification
  # Emit one `POST /graphql` endpoint per named operation. The optimizer merges them into
  # one endpoint with one parameter per operation. Schema documents use `graphql_sdl`.
  class GraphqlOperation < SpecificationEngine
    analyzer_for "graphql_operation"

    def analyze
      each_spec_file(Noir::LocatorKeys::GRAPHQL_OPERATION) do |path|
        content = read_file_content(path)
        Noir::GraphqlOperationParser.parse_content(path, content).each { |ep| @result << ep }
      end

      @result
    end
  end
end
