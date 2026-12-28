require "./python_route_extractor_ts"

# Request keys must be concrete. Route templates can retain a placeholder
# for a dynamic interpolation, but that would invent a parameter name here.
module Noir::PythonRequestKeys
  extend self
  alias TS = TreeSitter
  alias Node = LibTreeSitter::TSNode
  alias Lookup = Proc(String, String?)
  alias Functions = Proc(String, Helper?)
  record Helper, params : Array(String), expression : String, globals : Hash(String, String)

  MAX_SIZE = 4096

  def expression?(kind : String) : Bool
    kind.in?("identifier", "attribute", "binary_operator", "string", "concatenated_string", "call")
  end

  # Accept only plain, synchronous helpers consisting of a single return.
  # Store text, never a node borrowed from the defining file's tree.
  def helper(source : String, globals : Hash(String, String)) : Helper?
    return if source.bytesize > MAX_SIZE
    TS.parse_python(source) do |root|
      return if TS.node_has_error?(root) || TS.named_arg_count(root) != 1
      function = TS.first_named_arg(root) || return
      return unless TS.node_type(function) == "function_definition" && source.starts_with?("def ")
      parameters = TS.field(function, "parameters") || return
      params = [] of String
      children(parameters).each do |param|
        return unless TS.node_type(param) == "identifier"
        params << TS.node_text(param, source)
      end
      body = TS.field(function, "body") || return
      return unless TS.named_arg_count(body) == 1
      statement = TS.first_named_arg(body) || return
      return unless TS.node_type(statement) == "return_statement"
      value = TS.first_named_arg(statement) || return
      return Helper.new(params, TS.node_text(value, source), globals)
    end
    nil
  end

  def resolve(text : String, lookup : Lookup, functions : Functions? = nil) : String?
    return if text.bytesize > MAX_SIZE
    return lookup.call(text) if text.matches?(/\A\w+(?:\.\w+)*\z/)
    source = "(#{text})"
    TS.parse_python(source) do |root|
      return if TS.node_has_error?(root) || TS.named_arg_count(root) != 1
      statement = TS.first_named_arg(root) || return
      node = TS.first_named_arg(statement) || return
      return evaluate(node, source, lookup, functions, 0)
    end
    nil
  end

  private def children(node : Node) : Array(Node)
    parts = [] of Node
    TS.each_named_arg(node) { |part| parts << part }
    parts
  end

  private def evaluate(node : Node, source : String, lookup : Lookup, functions : Functions?, depth : Int32) : String?
    return if depth > 16
    node = TS.unwrap_expression(node)
    case TS.node_type(node)
    when "identifier", "attribute"
      lookup.call(TS.node_text(node, source))
    when "string"
      TreeSitterPythonRouteExtractor.string_literal(node, source) || interpolate(node, source, lookup)
    when "binary_operator", "concatenated_string"
      if TS.node_type(node) == "binary_operator"
        op = TS.field(node, "operator") || return
        return unless TS.node_text(op, source) == "+"
      end
      buffer = String::Builder.new
      children(node).each do |part|
        value = evaluate(part, source, lookup, functions, depth + 1) || return
        return if buffer.bytesize + value.bytesize > MAX_SIZE
        buffer << value
      end
      buffer.to_s
    when "call"
      invoke(node, source, lookup, functions, depth) if functions
    end
  end

  private def invoke(node, source, lookup, functions, depth) : String?
    callee = TS.field(node, "function") || return
    name = TS.node_text(callee, source)
    return unless name.matches?(/\A\w+(?:\.\w+)?\z/)
    fn = functions.call(name) || return
    args = TS.field(node, "arguments") || return
    return unless TS.named_arg_count(args) == fn.params.size
    values = {} of String => String
    children(args).each do |arg|
      if TS.node_type(arg) == "keyword_argument"
        key = TS.node_text(TS.field(arg, "name") || return, source)
        return unless fn.params.includes?(key)
        arg = TS.field(arg, "value") || return
      else
        key = fn.params[values.size]
      end
      return if values.has_key?(key)
      values[key] = evaluate(arg, source, lookup, nil, depth + 1) || return
    end
    # Resolve globals in the callee's module. No further calls are allowed.
    lookup_local = Lookup.new do |key|
      values.has_key?(key.partition('.')[0]) ? values[key]? : fn.globals[key]?
    end
    resolve(fn.expression, lookup_local)
  end

  private def interpolate(node, source, lookup) : String?
    buffer = String::Builder.new
    children(node).each do |child|
      case TS.node_type(child)
      when "string_start"
        return unless TS.node_text(child, source).matches?(/\A[fF]['"]/)
      when "string_content"
        text = TS.node_text(child, source)
        return if text.includes?('\\') || text.includes?('{') || text.includes?('}')
        buffer << text
      when "interpolation"
        field = TS.node_text(child, source).match(/\A\{\s*(\w+(?:\.\w+)*)\s*\}\z/) || return
        value = lookup.call(field[1]) || return
        buffer << value
      end
      return if buffer.bytesize > MAX_SIZE
    end
    buffer.to_s
  end
end
