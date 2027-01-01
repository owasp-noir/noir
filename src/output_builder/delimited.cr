require "csv"
require "../models/output_builder"

# Both formats use one physical line per record, with stable columns even
# when there are no endpoints or the report contains only errors.
abstract class OutputBuilderDelimited < OutputBuilder
  private COLUMNS = %w[record_type method url protocol params tags project technology source rule_id severity message]

  protected abstract def separator : Char

  def print(endpoints : Array(Endpoint), passive_results : Array(PassiveScanResult) = [] of PassiveScanResult)
    show_path = any_to_bool(@options["include_path"]?)
    stream_document(rows: report_rows(endpoints, passive_results)) do |io|
      CSV.build(io, separator: separator) do |csv|
        csv.row(COLUMNS)
        endpoints.each do |endpoint|
          write_row(csv, "endpoint",
            method: endpoint.method, url: endpoint.url, protocol: endpoint.protocol,
            params: endpoint.params.join(", ") { |param| "#{param.name} (#{param.param_type})" },
            tags: endpoint.tags.join(", ", &.name), project: report_projects(endpoint),
            technology: endpoint.details.technology || "", source: show_path ? source_paths(endpoint) : "")
        end
        passive_results.each do |result|
          write_row(csv, "passive_result", source: "#{result.file_path}:#{result.line_number}",
            rule_id: result.id, severity: result.info.severity, message: result.info.name)
        end
        analyzer_failures.each do |failure|
          write_row(csv, "error", technology: failure.tech, message: failure.message)
        end
      end
    end
  end

  private def source_paths(endpoint : Endpoint) : String
    endpoint.details.code_paths.join(", ") do |location|
      location.line ? "#{location.path}:#{location.line}" : location.path
    end
  end

  private def write_row(csv : CSV::Builder, record_type : String, *, method = "", url = "", protocol = "",
                        params = "", tags = "", project = "", technology = "", source = "",
                        rule_id = "", severity = "", message = "") : Nil
    csv.row(record_type, cell(method), cell(url), cell(protocol), cell(params), cell(tags),
      cell(project), cell(technology), cell(source), cell(rule_id), cell(severity), cell(message))
  end

  # CSV quoting alone does not prevent spreadsheet formula evaluation.
  # Keep control characters visible and protect formula prefixes even
  # when a spreadsheet trims leading whitespace on import.
  private def cell(value : String) : String
    return value if value.empty?

    text = escape_control_chars(value)
    case text.lstrip[0]?
    when '=', '+', '-', '@', '＝', '＋', '－', '＠'
      "'#{text}"
    else
      text
    end
  end
end
