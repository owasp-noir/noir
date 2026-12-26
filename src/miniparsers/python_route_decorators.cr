module Noir
  class PythonRouteExpansion
    # In a fluent decorator each property selects a fresh set of cases.
    # Follow the class definitions, never infer URL parts from property names.
    private def apply_decorator(statement, expr, env, depth, guarded) : Bool
      return false if depth > 6
      invoked = TS.node_type(expr) == "call"
      reference = invoked ? TS.field(expr, "function") : expr
      return false unless reference && TS.node_type(reference) == "attribute"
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
        next unless result.args.any? { |arg| builder.fields[arg.value]?.is_a?(Target) }
        node = @functions[consumer.row]? || next
        body = TS.field(node, "body") || next
        env = Env.new
        env[key] = builder
        visit(body, env, 0, false, true)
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
      if constructor.receiver.empty?
        return builder if constructor.args.empty?
      elsif method = builder.method(constructor.name)
        factory = method.first
        return unless factory.index.decorators[factory.decl.row]?.try(&.includes?("classmethod"))
        result = factory.index.returned_call(factory.decl.row) || return
        return builder if result.callee == "cls" && result.args.size == 1 && metadata_keys?(result.args.last, builder)
      end
      nil
    end

    # In a comprehension such as **{f"_{k}_type": v for ...} the fixed
    # parts of each key can prove the application field is untouched.
    private def metadata_keys?(arg, builder) : Bool
      return false unless arg.kind == "dictionary_splat"
      match = arg.value.match(/\A\*\*\{f["'](\w*)\{\w+\}(\w*)["']\s*:\s*\w+\s+for\b/) || return false
      builder.fields.keys.none? do |key|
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
      binding.is_a?(Index::Import) && binding.target == "dataclasses.replace" && result.args.size == 2 &&
        proxy.fields[result.args.first.value]? == builder && metadata_keys?(result.args.last, builder)
    end
  end
end
