require "../models/output_builder"

@[Noir::OutputFormat(name: "markdown-summary", description: "Markdown summary for CI", order: 62, structured: true)]
class OutputBuilderMarkdownSummary < OutputBuilder
  # Count only fixed labels. A project with unique methods or rule names
  # cannot grow the summary or insert Markdown into a CI job summary.
  private METHODS    = %w[GET POST PUT PATCH DELETE HEAD OPTIONS CONNECT TRACE QUERY]
  private SEVERITIES = PassiveScanSeverity::SEVERITY_LEVELS.keys

  def print(endpoints : Array(Endpoint), passive_results : Array(PassiveScanResult) = [] of PassiveScanResult)
    methods = Hash(String, Int32).new(0)
    params = 0_i64
    endpoints.each do |endpoint|
      method = endpoint.method
      methods[METHODS.includes?(method) ? method : "Other"] += 1
      params += endpoint.params.size
    end
    severities = Hash(String, Int32).new(0)
    passive_results.each do |result|
      severity = result.info.severity
      severities[SEVERITIES.includes?(severity) ? severity : "Other"] += 1
    end

    stream_document(rows: 2) do |io|
      io.puts "## Noir scan summary"
      unless analyzer_failures.empty?
        io.puts "\n> **Incomplete scan.** Some analyzers reported errors."
      end
      io.puts "\n| Endpoints | Parameters | Passive findings | Analyzer errors |"
      io.puts "| ---: | ---: | ---: | ---: |"
      io << "| " << endpoints.size << " | " << params << " | " << passive_results.size << " | " << analyzer_failures.size << " |\n"
      breakdown(io, "Method", METHODS, methods)
      breakdown(io, "Severity", SEVERITIES, severities)
    end
  end

  private def breakdown(io, label, labels, counts)
    return if counts.empty?

    io << "\n| " << label << " | Count |\n| --- | ---: |\n"
    labels.each do |key|
      io << "| " << key << " | " << counts[key] << " |\n" if counts.has_key?(key)
    end
    io << "| Other | " << counts["Other"] << " |\n" if counts.has_key?("Other")
  end
end
