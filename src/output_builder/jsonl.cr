require "../models/output_builder"
require "../models/endpoint"
require "../models/passive_scan"

@[Noir::OutputFormat(name: "jsonl", description: "JSON Lines", order: 40, structured: true)]
class OutputBuilderJsonl < OutputBuilder
  # Passive findings were dropped from JSONL entirely (only the JSON builder
  # mapped them). Emit each finding on its own line after the endpoints so a
  # `-P` scan's secrets/etc. survive the JSONL pipeline. Consumers tell the
  # two apart by shape (endpoints carry url/method, findings carry id/info).
  #
  # Analyzer failures follow the same way, one `{"tech", "message"}` line
  # each, so a degraded scan is visible in JSONL too. A clean scan writes
  # none, which keeps the stream unchanged for the common case.
  def print(endpoints : Array(Endpoint), passive_results : Array(PassiveScanResult) = [] of PassiveScanResult)
    rows = report_rows(endpoints, passive_results)
    return if rows.zero?

    # start_document checks that the previous value is complete. Defer
    # end_document (which flushes the IO) to keep small lines batched.
    stream_document(rows: rows) { |io| write_lines(io, endpoints, passive_results) }
  end

  private def write_lines(io : IO, endpoints, passive_results)
    json = JSON::Builder.new(io)
    {endpoints, passive_results, analyzer_failures}.each do |records|
      records.each do |record|
        json.start_document
        record.to_json(json)
        io.puts
      end
    end
    json.end_document
  end
end
