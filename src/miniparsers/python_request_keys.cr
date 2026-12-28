require "./python_route_extractor_ts"

# Request keys must be concrete. Route templates can retain a placeholder
# for a dynamic interpolation, but that would invent a parameter name here.
module Noir::PythonRequestKeys
  extend self
  alias TS = TreeSitter
  alias Node = LibTreeSitter::TSNode
  alias Lookup = Proc(String, String?)
  alias Functions = Proc(String, Helper?)
  alias Globals = Hash(String, String) | Lookup
  record Helper, params : Array(String), expression : String, globals : Globals

  def global(globals : Globals?, name : String) : String?
    globals.is_a?(Lookup) ? globals.call(name) : globals.try(&.[name]?)
  end

  MAX_SIZE = 4096

  def expression?(kind : String) : Bool
    kind.in?("identifier", "attribute", "binary_operator", "string", "concatenated_string", "call")
  end

  # Accept only plain, synchronous helpers consisting of a single return.
  # Store text, never a node borrowed from the defining file's tree.
  def helper(source : String, globals : Globals, *, replacement = false) : Helper?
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
      if replacement
        # A decorator may discard its argument and return a constant
        # zero-argument function. Never evaluate the original function.
        return unless params.size == 1 && TS.node_type(value) == "lambda"
        return if TS.field(value, "parameters")
        value = TS.field(value, "body") || return
        return unless TreeSitterPythonRouteExtractor.string_literal(value, source)
        params.clear
      end
      return Helper.new(params, TS.node_text(value, source), globals)
    end
    nil
  end

  # Only the built-in three-argument type with no bases and a literal
  # namespace. Descriptors, inheritance and custom metaclasses are opaque.
  def namespace(text : String) : Hash(String, String)?
    return if text.bytesize > MAX_SIZE
    TS.parse_python(text) do |root|
      return if TS.node_has_error?(root) || TS.named_arg_count(root) != 1
      statement = TS.first_named_arg(root) || return
      call = TS.first_named_arg(statement) || return
      return unless TS.node_type(call) == "call"
      return unless TS.node_text(TS.field(call, "function") || return, text) == "type"
      args = children(TS.field(call, "arguments") || return)
      return unless args.size == 3 && TreeSitterPythonRouteExtractor.string_literal(args[0], text)
      return unless TS.node_type(args[1]) == "tuple" && TS.named_arg_count(args[1]) == 0
      return unless TS.node_type(args[2]) == "dictionary"
      members = {} of String => String
      children(args[2]).each do |item|
        return unless TS.node_type(item) == "pair"
        name = TreeSitterPythonRouteExtractor.string_literal(TS.field(item, "key") || return, text) || return
        return if name.starts_with?("__") || members.has_key?(name)
        members[name] = TreeSitterPythonRouteExtractor.string_literal(TS.field(item, "value") || return, text) || return
      end
      return members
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
      callee = TS.field(node, "function") || return
      if TS.node_type(callee) == "attribute" && TS.node_text(callee, source).ends_with?(".join")
        receiver = TS.field(callee, "object") || return
        if separator = TreeSitterPythonRouteExtractor.string_literal(receiver, source)
          return join_strings(node, source, separator, lookup, depth)
        end
      end
      invoke(node, source, lookup, functions, depth) if functions
    end
  end

  private def join_strings(node, source, separator, lookup, depth) : String?
    args = TS.field(node, "arguments") || return
    return unless TS.named_arg_count(args) == 1
    parts = TS.first_named_arg(args) || return
    return unless TS.node_type(parts).in?("list", "tuple")
    buffer = String::Builder.new
    children(parts).each_with_index do |part, i|
      value = evaluate(part, source, lookup, nil, depth + 1) || return
      return if buffer.bytesize + (i.zero? ? 0 : separator.bytesize) + value.bytesize > MAX_SIZE
      buffer << separator unless i.zero?
      buffer << value
    end
    buffer.to_s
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
      values.has_key?(key.partition('.')[0]) ? values[key]? : global(fn.globals, key)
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
