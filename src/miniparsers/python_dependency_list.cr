require "./python_source_index"

# Resolve the expressions in a FastAPI dependencies sequence at the
# statements that created them. Never evaluate application code.
class Noir::PythonDependencyList
  private alias TS = TreeSitter
  private alias Index = PythonSourceIndex

  record Entry, expression : String, scope : Int32?, row : Int32
  private record Part, text : String, sequence : Bool

  private record History, stop : Int32, additions : Array(Index::Call)

  getter index : Index
  @history = Hash(Int32, History).new
  @parts = Hash(Tuple(String, Bool), Array(Part)).new
  @entries = [] of Entry
  @remaining = 256

  def initialize(@index : Index)
  end

  def resolve(expression : String, scope : Int32?, row : Int32) : Array(Entry)
    @entries = [] of Entry
    @remaining = 256
    expand(expression, scope, row, 0)
    @entries
  end

  # Parse each expression on its own. Release the tree before following
  # a binding so a long chain cannot hold multiple parser slots.
  private def expand(expression, scope, row, depth, sequence = true) : Nil
    return if depth > 12 || @remaining <= 0 || expression.bytesize > 65_536
    key = {expression, sequence}
    parts = @parts[key]? || ExtractionResultCache.store_capped(@parts, key, parse(expression, sequence), 256)
    parts.each do |part|
      break if @remaining <= 0
      @remaining -= 1
      if part.text.matches?(/\A[A-Za-z_]\w*\z/)
        binding = @index.visible_binding(part.text, scope, row)
        next unless binding.is_a?(Index::Assignment) && binding.branch.always?
        next if binding.conditional
        if part.sequence
          expand_collection(binding, row, depth + 1)
        elsif binding.kind == "call"
          @entries << Entry.new(binding.value, binding.scope, binding.row)
        end
      else
        @entries << Entry.new(part.text, scope, row)
      end
    end
  end

  private def parse(expression, sequence) : Array(Part)
    parts = [] of Part
    TS.parse_python(expression) do |root|
      next if TS.node_has_error?(root)
      statement = TS.first_named_arg(root) || next
      node = TS.first_named_arg(statement) || next
      collect(node, expression, sequence, parts, 0)
    end
    parts
  end

  private def collect(node, source, sequence, parts, depth) : Nil
    return if depth > 24 || parts.size >= 256
    case TS.python_node_type(node)
    when "parenthesized_expression"
      collect(TS.first_named_arg(node) || return, source, sequence, parts, depth + 1)
    when "list", "tuple"
      return unless sequence
      TS.each_named_arg(node) { |child| collect(child, source, false, parts, depth + 1) }
    when "list_splat"
      collect(TS.first_named_arg(node) || return, source, true, parts, depth + 1)
    when "binary_operator"
      return unless sequence && TS.node_text(TS.field(node, "operator") || return, source) == "+"
      TS.each_named_arg(node) { |child| collect(child, source, true, parts, depth + 1) }
    when "identifier"
      parts << Part.new(TS.node_text(node, source), sequence)
    when "call"
      parts << Part.new(TS.node_text(node, source), false) unless sequence
    end
  end

  # Only straight-line append and extend are additive. An unknown write
  # or escape could have removed any of the earlier entries.
  private def expand_collection(binding, row, depth) : Nil
    return unless binding.kind.in?("list", "tuple", "binary_operator", "parenthesized_expression")
    # Tuples are immutable. Passing a tuple to list.extend does not
    # invalidate its contents at the next registration.
    if binding.kind == "tuple"
      expand(binding.value, binding.scope, binding.row, depth)
      return
    end
    changes = @history[binding.start_byte]? || ExtractionResultCache.store_capped(
      @history, binding.start_byte, history(binding), 256)
    return if changes.stop < row
    expand(binding.value, binding.scope, binding.row, depth)
    changes.additions.each do |call|
      break if call.row >= row || @remaining <= 0
      expand(call.args.first.value, call.scope, call.row, depth, sequence: call.name == "extend")
    end
  end

  # Scan once per list definition, even when thousands of routes use it.
  private def history(binding) : History
    name, scope = binding.name, binding.scope
    stop = Int32::MAX
    additions = [] of Index::Call
    subscript = "#{name}["
    @index.assignments.each do |other|
      next unless other.scope == scope && binding.row <= other.row < stop
      stop = other.row if other.name.starts_with?(subscript) || other.value == name
    end
    @index.attributes.each do |attr|
      next if attr.invoked
      stop = attr.row if attr.receiver == name && attr.scope == scope && binding.row <= attr.row < stop
    end
    @index.subscript_deletions.try &.each do |owner, local, row|
      stop = row if owner == name && local == scope && binding.row <= row < stop
    end
    @index.invalidations.each do |write|
      stop = write.row if write.scope == scope && binding.row <= write.row < stop && write.names.includes?(name)
    end
    @index.calls.each do |call|
      next if call.branch.inactive?
      next unless call.scope == scope && binding.row <= call.row < stop
      if call.receiver == name
        if call.branch.always? && !call.parent && call.name.in?("append", "extend") && call.args.size == 1
          additions << call
        else
          stop = call.row
        end
      elsif call.args.any? { |arg| arg.value == name && arg.keyword != "dependencies" }
        stop = call.row
      end
    end
    History.new(stop, additions)
  end
end
