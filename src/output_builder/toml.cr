require "../models/output_builder"
require "../models/endpoint"
require "./toml_serializer"

@[Noir::OutputFormat(name: "toml", description: "TOML", order: 50, structured: true)]
class OutputBuilderToml < OutputBuilder
  include OutputBuilderTomlSerializer

  def print(endpoints : Array(Endpoint), passive_results : Array(PassiveScanResult) = [] of PassiveScanResult)
    stream_document(rows: report_rows(endpoints, passive_results)) do |io|
      sections = report_document(endpoints, passive_results)
      sections.each do |name, entries|
        write_toml_tables(io, name.to_s, entries)
      end
      # No tables to emit. Preserve the old puts("") for an empty report.
      io.puts if sections.values.all?(&.empty?)
    end
  end
end
