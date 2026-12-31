require "./python_source_index"

# Reads from a request object or an alias of one of its mapping attributes.
module Noir::PythonRequestFields
  extend self

  # Call index -> argument position -> mapping type, recorded before
  # subsequent assignments can invalidate a request alias.
  alias Forwarded = Hash(Int32, Hash(Int32, String))

  private alias Types = (String | Array(String))?

  # Ordinary mapping aliases stay in the compact String representation.
  # Extra facts are immutable so a branch snapshot can share them safely.
  private class Facts
    getter types : Types
    getter keys : Array(String)?
    getter excluded : Array(String)?
    getter? plain_dict : Bool
    # An items iterable carries provenance but is not itself a mapping.
    getter items : Facts?

    def initialize(@types : Types = nil, @keys : Array(String)? = nil, @excluded : Array(String)? = nil, @plain_dict : Bool = false, @items : Facts? = nil)
    end
  end

  private class Namespace < Facts
    getter members : Hash(String, String)

    def initialize(@members)
      super()
    end
  end

  private alias Binding = (String | Array(String) | Facts)?
  alias Inputs = Hash(String, Binding)
  private alias State = Inputs

  # Only direct calls reached in event order are recorded. A later write
  # must not change the values passed to an earlier invocation.
  alias HelperCalls = Hash(Int32, Array(Binding))

  def helper_inputs(params : Array(PythonSourceIndex::Parameter), call : PythonSourceIndex::Call,
                    values : Array(Binding)) : Inputs
    inputs = Inputs.new
    # A parameter named request shadows Flask's proxy even when its value
    # is unknown or the caller omits it.
    inputs["request"] = nil if params.any?(&.name.==("request"))
    positional = true
    call.args.each_with_index do |arg, i|
      positional = false if arg.kind.in?("list_splat", "dictionary_splat") || params[i]?.try(&.name.starts_with?('*'))
      if keyword = arg.keyword
        next unless params.any?(&.name.==(keyword))
        name = keyword
      else
        next unless positional
        name = params[i]?.try(&.name) || next
      end
      inputs[name] = values[i]
    end
    inputs
  end

  # Most handlers have one scope. Allocate a scope table only on a second
  # scope, keeping both the fast slot and the fallback local to this scan.
  private class States
    @first : State?
    @scope : Int32?
    @others : Hash(Int32?, State)?
    getter? global_keys : Bool

    def initialize(@global_keys = false)
    end

    @[AlwaysInline]
    def []?(scope : Int32?) : State?
      scope == @scope ? @first : @others.try(&.[scope]?)
    end

    def []=(scope : Int32?, state : State)
      if !@first || scope == @scope
        @scope = scope
        @first = state
      else
        (@others ||= {} of Int32? => State)[scope] = state
      end
      state
    end
  end

  # An explicit second receiver restricts lookup to the two known names.
  # Other adapters also use qualified accessors such as app.current_event.
  private record Readers, name : String, alternate : String? do
    def matches?(receiver : String) : Bool
      return true if !name.empty? && receiver == name
      return receiver == alternate if alternate
      offset = receiver.bytesize - name.bytesize
      return false unless offset > 0 && receiver.byte_at(offset - 1) == '.'.ord && receiver.ends_with?(name)
      # The suffix also occurs in non-receiver expressions such as
      # "not app.request". Only accept a dotted identifier chain here.
      receiver.each_char.all? { |char| char == '.' || char == '_' || char.alphanumeric? }
    end
  end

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
              bindings : (Hash(String, String) | Inputs)? = nil, forwarded : Forwarded? = nil,
              helper_calls : HelperCalls? = nil, constants : PythonRequestKeys::Globals? = nil,
              helper_sites : Set(Int32)? = nil, builtin_type : Bool = true,
              header_properties : Hash(String, String)? = nil, mapping_returns : Inputs? = nil,
              exit_state : Inputs? = nil,
              key_functions : PythonRequestKeys::Functions? = nil,
              events : Slice(PythonSourceIndex::Event)? = nil,
              root_scope : Int32? = index.functions.first?.try(&.row),
              constructors : Set(String)? = nil, path_keys : Array(String)? = nil,
              alternate_accessor : String? = nil, body_methods : Hash(String, String)? = nil) : Array(Tuple(String, String))
    result = [] of Tuple(String, String)
    check_body = attrs["json_body"]? == "json"
    return result if !exit_state && !header_properties && index.reads.empty? && !index.key_reads && getters.empty? && !check_body && !attribute_methods && !json_helpers && !forwarded && !helper_calls && !body_methods
    saved = nil.as(Hash(Int32, State)?)
    arms = nil.as(Array(State)?)
    # A slice of module events may contain no computed reads even when
    # other handlers in the file use them. Resolve globals only on demand.
    track_keys = helper_calls || (index.key_reads && (!events || events.any?(&.kind.key_read?)))
    states = States.new(!!track_keys && (!!constants || !!key_functions))
    # A Flask path parameter can hide the request proxy. A helper may
    # still receive the proxy explicitly through its caller's bindings.
    if header_properties && !bindings && index.scope_declaration(root_scope).try(&.params.any?(&.name.==(accessor)))
      state_for(index, root_scope, states, accessor)[accessor] = nil
    end
    if bindings && (function = index.scope_declaration(root_scope))
      state = state_for(index, function.row, states, accessor)
      bindings.each { |name, type| state[name] = type }
    end
    readers = Readers.new(accessor, alternate_accessor)
    body_read = false
    saved_binding = nil.as(Binding)
    saved_group = nil.as(Array(Binding)?)
    (events || index.event_slice).each do |event|
      case event.kind
      when .save_group?, .join_group?
        # Compact groups cannot nest. Reuse one buffer across sibling
        # guards and capture every value before the first assignment.
        group = index.write_groups.try(&.[event.index]) || next
        scope = index.assignments[group.first].scope
        next if bindings && index.non_comprehension_scope(scope) != root_scope
        state = state_for(index, scope, states, accessor)
        buffer = saved_group ||= Array(Binding).new(group.size)
        if event.kind.save_group?
          group.each { |i| buffer << binding_type(index.assignments[i].name, state, readers, attrs) }
        else
          group.each_with_index do |i, position|
            name = index.assignments[i].name
            state[name] = merge_bindings(state[name]?, buffer[position])
          end
          buffer.clear
        end
      when .save_binding?, .join_binding?
        # The index emits this pair only for a non-nested single write.
        write = index.assignments[event.index]
        next if bindings && index.non_comprehension_scope(write.scope) != root_scope
        state = state_for(index, write.scope, states, accessor)
        if event.kind.save_binding?
          saved_binding = binding_type(write.name, state, readers, attrs)
        else
          state[write.name] = merge_bindings(state[write.name]?, saved_binding)
          saved_binding = nil
        end
      when .split?, .alternate?, .accumulate?, .revert?, .join?
        scope = event.index == PythonSourceIndex::MODULE_SCOPE ? nil : event.index
        next if bindings && scope != root_scope
        stack = arms ||= [] of State
        state = state_for(index, scope, states, accessor)
        case event.kind
        when .split?
          stack << state.dup
        when .alternate?, .accumulate?
          # Restore the unmatched path for the next test. Only the running
          # union of completed arms survives across elif clauses.
          states[scope] = stack.pop
          stack << (event.kind.accumulate? ? join_states(stack.pop, state, readers, attrs) : state)
        when .revert?
          states[scope] = stack.pop
        when .join?
          states[scope] = join_states(stack.pop, state, readers, attrs)
        end
      when .mutation?
        change = index.mutations.try(&.[event.index]) || next
        next if bindings && index.non_comprehension_scope(change.scope) != root_scope
        state = state_for(index, change.scope, states, accessor)
        apply_mutation(state, change, readers, attrs)
      when .assignment?
        assignment = index.assignments[event.index]
        next if bindings && index.non_comprehension_scope(assignment.scope) != root_scope
        evaluation_scope = index.assignment_evaluation_scope(event.index) || assignment.scope
        state = state_for(index, evaluation_scope, states, accessor)
        if write = index.key_writes.try(&.[event.index]?)
          exclude_key(state, write) unless assignment.conditional_in_arm
          next
        end
        if elements = index.unpackings.try(&.[event.index]?)
          # Evaluate all RHS bindings before changing any target (swaps).
          values = elements.map do |item|
            if literal = item.literal
              Facts.new(keys: [literal]) if track_keys
            else
              binding_type(item.receiver, state, readers, attrs)
            end
          end
          assignment.targets.each_with_index do |name, i|
            assign(state, name, values[i], assignment.conditional_in_arm, readers, attrs)
          end
          next
        end
        unless assignment.targets.empty?
          assignment.targets.each { |name| state[name] = nil } unless assignment.conditional_in_arm
          next
        end
        type = mapping_type(index, ~event.index, assignment.receiver, state, readers, attrs, constructors, path_keys)
        if !type && mapping_returns && assignment.kind == "call" &&
           (match = assignment.value.match(/\A(\w+(?:\.\w+)?)\s*\(\s*\)\z/)) &&
           !state.has_key?(match[1]) && !state.has_key?(match[1].partition('.')[0])
          # Never share the mutable mapping identity across calls.
          type = copy_mapping(mapping_returns[match[1]]?)
        end
        if !type && track_keys
          if assignment.kind == "call" && assignment.value.starts_with?("type(") && builtin_type && !state.has_key?("type")
            if members = PythonRequestKeys.namespace(assignment.value)
              type = Namespace.new(members)
            end
          else
            type = key_binding(assignment.kind, assignment.value, assignment.literal, state, constants, key_functions)
          end
        end
        state = state_for(index, assignment.scope, states, accessor) if evaluation_scope != assignment.scope
        assign(state, assignment.name, type, assignment.conditional_in_arm, readers, attrs)
      when .read?, .key_read?
        indirect = event.kind.key_read?
        read = indirect ? (index.key_reads.try(&.[event.index]) || next) : index.reads[event.index]
        # An uncalled inner function can close over the outer argument.
        next if bindings && index.non_comprehension_scope(read.scope) != root_scope
        state = state_for(index, read.scope, states, accessor)
        site = indirect ? PythonSourceIndex.key_site(event.index) : event.index
        type = mapping_type(index, site, read.receiver, state, readers, attrs, constructors, path_keys)
        if indirect
          next unless types_of(type)
          # Dotted writes refer to a specific object. A later assignment
          # to its owner makes a saved attribute spelling stale.
          if !read.key.includes?('.') && (key = state[read.key]?.as?(Facts))
            key.keys.try &.each { |name| add_field(result, name, type) }
          elsif name = computed_key(read.key, state, constants, key_functions)
            add_field(result, name, type)
          end
        else
          add_field(result, read.key, type)
        end
      when .call?
        next if getters.empty? && !json_helpers && !forwarded && !helper_calls && !body_methods
        call = index.calls[event.index]
        next if bindings && index.non_comprehension_scope(call.scope) != root_scope
        # A qualified site must first be resolved to a project module by
        # the caller. Ordinary object methods are not free functions.
        if helper_calls && call.scope == root_scope && (helper_sites ? helper_sites.includes?(event.index) : call.receiver.empty?)
          state = state_for(index, call.scope, states, accessor)
          if !state.has_key?(call.callee) && (call.receiver.empty? || !state.has_key?(call.receiver))
            helper_calls[event.index] = call.args.map do |arg|
              binding_type(argument_receiver(arg), state, readers, attrs) ||
                key_binding(arg.kind, arg.value, arg.literal, state, constants, key_functions)
            end
          end
        end
        if forwarded && call.receiver.empty? && !call.args.empty?
          state = state_for(index, call.scope, states, accessor)
          call.args.each_with_index do |arg, i|
            kind = types_of(binding_type(argument_receiver(arg), state, readers, attrs))
            next unless kind.is_a?(String)
            next if kind.in?(REQUEST, REL_URL)
            (forwarded[event.index] ||= {} of Int32 => String)[i] = kind
          end
        end
        # Capture the argument's binding at this call site, before a later
        # reassignment can change which mapping the helper received.
        if json_helpers && call.args[1]?.try(&.strings)
          state = state_for(index, call.scope, states, accessor)
          type = types_of(binding_type(argument_receiver(call.args.first), state, readers, attrs))
          json_helpers << call if type.is_a?(Array) ? type.includes?("json") : type == "json"
        end
        if body_type = body_methods.try(&.[call.name]?)
          state = state_for(index, call.scope, states, accessor)
          result << {"body", body_type} if reader?(call.receiver, state, readers)
        end
        type = getters[call.name]? || next
        state = state_for(index, call.scope, states, accessor)
        next unless reader?(call.receiver, state, readers)
        key = call.argument(0, "name").try(&.literal) || next
        result << {key, type}
      when .attribute?
        next if !header_properties && !attribute_methods && (!check_body || body_read)
        attr = index.attributes[event.index]
        next if bindings && index.non_comprehension_scope(attr.scope) != root_scope
        next if attr.invoked
        if (header = header_properties.try(&.[attr.name]?)) && index.non_comprehension_scope(attr.scope) == root_scope
          state = state_for(index, attr.scope, states, accessor)
          if (attr.receiver == accessor || state.has_key?(attr.receiver)) &&
             reader?(attr.receiver, state, readers) && !state.has_key?("#{attr.receiver}.#{attr.name}")
            result << {header, "header"}
          end
        end
        if check_body && attr.name == "json_body"
          state = state_for(index, attr.scope, states, accessor)
          body_read ||= reader?(attr.receiver, state, readers)
        end
        # Bottle's FormsDict exposes keys as attributes, except for its
        # own methods. These reads need the same ordering as subscripts.
        if attribute_methods && !attribute_methods.includes?(attr.name)
          state = state_for(index, attr.scope, states, accessor)
          type = types_of(binding_type(attr.receiver, state, readers, attrs))
          each_type(type) { |kind| result << {attr.name, kind} if kind.in?("query", "form") }
        end
      when .invalidate?, .restore?
        invalidation = index.invalidations[event.index]
        next if bindings && index.non_comprehension_scope(invalidation.scope) != root_scope
        state = state_for(index, invalidation.scope, states, accessor)
        if event.kind.restore?
          if previous = saved.try(&.delete(event.index))
            previous.each { |name, type| state[name] = merge_bindings(type, state[name]?) }
          end
        else
          # A nonempty literal iterable always rebinds the target.
          keys = index.loop_keys.try(&.[event.index]?)
          if invalidation.temporary && !keys
            previous = State.new
            invalidation.names.each { |name| previous[name] = binding_type(name, state, readers, attrs) }
            (saved ||= {} of Int32 => State)[event.index] = previous
          end
          unless invalidation.conditional
            # A form reader may double as an async context manager. Bind
            # only its direct target, after evaluating the manager itself.
            if keys
              state[invalidation.names.first] = Facts.new(keys: keys)
            elsif (context = invalidation.context) && attrs.has_key?("form()") && context.ends_with?(".form()")
              state[invalidation.names.first] = binding_type(context, state, readers, attrs)
            else
              invalidation.names.each do |name|
                invalidate_member(state, name)
                if (suffix = index.string_appends.try(&.[event.index]?)) && (keys = state[name]?.as?(Facts).try(&.keys)) &&
                   keys.size == 1 && keys.first.bytesize + suffix.bytesize <= PythonRequestKeys::MAX_SIZE
                  state[name] = Facts.new(keys: [keys.first + suffix])
                else
                  state[name] = nil
                end
              end
            end
          end
        end
      when .definition?
        declaration = index.scope_declaration(event.index) || next
        next if bindings && index.non_comprehension_scope(declaration.scope) != root_scope
        state = states[declaration.scope]?
        if state.try(&.has_key?(declaration.name)) || declaration.name == accessor || declaration.name == "dict"
          state_for(index, declaration.scope, states, accessor)[declaration.name] = nil
        end
      end
    end
    if exit_state
      exit_state.merge!(state_for(index, root_scope, states, accessor))
    end
    result << {"body", "json"} if body_read && result.none? { |_, type| type == "json" }
    result.uniq!
  end

  # The index records only a single unconditional return. Reuse the
  # helper's final bindings, including exclusions from local writes.
  def returned_mapping(index : PythonSourceIndex, row : Int32, accessor : String,
                       attrs : Hash(String, String), constructors : Set(String)) : Binding
    events = index.function_events(row) || return
    call = index.returned_call(row)
    if call
      return unless call.receiver.empty? && constructors.includes?(call.name) && call.args.size == 1
      arg = call.args.first
      return if arg.keyword || arg.kind.in?("dictionary_splat", "list_splat")
      receiver = arg.value
    else
      receiver = index.returned_values[row]? || return
    end
    state = State.new
    extract(index, accessor, attrs, events: events, root_scope: row, bindings: Inputs.new,
      constructors: constructors, exit_state: state)
    return if call && state.has_key?(call.name)
    source = binding_type(receiver, state, Readers.new(accessor, nil), attrs)
    source = source.items if call && source.is_a?(Facts) && source.items
    copy_mapping(source, plain_dict: !!call)
  end

  @[AlwaysInline]
  private def state_for(index : PythonSourceIndex, scope : Int32?, states : States,
                        accessor : String, depth : Int32 = 0) : State
    states[scope]? || build_state(index, scope, states, accessor, depth)
  end

  private def build_state(index : PythonSourceIndex, scope : Int32?, states : States,
                          accessor : String, depth : Int32) : State
    declaration = index.scope_declaration(scope)
    state = if declaration && depth < 32
              parent = declaration.scope
              # Class attributes are visible while executing the class body,
              # but a method/lambda/comprehension does not close over them.
              unless index.class_rows.has_key?(declaration.row)
                while parent && (outer = index.class_rows[parent]?)
                  parent = outer.scope
                end
              end
              if parent
                state_for(index, parent, states, accessor, depth + 1).dup
              else
                states[nil]?.try(&.dup) || State.new
              end
            else
              State.new
            end
    root_parameter = declaration && declaration.scope.nil? && index.function_rows.has_key?(declaration.row) &&
                     declaration.params.any?(&.name.==(accessor))
    if declaration && !index.class_rows.has_key?(declaration.row) && !(state.empty? && root_parameter && !states.global_keys?)
      index.local_names(declaration.row).try &.each { |name| state[name] = nil }
    end
    declaration.try &.params.each do |param|
      # The framework's request parameter is a root reader; another parameter
      # of a nested helper shadows an inherited mapping or request alias.
      name = param.name.lchop("**").lchop('*')
      if param.name == accessor && root_parameter
        state.delete(name)
      else
        state[name] = nil
      end
    end
    states[scope] = state
  end

  private def reader?(receiver : String, state : State, readers : Readers) : Bool
    type = types_of(state.fetch(receiver) { return readers.matches?(receiver) })
    type.is_a?(Array) ? type.includes?(REQUEST) : type == REQUEST
  end

  # Match the outer call only. A decoded child read is not itself a body.
  private def argument_receiver(arg : PythonSourceIndex::Argument) : String
    if arg.kind == "call" && (callee = arg.reference) && callee.ends_with?(".get_json")
      return "#{callee}()"
    end
    arg.value
  end

  private def invalidate_member(state, name) : Nil
    return unless name.includes?('.')
    if owner = state[name.partition('.')[0]]?.as?(Namespace)
      replace_aliases(state, owner, Facts.new)
    end
  end

  private def assign(state, name, value, conditional, readers, attrs) : Nil
    invalidate_member(state, name)
    value = merge_bindings(binding_type(name, state, readers, attrs), value) if conditional
    state[name] = value
  end

  private def key_binding(kind, text, literal, state, constants, functions) : Facts?
    return Facts.new(keys: [literal]) if literal
    return unless PythonRequestKeys.expression?(kind)
    if kind == "call" && !text.includes?(".join")
      # Reject unrelated calls before parsing their arguments again.
      return unless functions
      name = text.partition('(')[0].strip
      return if state.has_key?(name.partition('.')[0]) || !functions.call(name)
    end
    if key = computed_key(text, state, constants, functions)
      Facts.new(keys: [key])
    end
  end

  private def lookup_key(name, state, constants) : String?
    head, _, tail = name.partition('.')
    unless state.has_key?(head)
      return if state.has_key?(name)
      return PythonRequestKeys.global(constants, name)
    end
    binding = state[head]?
    return binding.members[tail]? if binding.is_a?(Namespace) && !tail.empty?
    return unless tail.empty?
    keys = binding.as?(Facts).try(&.keys)
    keys.first if keys && keys.size == 1
  end

  private def computed_key(text, state, constants, functions) : String?
    return lookup_key(text, state, constants) if text.matches?(/\A\w+(?:\.\w+)*\z/)
    lookup = PythonRequestKeys::Lookup.new { |name| lookup_key(name, state, constants) }
    if functions
      visible = PythonRequestKeys::Functions.new { |name| functions.call(name) unless state.has_key?(name.partition('.')[0]) }
    end
    PythonRequestKeys.resolve(text, lookup, visible)
  end

  private def types_of(binding : Binding) : Types
    binding.is_a?(Facts) ? binding.types : binding
  end

  private def add_field(result, name, binding : Binding) : Nil
    return if binding.is_a?(Facts) && binding.excluded.try(&.includes?(name))
    each_type(types_of(binding)) { |kind| result << {name, kind} unless kind.in?(REQUEST, REL_URL) }
  end

  # A new copy has its own identity. A plain alias still points to the old
  # object, so replace every alias in this scope but never mutate a snapshot.
  private def exclude_key(state : State, write : PythonSourceIndex::KeyWrite) : Nil
    source = state[write.owner]?
    return unless source.is_a?(Facts) && (excluded = source.excluded)
    return if excluded.includes?(write.key)
    replacement = Facts.new(source.types, source.keys, excluded + [write.key], source.plain_dict?)
    replace_aliases(state, source, replacement)
  end

  private def replace_aliases(state, source, replacement) : Nil
    state.each do |name, value|
      if value == source
        state[name] = replacement
      elsif value.is_a?(Facts) && value.items == source
        state[name] = Facts.new(items: replacement)
      end
    end
  end

  private def apply_mutation(state, change, readers, attrs) : Nil
    source = state[change.owner]?
    return unless source.is_a?(Facts) && (excluded = source.excluded)
    types = source.types
    case change.operation
    when "clear"
      types = nil
      excluded = [] of String
    when "update"
      # Werkzeug MultiDict.update appends values instead of replacing them.
      return unless source.plain_dict?
      if other = change.source
        incoming = binding_type(other, state, readers, attrs)
        if incoming_types = types_of(incoming)
          return if incoming_types.in?(REQUEST, REL_URL)
          types = merge_types(types, incoming_types)
          excluded = excluded & (incoming.is_a?(Facts) ? incoming.excluded || [] of String : [] of String)
        end
      end
    end
    replacement = Facts.new(types, source.keys, excluded | change.keys, source.plain_dict?)
    replace_aliases(state, source, replacement)
  end

  private def mapping_type(index : PythonSourceIndex, site : Int32, receiver : String, state : State, readers : Readers,
                           attrs : Hash(String, String), constructors : Set(String)?, path_keys : Array(String)?) : Binding
    options = index.mapping_options.try(&.[site]?)
    return binding_type(receiver, state, readers, attrs) unless options
    construction = index.constructions.try(&.[site]?)
    if name = construction.try(&.constructor)
      return if state.has_key?(name)
      return unless constructors ? constructors.includes?(name) : name == "dict"
    end
    result = nil.as(Binding)
    options.each_with_index do |option, i|
      value = binding_type(option, state, readers, attrs)
      # Only the first positional argument accepts an iterable of pairs.
      # A mapping display or ** expansion requires an actual mapping.
      if i == 0 && construction.try(&.positional) && value.is_a?(Facts) && value.items
        value = value.items
      end
      result = merge_bindings(result, value)
    end
    return result unless construction
    overrides = construction.overrides
    # In {**req.query_params, **req.path_params}, every route placeholder
    # is guaranteed to replace the corresponding query value. The reverse
    # order still allows a query read, as does a separate direct access.
    if path_keys && !path_keys.empty? && (last = options.last?) && last.ends_with?(".path_params") &&
       !state.has_key?(last) && reader?(last.rchop(".path_params"), state, readers)
      overrides = overrides | path_keys
    end
    copy_mapping(result, overrides)
  end

  private def copy_mapping(source : Binding, overrides : Array(String)? = nil, plain_dict : Bool = false) : Binding
    types = types_of(source)
    if types.is_a?(Array)
      types = types.reject(&.in?(REQUEST, REL_URL))
      return if types.empty?
    elsif types.nil? || types.in?(REQUEST, REL_URL)
      return
    end
    prior = source.excluded if source.is_a?(Facts)
    excluded = prior && overrides ? prior | overrides : prior || overrides || [] of String
    Facts.new(types, excluded: excluded, plain_dict: plain_dict || !overrides.nil? || (source.is_a?(Facts) && source.plain_dict?))
  end

  private def binding_type(receiver : String, state : State, readers : Readers,
                           attrs : Hash(String, String)) : Binding
    if receiver.ends_with?(".items()")
      owner = receiver.rchop(".items()")
      return if owner.ends_with?(".items()")
      source = binding_type(owner, state, readers, attrs)
      return unless types_of(source)
      return Facts.new(items: source.is_a?(Facts) ? source : Facts.new(source))
    end
    # A shallow copy retains the keys of a mapping, but does not
    # preserve a request object or URL as an alias.
    if receiver.ends_with?(".copy()") || receiver.ends_with?(".to_dict()")
      plain_dict = false
      32.times do
        if receiver.ends_with?(".copy()")
          receiver = receiver.rchop(".copy()")
        elsif receiver.ends_with?(".to_dict()")
          plain_dict = true
          receiver = receiver.rchop(".to_dict()")
        else
          break
        end
      end
      return copy_mapping(resolve(receiver, state, readers, attrs), plain_dict: plain_dict)
    end
    resolve(receiver, state, readers, attrs)
  end

  private def resolve(receiver : String, state : State, readers : Readers,
                      attrs : Hash(String, String)) : Binding
    state.fetch(receiver) do
      return REQUEST if readers.matches?(receiver)
      dot = receiver.to_slice.rindex('.'.ord.to_u8) || return
      if receiver.starts_with?("json.loads(") && receiver.ends_with?(')') && (decoded = attrs["json.loads()"]?)
        owner, _, member = receiver.lchop("json.loads(").rchop(')').rpartition('.')
        return decoded if member.in?("data", "get_data()") && reader?(owner, state, readers)
        return
      end
      # Reuse the configured name for direct reads and avoid splitting
      # unrelated receivers. The separator is ASCII even for Unicode names.
      owner = if dot == readers.name.bytesize && receiver.starts_with?(readers.name)
                readers.name
              else
                receiver.byte_slice(0, dot)
              end
      if reader?(owner, state, readers)
        attr = receiver.byte_slice(dot + 1, receiver.bytesize - dot - 1)
        return REL_URL if attr == "rel_url" && attrs.has_key?("rel_url.query")
        return attrs[attr]?
      end
      # A relative URL exposes its query but none of the other request
      # members. Keep that distinction for direct reads and URL aliases.
      if receiver.ends_with?(".query") && (query = attrs["rel_url.query"]?)
        return query if relative_url?(owner, state, readers)
      end
      nil
    end
  end

  private def relative_url?(owner : String, state : State, readers : Readers) : Bool
    type = state.fetch(owner) do
      return owner.ends_with?(".rel_url") && reader?(owner.rchop(".rel_url"), state, readers)
    end
    types = types_of(type)
    types.is_a?(Array) ? types.includes?(REL_URL) : types == REL_URL
  end

  # A missing entry can be an implicit request (or a mapping on it).
  # Resolve it against its original arm before mutating either table.
  private def join_states(first : State, second : State, readers : Readers, attrs : Hash(String, String)) : State
    second.each do |name, type|
      next if first.has_key?(name)
      second[name] = merge_bindings(binding_type(name, first, readers, attrs), type)
    end
    first.each do |name, type|
      first[name] = merge_bindings(type, binding_type(name, second, readers, attrs))
    end
    second.each { |name, type| first[name] = type unless first.has_key?(name) }
    first
  end

  # A branch or a zero-iteration loop may leave the old binding live. Only
  # definite straight-line assignments kill it. Most bindings are one type;
  # allocate an array only when control flow introduces alternatives.
  private def merge_bindings(previous : Binding, current : Binding) : Binding
    return current unless previous
    return previous if current.nil? || current == previous
    if previous.is_a?(Facts) || current.is_a?(Facts)
      left = previous if previous.is_a?(Facts)
      right = current if current.is_a?(Facts)
      keys = left.try(&.keys)
      if more = right.try(&.keys)
        keys = keys ? keys | more : more
      end
      # A field is hidden after a join only when both paths replace it.
      if (a = left.try(&.excluded)) && (b = right.try(&.excluded))
        excluded = a & b
      end
      return Facts.new(merge_types(types_of(previous), types_of(current)), keys, excluded, !!(left.try(&.plain_dict?) && right.try(&.plain_dict?)))
    end
    merge_types(previous, current)
  end

  private def merge_types(previous : Types, current : Types) : Types
    return current unless previous
    return previous if current.nil? || current == previous
    return previous if previous.is_a?(Array) && current.is_a?(String) && previous.includes?(current)
    types = [] of String
    each_type(previous) { |type| types << type }
    each_type(current) { |type| types << type }
    types.uniq!
  end

  private def each_type(binding : Types, & : String ->) : Nil
    case binding
    when String
      yield binding
    when Array(String)
      binding.each { |type| yield type }
    end
  end
end
