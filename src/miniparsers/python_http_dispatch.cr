require "./python_source_index"

# Only comparisons and startswith calls in an if/elif condition dispatch a
# request. The consequence ends before the following elif, even on one line.
module Noir::PythonHttpDispatch
  extend self
  alias TS = TreeSitter
  alias AST = EntryPointSyntax
  alias Node = LibTreeSitter::TSNode

  record Branch, path : String, row : Int32, last : Int32

  def branches(source : String) : Array(Branch)
    result = [] of Branch
    TS.parse_python(source) do |root|
      TS.walk(root) do |node|
        next unless TS.node_type(node).in?("if_statement", "elif_clause")
        condition = TS.field(node, "condition") || next
        body = TS.field(node, "consequence") || next
        TS.walk(condition) do |expr|
          paths(expr, body, source).each do |path|
            next if !path.starts_with?('/') || path.includes?(' ') || path.size > 200
            result << Branch.new(path, TS.node_start_row(node), TS.node_end_row(body))
          end
        end
      end
    end
    result.uniq
  end

  private def paths(expr : Node, body : Node, source : String) : Array(String)
    hits = [] of String
    case TS.node_type(expr)
    when "call"
      function = TS.field(expr, "function") || return hits
      return hits unless AST.field_text(function, "attribute", source) == "startswith"
      return hits unless path_receiver?(AST.field_text(function, "object", source))
      arg = AST.arguments(expr).first? || return hits
      value = TreeSitterPythonRouteExtractor.string_literal(arg, source) || return hits
      if name = segment_name(body, source)
        value = "#{value.rstrip('/')}/{#{name}}"
      elsif value.ends_with?('/')
        value = "#{value.rstrip('/')}/*"
      end
      hits << value
    when "comparison_operator"
      operator = AST.field_text(expr, "operators", source)
      return hits unless operator.in?("==", "!=", "in", "not in")
      parts = [] of Node
      TS.each_named_arg(expr) { |part| parts << TS.unwrap_expression(part) }
      return hits unless parts.size == 2
      parts.reverse! unless path_receiver?(TS.node_text(parts.first, source))
      return hits unless path_receiver?(TS.node_text(parts.first, source))
      if operator.in?("in", "not in")
        return hits unless TS.node_type(parts.last).in?("list", "tuple", "set")
        TS.each_named_arg(parts.last) do |arg|
          TreeSitterPythonRouteExtractor.string_literal(arg, source).try { |path| hits << path }
        end
      else
        TreeSitterPythonRouteExtractor.string_literal(parts.last, source).try { |path| hits << path }
      end
    end
    hits
  end

  private def path_receiver?(receiver : String) : Bool
    return true if receiver == "self.path" || receiver == "urlparse(self.path).path"
    receiver.ends_with?(".path") && receiver.rchop(".path").downcase.matches?(/pars|url|path/)
  end

  private def segment_name(body : Node, source : String) : String?
    TS.each_named_arg(body) do |stmt|
      next unless TS.node_type(stmt) == "expression_statement"
      assignment = TS.first_named_arg(stmt) || next
      next unless TS.node_type(assignment) == "assignment"
      value = TS.field(assignment, "right") || next
      value = TS.field(value, "value") || value if TS.node_type(value) == "subscript"
      next unless TS.node_type(value) == "call"
      fn = TS.field(value, "function") || next
      next unless path_receiver?(AST.field_text(fn, "object", source))
      method = AST.field_text(fn, "attribute", source)
      if method.in?("split", "rsplit")
        arg = AST.arguments(value).first? || next
        next unless TreeSitterPythonRouteExtractor.string_literal(arg, source) == "/"
      elsif method != "removeprefix"
        next
      end
      return AST.field_text(assignment, "left", source)
    end
  end

  def inputs(source : String, method : String, branch : Branch, branches : Array(Branch)) : Array(Tuple(String, String))
    syntax = PythonSourceIndex.parse(source)
    write = method.in?("POST", "PUT", "PATCH")
    skipped = branches.reject { |other| (other.row..other.last).includes?(branch.row) }
    query = syntax.assignments.compact_map { |item| item.name if item.receiver.ends_with?(".query") }.to_set
    aliases = {"self.headers" => "header", "cookie" => "cookie", "cookies" => "cookie"}
    syntax.calls.each do |call|
      next if skipped.any? { |other| (other.row..other.last).includes?(call.row) }
      type = case call.name
             when "parse_qs"
               arg = call.argument(0, "qs").try(&.value) || next
               name = arg.split('.').first
               body = arg.starts_with?("self.rfile") || name.matches?(/\A(?:\w+_)?body(?:_(?:bytes|text|data|raw))?\z/)
               write && body && !query.includes?(name) && !arg.ends_with?(".query") ? "form" : "query"
             when "SimpleCookie" then "cookie"
             when "loads", "load"
               next unless write && call.receiver.in?("json", "orjson", "ujson")
               "json"
             else next
             end
      aliases[source.byte_slice(call.start_byte, call.end_byte - call.start_byte)] = type
      call.binding.try { |binding| aliases[binding] = type }
    end
    syntax.reads.compact_map do |read|
      next if skipped.any? { |other| (other.row..other.last).includes?(read.row) }
      type = aliases[read.receiver]? || next
      {read.key, type}
    end.uniq!
  end
end
