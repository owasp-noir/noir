require "./python_source_index"
require "./python_literal_table"

# Resolve the signature of a nested callable without executing its factory.
# Argument values belong to one invocation, never to the shared module index.
module Noir::PythonDependencyFactory
  extend self

  private alias Index = PythonSourceIndex
  private NAME    = /\A[A-Za-z_]\w*\z/
  private REF     = /\A[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)?\z/
  private MARKERS = %w[Query Header Cookie Path Body Form File]

  record Invocation, marker : String, target : String, call : PythonSourceIndex::Call, method : String? = nil
  record Signature, row : Int32, params : Array(PythonSourceIndex::Parameter), aliases : Hash(String, String)

  # The second argument identifies the formal only for a single, direct
  # query alias. Other expressions require a proven column name.
  alias ColumnLookup = Proc(String, String?, String?)
  alias MarkerCache = Hash(String, Index::Call?)

  private record Arguments, column : ColumnLookup?, markers : MarkerCache?, single : Bool,
    values = {} of String => String?, attributes = {} of String => String

  # Only a call which is itself the dependency argument qualifies. A nested
  # call inside a list, conditional, or another argument cannot stand in for it.
  def invocation(expression : String) : Invocation?
    return if expression.bytesize > 16_384
    calls = Index.new(expression).calls
    calls.each_with_index do |marker, i|
      next if marker.parent
      next unless marker.name.in?("Depends", "Security")
      arg = marker.argument(0, "dependency") || next
      next unless arg.kind == "call"
      call = calls.find do |item|
        item.parent == i && item.start_byte == arg.start_byte && item.end_byte == arg.start_byte + arg.value.bytesize
      end
      next unless call
      return Invocation.new(marker.callee, call.callee, call) if call.callee.matches?(REF)
      # A method on a freshly constructed object has an implicit receiver.
      owner = calls.find { |item| item.start_byte == call.start_byte && item.end_byte < call.end_byte }
      if owner && owner.callee.matches?(REF) && owner.end_byte - owner.start_byte == call.receiver.bytesize
        return Invocation.new(marker.callee, owner.callee, call, call.name)
      end
    end
    nil
  end

  def bind(index : Index, factory : Index::Declaration, invocation : Invocation,
           caller : Index, row : Int32, column : ColumnLookup? = nil, markers : MarkerCache? = nil) : Signature?
    offset = invocation.method ? 1 : 0
    if decorators = index.decorators[factory.row]?
      return unless factory.scope && index.class_rows.has_key?(factory.scope)
      return unless decorators.size == 1 && decorators.first.in?("classmethod", "staticmethod")
      offset = decorators.first == "classmethod" ? 1 : 0
    elsif factory.scope && !invocation.method
      return
    end
    name = index.returned_values[factory.row]? || return
    return unless name.matches?(NAME)
    inner = index.visible_binding(name, factory.row, factory.end_row + 1)
    return unless inner.is_a?(Index::Declaration) && inner.scope == factory.row && index.function_rows.has_key?(inner.row)
    return if index.decorators.has_key?(inner.row)
    args = invocation.call.args
    return if args.any?(&.kind.in?("list_splat", "dictionary_splat"))
    params = factory.params
    # A known None may select a fallback. An unknown argument may not.
    inputs = Arguments.new(column, markers, inner.params.size == 1)
    params.each_with_index do |param, i|
      next if i < offset
      arg = invocation.call.argument(i - offset, param.name)
      if arg
        value = arg.literal
        if arg.kind == "attribute"
          inputs.attributes[param.name] = arg.value
        elsif arg.kind == "identifier"
          binding = caller.visible_binding(arg.value, nil, row)
          value = binding.literal if binding.is_a?(Index::Assignment) && !binding.conditional
        end
      else
        value = PythonLiteralTable.string_value(param.default)
      end
      inputs.values[param.name] = value if value || (arg ? arg.value : param.default) == "None"
    end

    signature = Signature.new(inner.row, [] of Index::Parameter, {} of String => String)
    inner.params.each do |param|
      next if param.name.starts_with?('*')
      if bound = bind_parameter(param, index, factory.row, inner.row, inputs, signature.aliases)
        signature.params << bound
      end
    end
    signature
  end

  private def bind_parameter(param, index, scope, row, inputs, aliases) : Index::Parameter?
    query = inputs.single
    expression = param.default
    # A local marker is captured at the point of its assignment. Branches
    # with the same location and alias can differ in default value.
    if expression.matches?(NAME) && !expression.in?("True", "False", "None")
      binding = index.visible_binding(expression, scope, row)
      if binding.is_a?(Index::Assignment) && binding.scope == scope
        return if binding.conditional
        row = binding.row
        if choices = binding.choices
          first = marker(choices[0], inputs.markers) || return
          other = marker(choices[1], inputs.markers) || return
          return unless first.name == other.name && alias_expression(first).try(&.value) == alias_expression(other).try(&.value)
          query = false unless first.callee == other.callee && direct_query_alias?(other)
          expression = choices[0]
          # Only the input location and name are common to both arms.
          param = param.copy_with(default: "#{first.name}()")
          call = first
        else
          expression = binding.value
          call = marker(expression, inputs.markers) || return
          param = param.copy_with(default: expression)
        end
      elsif index.local_names(scope).try(&.includes?(expression))
        return
      end
    end
    expression = param.type if param.type.includes?("Annotated[") && !expression.includes?("alias")
    return param unless expression.includes?("alias")
    call ||= marker(expression, inputs.markers) || return param
    arg = alias_expression(call) || return param
    key = arg.literal
    unless key
      query = query && direct_query_alias?(call) &&
              index.import_target(call.callee, scope, row).in?("fastapi.Query", "fastapi.params.Query")
      key = wire_name(arg.value, index, scope, row, inputs, query)
    end
    return if key.nil? || key.empty?
    aliases[param.name] = key
    param
  end

  # Cache syntax only. Bind the marker against each invocation separately.
  private def marker(expression : String, cache : MarkerCache?) : Index::Call?
    if cache && expression.bytesize <= 1024
      return cache[expression] if cache.has_key?(expression)
      return cache[expression] = parse_marker(expression) if cache.size < 128
    end
    parse_marker(expression)
  end

  private def parse_marker(expression : String) : Index::Call?
    calls = Index.new(expression).calls.select { |call| !call.parent && MARKERS.includes?(call.name) }
    calls.first if calls.size == 1
  end

  private def alias_expression(call)
    call.args.find(&.keyword.==("validation_alias")) || call.args.find(&.keyword.==("alias"))
  end

  private def direct_query_alias?(call)
    call.name == "Query" && alias_expression(call).try(&.keyword) == "alias" &&
      !call.args.any?(&.kind.in?("list_splat", "dictionary_splat"))
  end

  private def wire_name(expression : String, index, scope, row, inputs, query) : String?
    if expression.ends_with?(".name")
      return column_alias(expression, index, scope, row, inputs, query)
    end
    # Accept simple substitutions only. Conversions, format expressions
    # and arbitrary attribute lookups do not prove a wire name.
    if match = expression.match(/\A[fF](["'])([\w.-]*)\{([A-Za-z_]\w*)\}([\w.-]*)\1\z/)
      query = false
      name = match[3]
    else
      return unless expression.matches?(NAME)
      name = expression
    end
    value = inputs.values[name]?
    binding = index.visible_binding(name, scope, row)
    if binding.is_a?(Index::Assignment)
      return if binding.conditional
      if binding.scope == scope && (fallback = binding.value.match(/\A#{Regex.escape(name)}\s+or\s+(.+)\z/))
        return unless inputs.values.has_key?(name)
        return if reassigned?(index, scope, binding.row, name)
        value = value.try(&.presence) || column_alias(fallback[1], index, scope, binding.row, inputs, query)
      elsif binding.scope == scope && binding.value.ends_with?(".name")
        value = column_alias(binding.value, index, scope, binding.row, inputs, query)
      else
        value = binding.literal
      end
    elsif binding
      # An unassigned formal is reported as unknown by lexical lookup.
      # Do not reuse its initial value after an ambiguous local write.
      return unless binding == :unknown && inputs.values.has_key?(name)
      return if reassigned?(index, scope, row, name)
    end
    return unless value
    match ? "#{match[2]}#{value}#{match[4]}" : value
  end

  private def reassigned?(index, scope, row, name)
    index.assignments.any? { |a| a.scope == scope && a.name == name && a.row < row }
  end

  private def column_alias(expression, index, scope, row, inputs, query) : String?
    column = inputs.column || return
    return unless expression.ends_with?(".name")
    name = expression.rchop(".name")
    reference = inputs.attributes[name]? || return
    return if reassigned?(index, scope, row, name)
    return unless index.visible_binding(name, scope, row) == :unknown
    column.call(reference, query ? name : nil)
  end
end
