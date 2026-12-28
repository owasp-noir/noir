require "./ruby_source_index"

# Whether a Ruby expression holds a string, or strings, as far as its own file and
# constants show, for a DSL that takes a path or conditions in one place. What a
# method returns or an instance variable holds is set elsewhere, so it is not told.
class Noir::RubyStringExpression
  alias TS = TreeSitter
  alias AST = EntryPointSyntax
  alias Node = LibTreeSitter::TSNode

  BLOCKS   = %w[block do_block lambda]
  REPEATED = BLOCKS + %w[for while until while_modifier until_modifier]
  SCOPES   = %w[program class module singleton_class method singleton_method]
  BRANCHES = RubySourceIndex::BRANCHES + REPEATED + %w[then else elsif when ensure binary]
  # Methods that give a string, or strings, of a string or strings.
  METHODS = %w[freeze dup clone itself + -@ +@ * % strip chomp chop downcase upcase sub gsub delete_suffix delete_prefix squeeze tr presence concat reverse sort uniq compact first last sample fetch]

  # Tells it of `source`. `constants` tells it of a constant.
  def self.string?(source : String, constants : Proc(String, Bool)) : Bool
    TS.parse_ruby(source) { |root| return new(source, constants).string?(root) }
  end

  # Those of `calls` in `source`, by first byte, whose first argument holds one.
  # The block gives what tells of the constants that a call sees.
  def self.given(source : String, calls : Array(RubySourceIndex::Call), & : RubySourceIndex::Call -> Proc(String, Bool)) : Set(Int32)
    found = Set(Int32).new
    return found if calls.empty?
    TS.parse_ruby(source) do |root|
      calls.each do |call|
        node = AST.arguments(LibTreeSitter.ts_node_named_descendant_for_byte_range(root, call.start_byte, call.end_byte)).first? || next
        found << call.start_byte.to_i if new(source, yield(call)).string?(node)
      end
    end
    found
  end

  def initialize(@source : String, @constants : Proc(String, Bool), @steps = 0)
  end

  # Of several values it may have, one string is enough.
  def string?(node : Node?) : Bool
    return false if node.nil? || (@steps += 1) > 500 # ends what leans on itself
    case TS.node_type(node)
    when "string", "chained_string", "string_array", "heredoc_beginning" then true
    when "array"                                                         then children(node).any? { |item| string?(item) }
    when "program", "parenthesized_statements", "then", "else", "in"     then string?(children(node).last?)
    when "conditional", "if", "unless", "elsif"                          then string?(TS.field(node, "consequence")) | string?(TS.field(node, "alternative"))
    when "assignment"                                                    then string?(TS.field(node, "right"))
    when "unary"                                                         then string?(TS.field(node, "operand"))
    when "constant", "scope_resolution"                                  then @constants.call(TS.node_text(node, @source))
    when "identifier"                                                    then variable?(node, TS.node_text(node, @source))
    when "element_reference"
      TS.field(node, "object").try { |object| TS.node_text(object, @source) == "ENV" || string?(object) } || false
    when "binary"
      AST.field_text(node, "operator", @source).in?("||", "or", "+") && string?(TS.field(node, "left")) | string?(TS.field(node, "right"))
    when "call"
      name, receiver = AST.field_text(node, "method", @source), TS.field(node, "receiver") || return false
      name.in?("to_s", "join") || (name == "fetch" && TS.node_text(receiver, @source) == "ENV") || (name.in?(METHODS) && string?(receiver))
    else false
    end
  end

  # Whether what may reach the variable at `node` has a string: its last
  # assignment that always runs, each other one that may, or for the parameter of
  # a block what is iterated.
  private def variable?(node : Node, name : String) : Bool
    scope = TS.parent(node) || return false
    until TS.node_type(scope).in?(SCOPES)
      outer = TS.parent(scope) || return false
      params = RubyParameterBindings.names(TS.field(scope, "parameters"), @source)
      if params.includes?(name)
        # Of several, each is a part of what is iterated.
        return params.size == 1 && AST.field_text(outer, "method", @source).starts_with?("each") && string?(TS.field(outer, "receiver"))
      end
      scope = outer
    end
    found = [] of Bool
    assignments(scope, name, LibTreeSitter.ts_node_start_byte(node), false, found)
    found.includes?(true)
  end

  private def assignments(node : Node, name : String, at : UInt32, maybe : Bool, found : Array(Bool)) : Nil
    children(node).each do |child|
      kind = TS.node_type(child)
      break if LibTreeSitter.ts_node_start_byte(child) >= at
      around = LibTreeSitter.ts_node_end_byte(child) > at
      # A variable first set in another block, or its parameter, is not this one.
      next if kind.in?(SCOPES) || (!around && kind.in?(BLOCKS) && (found.empty? || RubyParameterBindings.names(TS.field(child, "parameters"), @source).includes?(name)))
      assignments(child, name, at, maybe || (!around && kind.in?(BRANCHES)), found)
      # What follows in a block or a loop may have run before.
      TS.walk(child) { |part| found << !!sets?(part, name) if LibTreeSitter.ts_node_start_byte(part) > at && !sets?(part, name).nil? } if around && kind.in?(REPEATED)
      next if (around && kind != "for") || (value = sets?(child, name)).nil?
      found.clear unless maybe || kind != "assignment"
      found << value
    end
  end

  # Whether `node` sets the variable to a string. nil when it does not set it.
  private def sets?(node : Node, name : String) : Bool?
    return unless (kind = TS.node_type(node)).in?("assignment", "operator_assignment", "for")
    left = TS.field(node, kind == "for" ? "pattern" : "left") || return
    return string?(kind == "for" ? TS.field(node, "value") : TS.field(node, "right")) if TS.node_text(left, @source) == name
    false if TS.node_type(left) == "left_assignment_list" && TS.node_text(left, @source).matches?(/\b#{name}\b/)
  end

  private def children(node : Node) : Array(Node)
    Array(Node).new.tap { |nodes| TS.each_named_arg(node) { |child| nodes << child } }
  end
end
