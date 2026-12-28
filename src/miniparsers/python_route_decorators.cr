module Noir
  class PythonRouteExpansion
    # In a fluent decorator each property selects a fresh set of cases.
    # Follow the class definitions, never infer URL parts from property names.
    private def apply_decorator(statement, expr, env, depth, guarded) : Bool
      return false if depth > 6
      invoked = TS.python_node_type(expr) == "call"
      reference = invoked ? TS.field(expr, "function") : expr
      return false unless reference && TS.python_node_type(reference) == "attribute"
      names = text(reference).split('.')
      return false unless (3..12).includes?(names.size)
      current = env[names.shift]?.as?(Instance) || return false
      last_call = names.pop if invoked
      names.each do |name|
        tick
        fn, _ = current.method(name) || return false
        return false unless fn.index.decorators[fn.decl.row]?.try(&.includes?("property"))
        current = selected_instance(current, fn) || return false
      end
      if last_call
        fn, _ = current.method(last_call) || return false
        current = selected_instance(current, fn) || return false
      end
      fn, owner = current.method("__call__") || return false
      return false unless fn.decl.params.size == 2
      node = TS.field(statement, "definition") || return false
      handler = @index.function_rows[TS.node_start_row(node)]? || return false
      locals = Env.new
      locals["self"] = current
      locals[OWNER] = owner
      locals[SITE] = TS.node_start_row(expr)
      locals[fn.decl.params.last.name] = HandlerRef.new(handler.name, HandlerSite.new(@path, handler.row))
      execute(fn, locals, depth, guarded)
      true
    end

    private def selected_instance(current, fn) : Instance?
      call = fn.index.returned_call(fn.decl.row) || return
      if replacement?(fn, call)
        copy = Instance.new
        copy.chain.concat(current.chain)
        copy.fields.merge!(current.fields)
        call.args.skip(1).each do |arg|
          field = "self.#{arg.keyword || return}"
          # Changes to unrelated metadata (e.g. response options) do not
          # contribute to the sets iterated by the callable.
          next unless current.fields.has_key?(field)
          copy.fields[field] = selected_values(current, fn, field, arg) || return
        end
        return copy
      end
      return unless call.args.first?.try(&.value) == "self"
      cls = definition(fn.file, fn.source, fn.index, call.callee, call.scope, call.row) || return
      return unless cls.index.decorators[cls.decl.row]?.try(&.includes?("dataclass"))
      fields = cls.index.fields.select(&.scope.==(cls.decl.row))
      instance = Instance.new
      instance.chain << cls
      fields.each_with_index do |field, i|
        key = "self.#{field.name}"
        if arg = call.argument(i, field.name)
          if arg.value == "self"
            instance.fields[key] = current
          elsif (items = arg.strings) && items.size == arg.elements.try(&.size)
            instance.fields[key] = items
          else
            return
          end
        elsif field.default.matches?(/\Afield\(\s*default_factory\s*=\s*set\s*\)\z/)
          instance.fields[key] = [] of String
        end
      end
      instance
    end

    private def replacement?(fn, call) : Bool
      return false unless call.args.first?.try(&.value) == "self"
      binding = fn.index.visible_binding(call.callee, call.scope, call.row)
      binding.is_a?(Index::Import) && binding.target == "dataclasses.replace"
    end

    private def selected_values(current, fn, field, arg) : Array(String)?
      existing = current.fields[field]?.as?(Array(String)) || return
      return [] of String if arg.value == "set()"
      return unless arg.kind == "call"
      call = fn.index.calls.find { |c| c.scope == fn.decl.row && c.start_byte == arg.start_byte } || return
      return unless call.receiver == "self" && call.args.size == 1
      value = call.args.first.literal || return
      helper, _ = current.method(call.name) || return
      return unless helper.decl.params.size == 2
      expression = helper.index.returned_values[helper.decl.row]? || return
      return unless expression.delete(" \n\t\r") == "{*#{field},#{helper.decl.params.last.name}}"
      (existing + [value]).uniq
    end

    def self.fixture_builder?(source : String) : Bool
      source.includes?("@pytest.fixture") && source.matches?(/@\w+\.\w+\.\w+/)
    end

    # When scanning an explicitly included example, fixture injection can
    # supply a builder via an inherited factory. Require both the provider
    # and the consumer to be fixtures, and a proven FastAPI default factory.
    private def visit_builder_fixtures : Nil
      @index.functions.each do |consumer|
        owner = consumer.scope.try { |id| @index.class_rows[id]? } || next
        next unless @index.decorators[consumer.row]?.try(&.includes?("pytest.fixture"))
        returned = @index.returned_call(consumer.row) || next
        key = returned.receiver
        next unless consumer.params.any?(&.name.==(key)) && consumer.body.includes?("@#{key}.")
        builder = fixture_instance(owner, key) || next
        build, _ = builder.method(returned.name) || next
        result = build.index.returned_call(build.decl.row) || next
        target = result.args.compact_map { |arg| builder.fields[arg.value]?.as?(Target) }.first? || next
        if result.args.size == 1
          target.wrapper = build.index.import_target(result.callee, result.scope, result.row)
        end
        node = @functions[consumer.row]? || next
        body = TS.field(node, "body") || next
        env = Env.new
        env[key] = builder
        visit(body, env, 0, false, true)
      end
    end

    # Follow a builder returning Selected[Row], where Selected is the
    # result of a second method choosing one of its declared type fields.
    # Do not carry the default through an unknown wrapper or replacement.
    private def selected_response_model(call, env) : ResponseType?
      arg = call.args.find(&.keyword.==("response_model")) || return
      inner = nested_call(call, arg) || return
      instance = env["self"]?.as?(Instance) || return
      return unless inner.receiver == "self"
      fn, owner = instance.method(inner.name) || return
      return unless fn.file == @path
      value = @index.returned_values[fn.decl.row]? || return
      name = value.match(/\A(\w+)\[\w+\]\z/).try(&.[1]) || return
      locals = arguments(fn, inner, env, instance, owner)
      assignments = @index.assignments.select { |a| a.scope == fn.decl.row && a.name == name }
      return if assignments.size != 1 || assignments.first.conditional
      selector = @index.calls.find(&.start_byte.==(assignments.first.start_byte)) || return
      return unless selector.receiver == "self"
      method, base = instance.method(selector.name) || return
      return unless method.file == @path
      result = @index.returned_values[method.decl.row]? || return
      body = TS.field(@functions[method.decl.row]? || return, "body") || return
      inputs = arguments(method, selector, locals, instance, base)
      inputs.delete(result)
      parts(body).each do |statement|
        case TS.python_node_type(statement)
        when "if_statement"
          branch = selected_body(statement, inputs) || next
          statements = parts(branch)
          return unless statements.size == 1
          assignment = TS.first_named_arg(statements.first) || return
          return unless TS.python_node_type(assignment) == "assignment" && text(TS.field(assignment, "left") || return) == result
          rhs = TS.field(assignment, "right") || return
          if TS.python_node_type(rhs) == "subscript"
            previous = inputs[result]?.as?(ResponseType) || return
            inputs[result] = wrapped_type(rhs, previous, result, method) || return
          else
            inputs[result] = evaluate(rhs, inputs).as?(ResponseType) || return
          end
        when "return_statement"
          return inputs[result]?.as?(ResponseType)
        else
          return
        end
      end
      nil
    end

    # Resolve Wrapper[T] through a single class subscription method.
    # The imported module can expose a typing-only alias in the other arm.
    private def wrapped_type(rhs, previous, result, method) : ResponseType?
      return if previous.generic
      args = parts(rhs)
      return unless args.size == 2 && text(args.last) == result
      name = text(args.first)
      return unless @index.import_target(name, method.decl.row, TS.node_start_row(rhs))
      _, source, symbol = @resolver.try(&.call(@path, @source, name)) || return
      index = Index.parse(source)
      decl = index.visible_binding(symbol, nil, Int32::MAX)
      if decl == :unknown
        candidates = index.classes.select { |c| !c.scope && c.name == symbol }
        return unless candidates.size == 1
        decl = candidates.first
        path = index.branch_path(decl.row)
        return unless path.size == 1 && path.first < 0
        row = -path.first - 1
        guard = source.lines[row]?.try(&.strip.match(/\Aif\s+([\w.]+)\s*:\z/)) || return
        return unless index.import_target(guard[1], nil, row) == "typing.TYPE_CHECKING"
        return unless index.visible_binding(symbol, nil, decl.end_row) == decl
        return if index.assignments.any? { |a| !a.scope && a.name == symbol && a.row > decl.row }
      end
      return unless decl.is_a?(Index::Declaration) && index.class_rows.has_key?(decl.row)
      methods = index.methods_by_scope[decl.row]?.try(&.select(&.name.==("__class_getitem__"))) || return
      return unless methods.size == 1 && methods.first.params.size == 2
      fn = methods.first
      return if index.decorators[fn.row]?.try(&.any? { |d| d != "classmethod" && index.import_target(d, fn.scope, fn.row) != "functools.cache" })
      expression = index.returned_values[fn.row]? || return
      applied_type(expression, index, fn.row, fn.end_row, fn.params.last.name, previous)
    end

    # One imported outer type, one type argument and one modifier call.
    # Reject additional modifiers rather than silently losing their effects.
    private def applied_type(expression, index, scope, row, variable = nil, previous = nil) : ResponseType?
      return if expression.bytesize > MAX_PATH
      match = expression.match(/\A([\w.]+)\[\s*([\w.]+)\s*,\s*([\w.]+)\(\s*\w*\s*\)\s*,?\s*\]\z/) || return
      generic = index.import_target(match[1], scope, row) || return
      option = index.import_target(match[3], scope, row) || return
      if previous
        return unless match[2] == variable
        previous.copy_with(generic: generic, option: option)
      elsif base = index.import_target(match[2], scope, row)
        ResponseType.new(base, generic, option)
      end
    end

    private def fixture_instance(owner, name) : Instance?
      suite = Instance.new
      suite.chain << Definition.new(@path, @source, @index, owner)
      owner.bases.each do |base|
        if parent = definition(@path, @source, @index, base, owner.scope, owner.row)
          suite.chain << parent
        end
      end
      fn, _ = suite.method(name) || return
      return unless fn.index.decorators[fn.decl.row]?.try(&.includes?("pytest.fixture"))
      constructor = fn.index.returned_call(fn.decl.row) || return
      if constructor.receiver == "self"
        fn, _ = suite.method(constructor.name) || return
        constructor = fn.index.returned_call(fn.decl.row) || return
      end
      name = constructor.receiver.empty? ? constructor.callee : constructor.receiver
      cls = definition(fn.file, fn.source, fn.index, name, constructor.scope, constructor.row) || return
      return unless cls.index.decorators[cls.decl.row]?.try(&.includes?("dataclass"))
      builder = Instance.new
      builder.chain << cls
      cls.index.calls.each do |call|
        next unless call.scope == cls.decl.row && call.name == "field"
        key = call.binding || next
        factory = call.keyword("default_factory") || next
        binding = cls.index.visible_binding(factory, call.scope, call.row)
        next unless binding.is_a?(Index::Import) && binding.target == "fastapi.FastAPI"
        builder.fields["self.#{key}"] = Target.new("", "", false)
      end
      return if builder.fields.empty?
      cls.index.fields.each do |field|
        next unless field.scope == cls.decl.row && field.default.matches?(/\A\w+\z/)
        if symbol = cls.index.import_target(field.default, field.scope, field.row)
          builder.fields["self.#{field.name}"] = ResponseType.new(symbol)
        end
      end
      if constructor.receiver.empty?
        return builder if constructor.args.empty?
      elsif method = builder.method(constructor.name)
        factory = method.first
        return unless factory.index.decorators[factory.decl.row]?.try(&.includes?("classmethod"))
        result = factory.index.returned_call(factory.decl.row) || return
        return unless result.callee == "cls" && result.args.size == 1 && metadata_keys?(result.args.last, builder)
        update_types(builder, factory, result.args.last, constructor, fn.index)
        return builder
      end
      nil
    end

    # In a comprehension such as **{f"_{k}_type": v for ...} the fixed
    # parts of each key can prove the application field is untouched.
    private def metadata_keys?(arg, builder) : Bool
      return false unless arg.kind == "dictionary_splat"
      match = arg.value.match(/\A\*\*\{f["'](\w*)\{\w+\}(\w*)["']\s*:\s*\w+\s+for\b/) || return false
      builder.fields.none? do |key, value|
        next false unless value.is_a?(Target)
        name = key.lchop("self.")
        name.starts_with?(match[1]) && name.ends_with?(match[2])
      end
    end

    private def keeps_builder?(builder, key, call) : Bool
      return false unless builder.fields.values.any? { |v| v.is_a?(Target) && v.name.empty? }
      if call.receiver == key && call.args.empty?
        fn, _ = builder.method(call.name) || return false
        result = fn.index.returned_call(fn.decl.row) || return false
        return replacement?(fn, result) && result.args.size == 2 && result.args.last.value == "FastAPI()" &&
          builder.fields["self.#{result.args.last.keyword}"]?.is_a?(Target)
      end
      return false unless call.receiver.starts_with?("#{key}.")
      prop, _ = builder.method(call.receiver.lchop("#{key}.")) || return false
      return false unless prop.index.decorators[prop.decl.row]?.try(&.includes?("property"))
      proxy = selected_instance(builder, prop) || return false
      method, _ = proxy.method(call.name) || return false
      result = method.index.returned_call(method.decl.row) || return false
      binding = method.index.visible_binding(result.callee, result.scope, result.row)
      return false unless binding.is_a?(Index::Import) && binding.target == "dataclasses.replace" && result.args.size == 2 &&
                          proxy.fields[result.args.first.value]? == builder && metadata_keys?(result.args.last, builder)
      update_types(builder, method, result.args.last, call, @index)
      true
    end

    private def update_types(builder, method, splat, call, index) : Nil
      # A dataclass copy can change the selected response type but leave
      # the application untouched. Only trust known keyword substitutions.
      mask = splat.value.match(/\A\*\*\{f["'](\w*)\{(\w+)\}(\w*)["']\s*:\s*(\w+)\s+for\s+\2,\s*\4\s+in\s+(\w+)\.items\(\)(?:\s+if\s+\4 is not None)?\s*\}\z/)
      unless mask && method.decl.params.last?.try(&.name) == "**#{mask[5]}" && call.args.all?(&.keyword)
        builder.fields.reject! { |_, v| v.is_a?(ResponseType) }
        return
      end
      call.args.each do |arg|
        field = "self.#{mask[1]}#{arg.keyword}#{mask[3]}"
        next unless builder.fields[field]?.is_a?(ResponseType)
        value = case arg.kind
                when "subscript"
                  applied_type(arg.value, index, call.scope, call.row)
                when "identifier", "attribute"
                  index.import_target(arg.value, call.scope, call.row).try { |symbol| ResponseType.new(symbol) }
                end
        value ? (builder.fields[field] = value) : builder.fields.delete(field)
      end
    end
  end
end
