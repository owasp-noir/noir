require "../models/output_builder"
require "../models/endpoint"

@[Noir::OutputFormat(name: "yaml", description: "YAML", order: 20, structured: true)]
class OutputBuilderYaml < OutputBuilder
  def print(endpoints : Array(Endpoint), passive_results : Array(PassiveScanResult) = [] of PassiveScanResult)
    # Always emitted, empty included — see the note in `json.cr`.
    stream_document(rows: report_rows(endpoints, passive_results)) do |io|
      report_document(endpoints, passive_results).to_yaml(io)
    end
  end
end
