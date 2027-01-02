require "../models/output_builder"
require "../models/endpoint"
require "./markdown_cell"

@[Noir::OutputFormat(name: "markdown-table", description: "Markdown table", order: 60, structured: true)]
class OutputBuilderMarkdownTable < OutputBuilder
  include OutputBuilderMarkdownCell

  def print(endpoints : Array(Endpoint))
    stream_document(rows: endpoints.size) { |io| write_table(io, endpoints) }
  end

  private def write_table(io : IO, endpoints : Array(Endpoint)) : Nil
    show_project = endpoints.any? { |endpoint| !report_projects(endpoint).empty? }
    show_path = any_to_bool(@options["include_path"]?)
    show_owners = endpoints.any?(&.ownership.try(&.present?))
    columns = ["Endpoint", "Protocol", "Params"]
    columns << "Project" if show_project
    columns << "Source" if show_path
    columns << "Owners" if show_owners
    io.puts "| #{columns.join(" | ")} |"
    io.puts "| #{columns.map { |column| "-" * column.size }.join(" | ")} |"

    endpoints.each do |endpoint|
      io << "| "
      write_code_span(io, sanitize_code_span_cell("#{endpoint.method} #{endpoint.url}"))
      io << " | " << sanitize_text_cell(endpoint.protocol) << " | "
      if endpoint.params.empty?
        io << '-'
      else
        endpoint.params.each do |param|
          content = sanitize_code_span_cell("#{param.name} (#{param.param_type})")
          write_code_span(io, content)
          io << ' '
        end
      end

      io << " | " << sanitize_text_cell(report_projects(endpoint)) if show_project
      if show_path
        io << " | "
        endpoint.details.code_paths.join(io, "<br>") do |location, output|
          line = location.line
          path = line ? "#{location.path}:#{line}" : location.path
          write_code_span(output, sanitize_code_span_cell(path))
        end
      end
      io << " | " << markdown_ownership(endpoint.ownership) if show_owners
      io.puts " |"
    end
  end
end
