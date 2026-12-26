require "./python_source_index"

# Reads from a request object or an alias of one of its mapping attributes.
module Noir::PythonRequestFields
  extend self

  # Call index -> argument position -> mapping type, recorded before
  # subsequent assignments can invalidate a request alias.
  alias Forwarded = Hash(Int32, Hash(Int32, String))

  private alias Binding = (String | Array(String))?
  private alias State = Hash(String, Binding)
  private EMPTY_GETTERS = {} of String => String
  private REL_URL       = "\u0000rel_url"
  private REQUEST       = "\u0000request"

  def extract(body : String, accessor : String, attrs : Hash(String, String),
              getters = EMPTY_GETTERS, *, attribute_methods : Set(String)? = nil) : Array(Tuple(String, String))
    return [] of Tuple(String, String) unless body.includes?(accessor)
    extract(PythonSourceIndex.parse(body), accessor, attrs, getters, attribute_methods: attribute_methods)
  end

  # Callers that already need the source index can reuse it without hashing
  # the handler text again. Bindings are local to this extraction, so cached
  # indexes remain read-only and safe to share between framework analyzers.
  def extract(index : PythonSourceIndex, accessor : String, attrs : Hash(String, String),
              getters = EMPTY_GETTERS, *, attribute_methods : Set(String)? = nil,
              json_helpers : Array(PythonSourceIndex::Call)? = nil,
              bindings : Hash(String, String)? = nil, forwarded : Forwarded? = nil) : Array(Tuple(String, String))
    result = [] of Tuple(String, String)
    check_body = attrs["json_body"]? == "json"
    return result if index.reads.empty? && getters.empty? && !check_body && !attribute_methods && !json_helpers && !forwarded
    states = {} of Int32? => State
    if bindings && (function = index.functions.first?)
      state = state_for(index, function.row, states, accessor)
      bindings.each { |name, type| state[name] = type }
    end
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
        # An uncalled inner function can close over the outer argument.
        next if bindings && read.scope != index.functions.first?.try(&.row)
        state = state_for(index, read.scope, states, accessor)
        type = binding_type(read.receiver, state, accessor, suffix, attrs)
        each_type(type) { |kind| result << {read.key, kind} unless kind.in?(REQUEST, REL_URL) }
      when .call?
        next if getters.empty? && !json_helpers && !forwarded
        call = index.calls[event.index]
        if forwarded && call.receiver.empty? && !call.args.empty?
          state = state_for(index, call.scope, states, accessor)
          call.args.each_with_index do |arg, i|
            kind = binding_type(arg.value, state, accessor, suffix, attrs)
            next unless kind.is_a?(String)
            next if kind.in?(REQUEST, REL_URL)
            (forwarded[event.index] ||= {} of Int32 => String)[i] = kind
          end
        end
        # Capture the argument's binding at this call site, before a later
        # reassignment can change which mapping the helper received.
        if json_helpers && call.args[1]?.try(&.strings)
          state = state_for(index, call.scope, states, accessor)
          first = call.args.first
          value = first.value
          if first.kind == "call" && (callee = first.reference) && callee.ends_with?(".get_json")
            value = "#{callee}()"
          end
          type = binding_type(value, state, accessor, suffix, attrs)
          json_helpers << call if type.is_a?(Array) ? type.includes?("json") : type == "json"
        end
        type = getters[call.name]? || next
        state = state_for(index, call.scope, states, accessor)
        next unless reader?(call.receiver, state, accessor, suffix)
        key = call.argument(0, "name").try(&.literal) || next
        result << {key, type}
      when .attribute?
        next if !attribute_methods && (!check_body || body_read)
        attr = index.attributes[event.index]
        next if attr.invoked
        if check_body && attr.name == "json_body"
          state = state_for(index, attr.scope, states, accessor)
          body_read ||= reader?(attr.receiver, state, accessor, suffix)
        end
        # Bottle's FormsDict exposes keys as attributes, except for its
        # own methods. These reads need the same ordering as subscripts.
        if attribute_methods && !attribute_methods.includes?(attr.name)
          state = state_for(index, attr.scope, states, accessor)
          type = binding_type(attr.receiver, state, accessor, suffix, attrs)
          each_type(type) { |kind| result << {attr.name, kind} if kind.in?("query", "form") }
        end
      end
    end
    result << {"body", "json"} if body_read && result.none? { |_, type| type == "json" }
    result.uniq!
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
      name = param.name.lchop("**").lchop('*')
      state[name] = nil unless name == accessor
    end
    states[scope] = state
  end

  private def reader?(receiver : String, state : State, accessor : String, suffix : String) : Bool
    type = state.fetch(receiver) { return receiver == accessor || receiver.ends_with?(suffix) }
    type.is_a?(Array) ? type.includes?(REQUEST) : type == REQUEST
  end

  private def binding_type(receiver : String, state : State, accessor : String, suffix : String,
                           attrs : Hash(String, String)) : Binding
    # A shallow copy retains the keys of a mapping, but does not
    # preserve a request object or URL as an alias.
    if receiver.ends_with?(".copy()") || receiver.ends_with?(".to_dict()")
      32.times do
        if receiver.ends_with?(".copy()")
          receiver = receiver.rchop(".copy()")
        elsif receiver.ends_with?(".to_dict()")
          receiver = receiver.rchop(".to_dict()")
        else
          break
        end
      end
      source = resolve(receiver, state, accessor, suffix, attrs)
      return source.reject(&.in?(REQUEST, REL_URL)) if source.is_a?(Array)
      return source unless source.in?(REQUEST, REL_URL)
      return
    end
    resolve(receiver, state, accessor, suffix, attrs)
  end

  private def resolve(receiver : String, state : State, accessor : String, suffix : String,
                      attrs : Hash(String, String)) : Binding
    state.fetch(receiver) do
      return REQUEST if receiver == accessor || receiver.ends_with?(suffix)
      return unless receiver.includes?('.')
      if receiver.starts_with?("json.loads(") && receiver.ends_with?(')') && (decoded = attrs["json.loads()"]?)
        owner, _, member = receiver.lchop("json.loads(").rchop(')').rpartition('.')
        return decoded if member.in?("data", "get_data()") && reader?(owner, state, accessor, suffix)
        return
      end
      owner, _, attr = receiver.rpartition('.')
      if reader?(owner, state, accessor, suffix)
        return REL_URL if attr == "rel_url" && attrs.has_key?("rel_url.query")
        return attrs[attr]?
      end
      # A relative URL exposes its query but none of the other request
      # members. Keep that distinction for direct reads and URL aliases.
      if attr == "query" && (query = attrs["rel_url.query"]?)
        return query if relative_url?(owner, state, accessor, suffix)
      end
      nil
    end
  end

  private def relative_url?(owner : String, state : State, accessor : String, suffix : String) : Bool
    type = state.fetch(owner) do
      return owner.ends_with?(".rel_url") && reader?(owner.rchop(".rel_url"), state, accessor, suffix)
    end
    type.is_a?(Array) ? type.includes?(REL_URL) : type == REL_URL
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
