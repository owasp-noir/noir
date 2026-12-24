require "./python_source_index"

module Noir::TornadoRoutes
  extend self
  alias TS = TreeSitter
  alias AST = EntryPointSyntax
  alias Node = LibTreeSitter::TSNode

  record Route, row : Int32, pattern : String, prefix : String, format : String?, handler : String

  # Retain the spelling of regex escapes, including raw/f-string prefixes.
  # Resolve module constants only after the adapter has the import graph.
  def extract(source : String) : Array(Route)
    result = [] of Route
    TS.parse_python(source) do |root|
      names = Set(String).new
      lists = [] of Tuple(String, Node)
      TS.walk(root) do |node|
        case TS.node_type(node)
        when "assignment"
          value = TS.field(node, "right") || next
          value = TS.unwrap_expression(value)
          next unless TS.node_type(value).in?("list", "tuple")
          key = AST.field_text(node, "left", source)
          lists << {key, value}
          names << key if handler_table?(key)
        when "call"
          function = TS.field(node, "function") || next
          name = TS.node_text(function, source).split('.').last
          next unless name.in?("Application", "add_handlers")
          args = AST.arguments(node)
          kw = args.find { |arg| TS.node_type(arg) == "keyword_argument" && AST.field_text(arg, "name", source) == "handlers" }
          table = kw ? TS.field(kw, "value") : args[name == "Application" ? 0 : 1]?
          next unless table
          table = TS.unwrap_expression(table)
          if TS.node_type(table) == "identifier"
            names << TS.node_text(table, source)
          elsif TS.node_type(table).in?("list", "tuple")
            collect(table, source, result)
          end
        end
      end
      lists.each { |name, table| collect(table, source, result) if names.includes?(name) }
    end
    result.sort_by!(&.row)
  end

  private def handler_table?(name : String) : Bool
    key = name.downcase
    key == "patterns" || %w[handlers routes urls url_patterns urlpatterns].any? { |suffix| key.ends_with?(suffix) }
  end

  private def collect(table : Node, source : String, result : Array(Route)) : Nil
    TS.each_named_arg(table) do |entry|
      case TS.node_type(entry)
      when "tuple"
        args = [] of Node
        TS.each_named_arg(entry) { |item| args << item }
      when "call"
        name = AST.field_text(entry, "function", source).split('.').last
        next unless name.in?("url", "URLSpec")
        args = AST.arguments(entry)
      else
        next
      end
      next unless args.size >= 2
      pattern = TS.unwrap_expression(args[0])
      handler = TS.unwrap_expression(args[1])
      next unless TS.node_type(handler).in?("attribute", "identifier")
      ref = TS.node_text(handler, source)
      next unless ref.split('.').last[0]?.try(&.ascii_uppercase?)
      format = nil
      if TS.node_type(pattern) == "binary_operator" && AST.field_text(pattern, "operator", source) == "%"
        format = AST.field_text(pattern, "right", source)
        pattern = TS.field(pattern, "left") || next
      end
      next unless TS.node_type(pattern) == "string"
      start = TS.first_named_arg(pattern) || next
      quote = TS.node_text(start, source)
      prefix = quote.rstrip(%q('"))
      width = quote.bytesize - prefix.bytesize
      raw = TS.node_text(pattern, source)
      next if width < 1 || raw.bytesize < quote.bytesize + width
      value = raw.byte_slice(quote.bytesize, raw.bytesize - quote.bytesize - width)
      result << Route.new(TS.node_start_row(entry), value, prefix, format, ref)
    end
  end
end
