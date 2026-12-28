require "./python_source_index"

# What receives each call and name of a Python file as a value. An expression
# that is not known to pass its value on unchanged, or to drop it, leaves a mark.
class Noir::PythonValueSlots
  alias TS = TreeSitter
  alias Span = Tuple(Int32, Int32)

  # Nodes that pass a value on as it is, and nodes that never do.
  TRANSPARENT = %w[parenthesized_expression list_splat boolean_operator await]
  DROPPED     = /\A(?:module|block|(?!match)\w+_statement|(?!case|for)\w+_clause|with_item|decorat\w+|\w*parameters|type(?:d_parameter)?|argument_list|comparison_operator|not_operator|string|interpolation)\z/

  # A binding of `name`, the list of that name if `grown`, or the argument of
  # `call` with that keyword or position. A `return` binds `()` at its
  # function's row, a loop or `with` its target at row -1, and any other `row` is
  # that of the statement. Anything may read a `stored` value, such as one in a
  # list, class body or foreign attribute. An `unsure` one may not arrive as it is.
  record Slot, name : String, row : Int32, scope : Int32?, grown : Bool = false, stored : Bool = false, call : Span? = nil, unsure : Bool = false
  record Name, text : String, scope : Int32?, row : Int32, slot : Slot
  # `scope` is the function or class that a call's names are looked up from,
  # `hidden` the names that comprehensions and lambdas bind around it. Of a call
  # with `opened`, only the `routes` attribute is read.
  record Call, slot : Slot?, scope : Int32?, hidden : Array(String), opened : Bool = false

  getter calls = {} of Span => Call
  getter names = [] of Name
  getter targets = Set(String).new # of loops and `with`

  def initialize(@source : String)
    TS.parse_python(@source) { |root| visit(root, nil, nil, nil, 0, [] of String) }
  end

  # `closure` is the scope whose names a nested function can read.
  private def visit(node : LibTreeSitter::TSNode, slot : Slot?, scope : Int32?, closure : Int32?, row : Int32, hidden : Array(String)) : Nil
    kind = TS.node_type(node)
    row = TS.node_start_row(node) if kind.ends_with?("_statement") || kind.in?("assignment", "named_expression")
    skipped = nil
    case kind
    when "identifier", "attribute"
      name = TS.node_text(node, @source).lchop('*') # `*a.b` can be parsed as `(*a).b`
      @names << Name.new(name, scope, row, slot) if slot && !hidden.includes?(name.partition('.')[0])
      # `make().router` also passes on what `make()` holds.
      object = TS.field(node, "object") || return
      slot = name.matches?(/\A[\w.]+\z/) ? nil : slot.try { |item| text(node, "attribute").in?("routes", "router") ? item : item.copy_with(unsure: true) }
      visit(object, slot, scope, closure, row, hidden)
      if slot && text(node, "attribute") == "routes" && TS.node_type(object) == "call"
        span = {LibTreeSitter.ts_node_start_byte(object).to_i, LibTreeSitter.ts_node_end_byte(object).to_i}
        @calls[span]?.try { |call| @calls[span] = call.copy_with(opened: true) }
      end
      return
    when "import_statement", "import_from_statement", "future_import_statement"
      return
    when "call"
      return visit_call(node, slot, scope, closure, row, hidden)
    when "function_definition", "class_definition"
      # Defaults are read outside of the function.
      if parameters = TS.field(node, "parameters")
        visit(parameters, nil, scope, closure, row, hidden)
        skipped = parameters.id
      end
      scope = TS.node_start_row(node)
      closure = scope if kind == "function_definition"
    when "assignment", "augmented_assignment", "named_expression", "for_statement", "as_pattern"
      left = TS.field(node, "left") || TS.field(node, "name") || TS.field(node, "alias") || return
      target = TS.node_text(left, @source)
      # `a = b = value` and `f(b := value)` read `b`.
      @names << Name.new(target, scope, row, slot) if slot && kind != "as_pattern"
      stored = !target.matches?(/\A(?:self\.)?\w+\z/) || (scope != closure && kind != "named_expression")
      bound = kind.in?("for_statement", "as_pattern")
      slot = Slot.new(target, bound ? -1 : row, scope, kind == "augmented_assignment", stored, unsure: bound)
      @targets << target if bound
      skipped = left.id
    when "return_statement", "yield"
      slot = scope.try { |function| Slot.new("()", function, scope) }
    when "list", "tuple", "expression_list"
      slot = slot.try(&.copy_with(stored: true))
    when "binary_operator"
      slot = nil unless text(node, "operator") == "+"
    when "conditional_expression"
      # Next to nothing, a value has no other place.
      sole = {0, 2}.any? { |at| TS.node_text(LibTreeSitter.ts_node_named_child(node, at), @source).in?("None", "[]", "()") }
      slot = slot.try(&.copy_with(unsure: true)) unless sole
      skipped = LibTreeSitter.ts_node_named_child(node, 1).id
    when "lambda"
      slot = escape(slot, row, scope)
      scope = closure
      hidden += text(node, "parameters").scan(/\w+/).map(&.[0])
    when "list_comprehension", "generator_expression"
      TS.each_named_child(node) do |clause|
        next unless TS.node_type(clause) == "for_in_clause"
        # `[item for item in items]` passes on what `items` holds.
        same = slot if text(clause, "left") == text(node, "body")
        TS.field(clause, "right").try { |right| visit(right, same || escape(nil, row, scope), scope, closure, row, hidden) }
        hidden += text(clause, "left").scan(/\w+/).map(&.[0])
      end
      return TS.field(node, "body").try { |body| visit(body, slot.try(&.copy_with(stored: true)), closure, closure, row, hidden) }
    when DROPPED
      # `"package.module:app"` can name an app for an import at run time.
      name = TS.node_text(node, @source)[/\A["'](?:\w+\.)*\w+[.:](\w+)["']\z/, 1]? if kind == "string"
      @names << Name.new("?.#{name}", scope, row, slot) if slot && name
      slot = nil
    else
      slot = escape(slot, row, scope) unless TRANSPARENT.includes?(kind)
    end
    TS.each_named_child(node) { |child| visit(child, slot, scope, closure, row, hidden) unless child.id == skipped }
  end

  private def escape(slot : Slot?, row : Int32, scope : Int32?) : Slot
    (slot || Slot.new("?", row, scope)).copy_with(stored: true, unsure: true)
  end

  private def visit_call(node, slot, scope, closure, row, hidden) : Nil
    span = {LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i}
    @calls[span] = Call.new(slot, scope, hidden)
    function = TS.field(node, "function") || return
    visit(function, nil, scope, closure, row, hidden)
    arguments = TS.field(node, "arguments") || return
    grown = Slot.new(text(function, "object"), row, scope, true, true) if text(function, "attribute").in?("append", "extend", "insert")
    slot = grown || Slot.new("0", row, scope, call: span)
    return visit(arguments, slot, scope, closure, row, hidden) if TS.node_type(arguments) == "generator_expression"
    position = -1
    TS.each_named_arg(arguments) do |item|
      name = (position += 1).to_s
      case TS.node_type(item)
      when "list_splat"       then name = "*"
      when "keyword_argument" then name, item = text(item, "name"), TS.field(item, "value") || next
      end
      visit(item, grown || slot.copy_with(name: name), scope, closure, row, hidden)
    end
  end

  private def text(node : LibTreeSitter::TSNode, field : String) : String
    EntryPointSyntax.field_text(node, field, @source)
  end
end
