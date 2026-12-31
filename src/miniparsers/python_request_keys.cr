require "./python_route_extractor_ts"
require "./python_key_expression"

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
    kind.in?("identifier", "attribute", "binary_operator", "string", "concatenated_string", "call", "subscript")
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
        name = TS.node_text(param, source)
        return if params.includes?(name)
        params << name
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
    return bounded(lookup.call(text)) if plain_reference?(text)
    plan = expression_plan(text) || return
    evaluate_plan(plan, lookup, functions)
  end

  private def children(node : Node) : Array(Node)
    parts = [] of Node
    TS.each_named_arg(node) { |part| parts << part }
    parts
  end
end
