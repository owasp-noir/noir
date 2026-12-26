require "./python_source_index"

# What `PythonSourceIndex` leaves out: returned expressions, names read as plain
# values, and names bound other than by an assignment, parameter, `def` or import.
class Noir::PythonNameUses
  alias TS = TreeSitter

  CONTAINERS = %w[list tuple set pair]
  READERS    = CONTAINERS + %w[argument_list keyword_argument assignment return_statement for_statement conditional_expression boolean_operator default_parameter typed_default_parameter]
  BINDERS    = {"for_statement" => "left", "for_in_clause" => "left", "augmented_assignment" => "left", "as_pattern" => "alias", "lambda" => "parameters"}

  # `kept`: read into a container, by a literal or `.append`.
  record Value, text : String, scope : Int32?, start_byte : Int32, kind : String, kept : Bool = false

  getter returns = [] of Value
  getter values = [] of Value
  @shadows = Set(Tuple(String, Int32?)).new

  def initialize(source : String)
    TS.parse_python(source) { |root| visit(root, source, nil) }
  end

  # Whether `name` may hold something in `scope` that no assignment shows.
  # `global` and `nonlocal` names are recorded for every scope, as row -1.
  def shadowed?(name : String, scope : Int32?) : Bool
    @shadows.includes?({name, scope}) || @shadows.includes?({name, -1})
  end

  private def visit(node : LibTreeSitter::TSNode, source : String, scope : Int32?) : Nil
    kind = TS.node_type(node)
    body = TS.field(node, "body").try(&.id) if kind.in?("function_definition", "class_definition")
    label = TS.field(node, kind == "assignment" ? "left" : "name").try(&.id) if READERS.includes?(kind)
    everywhere = kind.in?("global_statement", "nonlocal_statement")
    bound = everywhere ? node : BINDERS[kind]?.try { |field| TS.field(node, field) }
    bound = TS.field(node, "left").try { |left| left if TS.node_type(left).ends_with?("_pattern") || TS.node_type(left) == "pattern_list" } if kind == "assignment"
    bound.try { |part| TS.walk(part) { |item| @shadows << {TS.node_text(item, source), everywhere ? -1 : scope} if TS.node_type(item) == "identifier" } }
    TS.first_named_arg(node).try { |item| @returns << value(TS.unwrap_expression(item), source, scope) } if kind == "return_statement"
    kept = CONTAINERS.includes?(kind) || (kind == "argument_list" && EntryPointSyntax.field_text(TS.parent(node) || node, "function", source).ends_with?(".append"))
    TS.each_named_child(node) do |child|
      @values << value(child, source, scope, kept) if READERS.includes?(kind) && child.id != label && TS.node_type(child).in?("identifier", "attribute")
      visit(child, source, body == child.id ? TS.node_start_row(node) : scope)
    end
  end

  private def value(node : LibTreeSitter::TSNode, source : String, scope : Int32?, kept : Bool = false) : Value
    Value.new(TS.node_text(node, source), scope, LibTreeSitter.ts_node_start_byte(node).to_i, TS.node_type(node), kept)
  end
end
