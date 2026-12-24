require "./python_source_index"

# Reads from a request object or an alias of one of its mapping attributes.
module Noir::PythonRequestFields
  extend self

  private alias Binding = (String | Array(String))?
  private alias State = Hash(String, Binding)
  private REQUEST = "\u0000request"

  def extract(body : String, accessor : String, attrs : Hash(String, String),
              getters = {} of String => String) : Array(Tuple(String, String))
    return [] of Tuple(String, String) unless body.includes?(accessor)
    extract(PythonSourceIndex.parse(body), accessor, attrs, getters)
  end

  # Callers that already need the source index can reuse it without hashing
  # the handler text again. Bindings are local to this extraction, so cached
  # indexes remain read-only and safe to share between framework analyzers.
  def extract(index : PythonSourceIndex, accessor : String, attrs : Hash(String, String),
              getters = {} of String => String) : Array(Tuple(String, String))
    result = [] of Tuple(String, String)
    states = {} of Int32? => State
    suffix = ".#{accessor}"
    body_read = false
    index.events.each do |event|
      case event.kind
      when .assignment?
        assignment = index.assignments[event.index]
        state = state_for(index, assignment.scope, states, accessor)
        type = binding_type(assignment.receiver, state, accessor, suffix, attrs)
        if assignment.targets.empty?
          if assignment.conditional
            type = merge_bindings(binding_type(assignment.name, state, accessor, suffix, attrs), type)
          end
          state[assignment.name] = type
        else
          assignment.targets.each { |name| state[name] = nil } unless assignment.conditional
        end
      when .read?
        read = index.reads[event.index]
        state = state_for(index, read.scope, states, accessor)
        type = binding_type(read.receiver, state, accessor, suffix, attrs)
        each_type(type) { |kind| result << {read.key, kind} unless kind == REQUEST }
      when .call?
        call = index.calls[event.index]
        type = getters[call.name]? || next
        state = state_for(index, call.scope, states, accessor)
        next unless reader?(call.receiver, state, accessor, suffix)
        key = call.argument(0, "name").try(&.literal) || next
        result << {key, type}
      when .attribute?
        attr = index.attributes[event.index]
        next unless attr.name == "json_body"
        state = state_for(index, attr.scope, states, accessor)
        body_read ||= reader?(attr.receiver, state, accessor, suffix)
      end
    end
    result << {"body", "json"} if body_read && result.none? { |_, type| type == "json" }
    result.uniq
  end

  private def state_for(index : PythonSourceIndex, scope : Int32?, states : Hash(Int32?, State),
                        accessor : String, depth : Int32 = 0) : State
    if state = states[scope]?
      return state
    end
    declaration = scope.try { |row| index.function_rows[row]? || index.class_rows[row]? }
    state = if declaration && depth < 32
              if parent = declaration.scope
                state_for(index, parent, states, accessor, depth + 1).dup
              else
                states[nil]?.try(&.dup) || State.new
              end
            else
              State.new
            end
    declaration.try &.params.each do |param|
      # The framework's request parameter is a root reader; another parameter
      # of a nested helper shadows an inherited mapping or request alias.
      state[param.name] = nil unless param.name == accessor
    end
    states[scope] = state
  end

  private def reader?(receiver : String, state : State, accessor : String, suffix : String) : Bool
    if state.has_key?(receiver)
      type = state[receiver]
      return type.is_a?(Array) ? type.includes?(REQUEST) : type == REQUEST
    end
    receiver == accessor || receiver.ends_with?(suffix)
  end

  private def binding_type(receiver : String, state : State, accessor : String, suffix : String,
                           attrs : Hash(String, String)) : Binding
    return state[receiver] if state.has_key?(receiver)
    return REQUEST if reader?(receiver, state, accessor, suffix)
    owner, _, attr = receiver.rpartition('.')
    if (type = attrs[attr]?) && reader?(owner, state, accessor, suffix)
      return type
    end
    # Mapping factories such as aiohttp's json(loads=decoder) and
    # Quart's get_json(silent=True) return the same input mapping regardless
    # of their options. Dots inside those options are not receiver members.
    # Quoted examples end in a quote, not a call's closing parenthesis.
    return unless receiver.ends_with?(')')
    function, separator, _ = receiver.partition('(')
    return if separator.empty?
    owner, _, attr = function.rpartition('.')
    attrs["#{attr.rstrip}()"]? if reader?(owner, state, accessor, suffix)
  end

  # A branch or a zero-iteration loop may leave the old binding live. Only
  # definite straight-line assignments kill it. Most bindings are one type;
  # allocate an array only when control flow introduces alternatives.
  private def merge_bindings(previous : Binding, current : Binding) : Binding
    return current unless previous
    return previous if current.nil? || current == previous
    types = [] of String
    each_type(previous) { |type| types << type }
    each_type(current) { |type| types << type }
    types.uniq!
  end

  private def each_type(binding : Binding, & : String ->) : Nil
    case binding
    when String
      yield binding
    when Array(String)
      binding.each { |type| yield type }
    end
  end
end
