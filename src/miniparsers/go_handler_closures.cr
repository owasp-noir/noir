require "../ext/tree_sitter/tree_sitter"
require "./go_binding"

# A route may register a local function value instead of spelling the
# closure inline. Resolve the name at the call, not at the end of the file.
class Noir::GoHandlerClosures
  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode
  record Closure, source : String, row : Int32
  record Binding, slot : Int32, closure : Closure?
  alias Index = Hash({Int32, String}, Closure)

  @names = Set(String).new
  @uses = Hash(Int32, Set(String)).new
  @active = Hash(String, Binding).new
  @changes = [] of Tuple(String, Binding?)
  getter resolved = Index.new

  def initialize(@source : String, routes, middleware = nil)
    # The common inline registration has no local function assignment.
    # Keep comments between the assignment and the literal eligible.
    return unless @source.matches?(%r{=\s*(?:\(\s*)*(?:func\b|/)})
    routes.each do |route|
      register(route.offset, route.handler_args)
    end
    middleware.try &.sites.each do |site|
      register(site.offset, site.args) if site.verb.in?("Group", "Use")
    end
    TS.parse_go(@source) { |root| visit(root) } unless @names.empty?
  end

  private def register(offset, args)
    args.each do |arg|
      next unless arg.matches?(Noir::GoBinding::IDENT)
      @names << arg
      (@uses[offset] ||= Set(String).new) << arg
    end
  end

  # Restore only changed names on block exit. Copying all live handlers
  # per closure would make a long sequence of declarations quadratic.
  private def visit(node : Node, parent = "", flow_start = 0) : Nil
    kind = TS.node_type(node)
    if kind.in?("block", "func_literal", "function_declaration", "method_declaration", "function_type",
         "if_statement", "for_statement", "expression_case", "type_case", "default_case", "communication_case")
      boundary = @changes.size
    end
    # A plain block restores declarations, but assignments to an outer
    # variable survive it. Keep branches and nested functions isolated.
    if boundary && !(kind == "block" && parent.in?("block", "statement_list"))
      flow_start = boundary
    end
    if kind == "call_expression" && (names = @uses[LibTreeSitter.ts_node_end_byte(node).to_i]?)
      names.each do |name|
        if closure = @active[name]?.try(&.closure)
          @resolved[{LibTreeSitter.ts_node_end_byte(node).to_i, name}] = closure
        end
      end
    end
    TS.each_named_child(node) { |child| visit(child, kind, flow_start) if LibTreeSitter.ts_node_named_child_count(child) > 0 }
    case kind
    when "short_var_declaration", "assignment_statement"
      bind(node, "left", "right", kind == "assignment_statement" ? flow_start : nil)
    when "var_spec", "parameter_declaration"
      bind(node, "name", "value")
    end
    if boundary
      while @changes.size > boundary
        name, old = @changes.pop
        if old
          @active[name] = old
        else
          @active.delete(name)
        end
      end
    end
  end

  private def bind(node, left, right, assignment_scope : Int32? = nil)
    target = TS.field(node, left) || return
    name = TS.node_text(target, @source)
    return unless @names.includes?(name)
    values = TS.field(node, right)
    value = TS.first_named_arg(values).try { |arg| TS.unwrap_expression(arg) } if values && TS.named_arg_count(values) == 1
    if value && TS.node_type(value) == "func_literal"
      closure = Closure.new(TS.node_text(value, @source), TS.node_start_row(value))
    end
    old = @active[name]?
    if assignment_scope && old && old.slot >= assignment_scope
      slot = old.slot
    else
      slot = @changes.size
      @changes << {name, old}
    end
    @active[name] = Binding.new(slot, closure)
  end
end
