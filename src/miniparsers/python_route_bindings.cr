module Noir
  class PythonRouteExpansion
    # The two keys cannot collide with Python identifiers.
    private SITE  = "@site"
    private OWNER = "@owner"

    private enum Flag
      Enabled
      Disabled
    end

    private record ClassName, name : String, attributes : Hash(String, String), model : BodySource? = nil, primary_key : String? = nil
    private record TableName, name : String, primary_key : String?
    private record Keywords, args : Array(Index::Argument)
    private record Definition, file : String, source : String, index : Index, decl : Index::Declaration

    private class Instance
      getter fields = Env.new
      getter assigned = Set(String).new
      getter bodies = {} of String => BodySource
      getter dependencies = {} of String => Tuple(String, Int32)
      getter chain = [] of Definition
      property target : Target?

      def method(name : String, start = 0) : Tuple(Definition, Int32)?
        @chain.each_with_index do |owner, i|
          next if i < start
          methods = owner.index.methods_by_scope[owner.decl.row]? || next
          if fn = methods.reverse_each.find(&.name.==(name))
            return {owner.copy_with(decl: fn), i}
          end
        end
      end
    end

    # Local builders commonly return (app, engine, session) or just app.
    # Require the matching component to be an unconditional FastAPI binding.
    private def returned_app(factory, call, left) : String?
      binding = @index.visible_binding(call.callee, call.scope, call.row)
      return unless binding.is_a?(Index::Declaration) && binding.row == TS.node_start_row(factory)
      body = TS.field(factory, "body") || return
      last = parts(body).last? || return
      return unless TS.python_node_type(last) == "return_statement"
      value = TS.first_named_arg(last) || return
      values = TS.python_node_type(value).in?("expression_list", "tuple") ? parts(value) : [value]
      targets = TS.python_node_type(left).in?("pattern_list", "tuple_pattern") ? parts(left) : [left]
      return unless values.size == targets.size
      values.each_with_index do |item, i|
        next unless TS.python_node_type(item) == "identifier" && text(item) == text(targets[i])
        definitions = @index.assignments.select { |a| a.scope == binding.row && a.name == text(item) }
        next if definitions.size != 1 || definitions.first.conditional
        return text(item) if @index.calls.any? { |c| c.scope == binding.row && c.binding == text(item) && c.name == "FastAPI" }
      end
      nil
    end

    private def table_name(call) : TableName?
      return unless @index.import_target(call.callee, call.scope, call.row) == "sqlalchemy.Table"
      name = call.argument(0, "name").try(&.literal) || return
      columns = [] of Call
      call.args.skip(2).each do |arg|
        next if arg.keyword
        column = nested_call(call, arg) || return TableName.new(name, nil)
        return TableName.new(name, nil) unless @index.import_target(column.callee, column.scope, column.row) == "sqlalchemy.Column"
        columns << column
      end
      TableName.new(name, column_name(@index, columns))
    end

    private def lookup(key : String, env) : Value?
      return env[key]? if env.has_key?(key)
      return env["self"]? if key == "super()"
      object, _, attr = key.rpartition('.')
      case owner = env[object]?
      when TableName
        return owner.name if attr == "name"
      when ClassName
        return owner.name if attr == "__name__"
        return owner.attributes[attr]?
      end
      if key.ends_with?(".__name__")
        return env["self"]?.as?(Instance).try(&.fields[key.rchop(".__name__")]?).as?(ClassName).try(&.name)
      end
      env["self"]?.as?(Instance).try(&.fields[key]?)
    end

    private def nested_call(call, arg) : Call?
      start = arg.start_byte
      finish = start + arg.value.bytesize
      return unless start > call.start_byte && finish < call.end_byte
      call_at(start, finish).try { |nested| nested if nested.callee == arg.reference }
    end

    # Resolve only visible declarations and explicit imports. In particular
    # never locate a class by its short name across the entire checkout.
    private def definition(file, source, index, name, scope, row) : Definition?
      head, _, attr = name.partition('.')
      binding = index.visible_binding(head, scope, row)
      case binding
      when Index::Declaration
        Definition.new(file, source, index, binding) if attr.empty?
      when Index::Import
        resolver = @resolver || return
        location, code, symbol = resolver.call(file, source, name) || return
        external = Index.parse(code)
        decl = external.visible_binding(symbol, nil, Int32::MAX)
        Definition.new(location, code, external, decl) if decl.is_a?(Index::Declaration)
      end
    end

    # Follow a single project base at each step. Generic type arguments
    # do not change the runtime base. Ambiguous dispatch is left alone.
    private def ancestry(instance, owner) : Nil
      8.times do
        tick
        return if instance.chain.includes?(owner)
        instance.chain << owner
        decl = owner.decl
        bases = decl.bases.map(&.partition('[').first).reject(&.in?("Generic", "ABC", "object"))
        return unless bases.size == 1
        base = bases.first
        binding = owner.index.visible_binding(base.partition('.').first, decl.scope, decl.row)
        if binding.is_a?(Index::Import) && (binding.target == "fastapi.APIRouter" || (binding.target == "fastapi" && base.ends_with?(".APIRouter")))
          instance.target = Target.new("", "", true)
          return
        end
        owner = definition(owner.file, owner.source, owner.index, base, decl.scope, decl.row) || return
        return unless owner.index.class_rows.has_key?(owner.decl.row)
      end
    end

    private def construct(call : Call, env, depth, guarded) : Instance?
      return if depth > 6 || call.branch.inactive?
      return unless call.name[0]?.try(&.uppercase?) || @index.imports.any? { |item| item.name == call.name && item.target.split('.').last[0]?.try(&.uppercase?) }
      owner = definition(@path, @source, @index, call.callee, call.scope, call.row) || return
      return unless owner.index.class_rows.has_key?(owner.decl.row)
      instance = Instance.new
      ancestry(instance, owner)
      return unless instance.target || instance.chain.any? { |base| base.decl.body.matches?(/\.(?:add_api_(?:websocket_)?route|get|post|put|patch|delete|head|options|websocket|api_route)\s*\(/) }
      instance.chain.reverse_each do |base|
        base.index.assignments.each do |attr|
          next if attr.scope != base.decl.row
          if (literal = attr.literal) && !attr.conditional
            instance.fields["self.#{attr.name}"] = literal
          else
            instance.fields.delete("self.#{attr.name}")
          end
        end
      end
      if init = instance.method("__init__")
        invoke(init[0], call, env, depth, guarded, instance, init[1])
      elsif instance.target
        set_prefix(instance, call, env)
      elsif owner.index.decorators[owner.decl.row]?.try(&.includes?("dataclass"))
        owner.index.fields.select(&.scope.==(owner.decl.row)).each_with_index do |field, i|
          arg = call.argument(i, field.name) || next
          if target = lookup(arg.value, env).as?(Target)
            instance.fields["self.#{field.name}"] = target
          end
        end
      end
      instance
    end

    private def set_prefix(instance, call, env)
      target = instance.target || return
      args = unpack(call, env)
      if prefix = args.find(&.keyword.==("prefix"))
        target.prefix = string_value(prefix.value, env)
      else
        target.prefix = args.any?(&.kind.==("dictionary_splat")) ? nil : ""
      end
    end

    private def dispatch(call, env, depth, guarded) : Bool
      return false if depth > 6
      if instance = lookup(call.receiver, env).as?(Instance)
        via_super = call.receiver == "super()"
        start = via_super ? (env[OWNER]?.as?(Int32) || 0) + 1 : 0
        if method = instance.method(call.name, start)
          invoke(method[0], call, env, depth, guarded, instance, method[1])
          return true
        elsif via_super && call.name == "__init__"
          set_prefix(instance, call, env)
          return true
        end
      elsif @resolver && !@helpers.has_key?(call.callee) && call.args.any? { |arg| lookup(arg.value, env).is_a?(Target) }
        if fn = definition(@path, @source, @index, call.callee, call.scope, call.row)
          if fn.index.function_rows.has_key?(fn.decl.row)
            invoke(fn, call, env, depth, guarded)
            return true
          end
        end
      end
      false
    end

    # Expand a factory once per visible call, keeping exclusions and
    # prefixes paired. An unknown mapping must not activate all defaults.
    private def factory_inputs(decl) : Array(Call)
      calls = [] of Call
      @index.calls.each do |call|
        next if call.callee != decl.name || call.branch.inactive? || call.scope == decl.row
        binding = @index.visible_binding(call.callee, call.scope, call.row)
        next unless binding.is_a?(Index::Declaration) && binding.row == decl.row
        args = unpack(call, Env.new).map do |arg|
          # Capture the caller's value before entering the factory. A
          # shadowed flag must not be read from its globals on forwarding.
          next arg unless arg.kind == "identifier" && arg.keyword
          value = @index.visible_binding(arg.value, call.scope, call.row)
          if value.is_a?(Index::Assignment) && value.kind.in?("true", "false", "none", "integer", "string") && !value.conditional
            arg.copy_with(kind: value.kind, value: value.value, literal: value.literal)
          elsif value.is_a?(Index::Declaration) || value.is_a?(Index::Import)
            arg
          else
            arg.copy_with(value: "")
          end
        end
        keys = args.compact_map(&.keyword)
        next if keys.uniq.size != keys.size
        calls << call.copy_with(args: args)
        break if calls.size >= 32
      end
      calls
    end

    # Only expand a single unfiltered comprehension over a closed list
    # of strings. A sampled subset or unknown list cannot enable defaults.
    private def option_comprehension(dict, call) : Array(Index::Argument)?
      nodes = parts(dict)
      return unless nodes.size == 2
      pair, clause = nodes
      return unless TS.python_node_type(clause) == "for_in_clause"
      target = TS.field(clause, "left") || return
      return unless TS.python_node_type(target) == "identifier"
      key = TS.field(pair, "key") || return
      value = TS.field(pair, "value") || return
      iterable = TS.field(clause, "right") || return
      expr = text(iterable)
      row = TS.node_start_row(dict)
      if TS.python_node_type(iterable) == "identifier"
        binding = @index.collection_binding(expr, call.scope, row) || return
        expr = binding.value
        row = binding.row
      end
      if match = expr.match(/\A(\w+)\.(\w+)\(\)\z/)
        owner = definition(@path, @source, @index, match[1], call.scope, row) || return
        return unless owner.index.class_rows.has_key?(owner.decl.row)
        instance = Instance.new
        ancestry(instance, owner)
        fn, _ = instance.method(match[2]) || return
        return unless fn.decl.params.empty? && fn.index.decorators[fn.decl.row]? == ["staticmethod"]
        expr = fn.index.returned_values[fn.decl.row]? || return
      end
      return if expr.bytesize > MAX_PATH || !expr[0]?.in?('[', '(', '{')
      items = Index.parse("f(#{expr})").calls.first?.try(&.args.first?) || return
      values = items.strings || return
      return if values.size > 64 || values.size != items.elements.try(&.size)
      args = [] of Index::Argument
      values.uniq.each do |item|
        tick
        env = Env.new
        env[text(target)] = item
        name = evaluate(key, env).as?(String) || return
        args << (literal_option(name, value) || return)
      end
      args
    end

    private def literal_keywords(arg, call) : Array(Index::Argument)?
      name = arg.value.lchop("**").strip
      if name.starts_with?('{')
        dict = @dictionaries[arg.start_byte + (arg.value.byte_index('{') || return)]? || return
      else
        binding = @index.collection_binding(name, call.scope, call.row) || return
        dict = @dictionaries[binding.start_byte]? || return
      end
      return option_comprehension(dict, call) if TS.python_node_type(dict) == "dictionary_comprehension"
      args = [] of Index::Argument
      TS.each_named_arg(dict) do |pair|
        return unless TS.python_node_type(pair) == "pair" && args.size < 64
        key = TreeSitterPythonRouteExtractor.string_literal(TS.field(pair, "key") || return, @source) || return
        value = TS.field(pair, "value") || return
        args << (literal_option(key, value) || return)
      end
      args
    end

    private def literal_option(key, value) : Index::Argument?
      kind = TS.python_node_type(value)
      return unless kind.in?("true", "false", "none", "integer", "string")
      literal = TreeSitterPythonRouteExtractor.string_literal(value, @source) if kind == "string"
      return if kind == "string" && !literal
      Index::Argument.new("#{key}=#{text(value)}", key, text(value), kind, literal, nil, nil, nil)
    end

    # **options is a fresh mapping on every call. Replace entries on
    # writes, whereas duplicate keywords at the call site are invalid.
    private def update_options(call, env) : Nil
      name = call.receiver
      options = env[name]?.as?(Keywords) || return
      case call.name
      when "pop"
        key = call.args.first?.try(&.literal)
        if key
          env[name] = Keywords.new(options.args.reject(&.keyword.==(key)))
        else
          env.delete(name)
        end
      when "update"
        additions = unpack(call, env)
        if additions.all?(&.keyword) && options.args.size + additions.size <= 64
          keys = additions.map(&.keyword)
          env[name] = Keywords.new(options.args.reject { |arg| keys.includes?(arg.keyword) } + additions)
        else
          env.delete(name)
        end
      when "clear"
        env[name] = Keywords.new([] of Index::Argument)
      when "setdefault", "popitem", "__setitem__", "__delitem__"
        env.delete(name)
      end
    end

    private def assign_option(left, right, env) : Nil
      name = text(TS.field(left, "value") || return)
      options = env[name]?.as?(Keywords) || return
      key = TS.field(left, "subscript").try { |node| TreeSitterPythonRouteExtractor.string_literal(node, @source) }
      if key && (arg = literal_option(key, right)) && options.args.size < 64
        env[name] = Keywords.new(options.args.reject(&.keyword.==(key)) + [arg])
      else
        env.delete(name)
      end
    end

    private def unpack(call, env) : Array(Index::Argument)
      call.args.flat_map do |arg|
        if arg.kind == "dictionary_splat"
          kw = env[arg.value.lchop("**").strip]?.as?(Keywords)
          kw.try(&.args) || literal_keywords(arg, call) || [arg]
        else
          [arg]
        end
      end
    end

    private def verbs_for(arg, env) : Array(String)?
      return arg.strings || env[arg.value]?.as?(Array(String)) unless items = arg.elements
      verbs = [] of String
      items.each do |item|
        if item.starts_with?('*')
          verbs.concat(env[item.lchop('*')]?.as?(Array(String)) || return)
        else
          verbs << (string_value(item, env) || return)
        end
      end
      verbs unless verbs.empty?
    end

    private def actual(expr : String, env) : Value?
      case expr
      when "True"          then Flag::Enabled
      when "False", "None" then Flag::Disabled
      else
        if expr.matches?(/\A\w+ or [\w.]+\z/)
          left, _, right = expr.partition(" or ")
          value = lookup(left, env)
          return value if value.is_a?(ClassName)
          return value if value.is_a?(String) && !value.empty?
          return lookup(right, env) if value == Flag::Disabled || value == ""
          return
        end
        lookup(expr, env) || string_value(expr, env) || integer(expr, env)
      end
    end

    private def nested_function(factory : Definition, name : String) : Index::Declaration?
      methods = factory.index.methods_by_scope[factory.decl.row]? || return
      matching = methods.select(&.name.==(name))
      return unless matching.size == 1
      return if factory.index.assignments.any? { |a| a.scope == factory.decl.row && a.name == name }
      return if factory.index.decorators.has_key?(matching.first.row)
      matching.first
    end

    private def returned_handler(arg, call, env) : HandlerRef?
      return unless arg.kind == "call"
      inner = nested_call(call, arg) || return
      factory = if instance = lookup(inner.receiver, env).as?(Instance)
                  instance.method(inner.name).try(&.first)
                else
                  definition(@path, @source, @index, inner.callee, call.scope, call.row)
                end
      return unless factory && factory.index.function_rows.has_key?(factory.decl.row)
      name = factory.index.returned_values[factory.decl.row]? || return
      handler = nested_function(factory, name) || return
      site = HandlerSite.new(factory.file, handler.row)
      if instance
        handler.params.each do |param|
          if model = instance.bodies[param.type]?
            site.bodies[param.name] = model
          end
          if dependency = instance.dependencies[param.default]?
            site.dependencies[param.name] = dependency
          end
        end
      end
      HandlerRef.new(name, site)
    end

    # The declared request model and the database table are independent.
    # Only use the table to resolve an explicit projection in schema_factory.
    private def column_name(index, calls) : String?
      key = nil
      calls.each do |call|
        target = index.import_target(call.callee, call.scope, call.row)
        next unless target == "sqlalchemy.Column"
        return if call.args.any?(&.kind.in?("dictionary_splat", "list_splat"))
        next unless flag = call.keyword("primary_key")
        next if flag == "False"
        return if flag != "True" || !call.branch.always? || call.keyword("key")
        # Both supported expressions explicitly index column zero. A
        # composite key still leaves the other columns in the input model.
        key ||= call.argument(0, "name").try(&.literal) || call.binding || return
      end
      key
    end

    private def primary_key(owner) : String?
      return unless owner.decl.body.includes?("primary_key")
      return if owner.decl.body.includes?("__table_args__")
      columns = owner.index.calls.select { |c| c.scope == owner.decl.row && c.binding }
      column_name(owner.index, columns)
    end

    private def column_key(node, env) : String?
      case TS.python_node_type(node)
      when "subscript"
        if match = text(node).match(/\A(\w+)\.__table__\.primary_key\.columns\.keys\(\)\[0\]\z/)
          env[match[1]]?.as?(ClassName).try(&.primary_key)
        end
      when "attribute"
        if match = text(node).match(/\A(\w+)\.primary_key\.columns\.values\(\)\[0\]\.name\z/)
          env[match[1]]?.as?(TableName).try(&.primary_key)
        end
      end
    end

    private def body_model(owner : Definition, depth = 0) : BodySource?
      return if depth > 6
      decl = owner.decl
      decl.bases.each do |base|
        tick
        case owner.index.import_target(base, decl.scope, decl.row)
        when "pydantic.BaseModel"
          return BodySource.new(owner.file, decl.name)
        when "ormar.Model"
          return BodySource.new(owner.file, decl.name, ormar: true)
        else
          next unless base.matches?(/\A\w+\z/)
          parent = owner.index.visible_binding(base, decl.scope, decl.row)
          next unless parent.is_a?(Index::Declaration) && owner.index.class_rows.has_key?(parent.row)
          if inherited = body_model(owner.copy_with(decl: parent), depth + 1)
            return BodySource.new(owner.file, decl.name) unless inherited.ormar
          end
        end
      end
      nil
    end

    private def imported_model(arg, call) : ClassName?
      return unless arg.kind.in?("identifier", "attribute") && @resolver
      return unless @index.import_target(arg.value, call.scope, call.row)
      owner = definition(@path, @source, @index, arg.value, call.scope, call.row) || return
      return unless owner.index.class_rows.has_key?(owner.decl.row)
      model = body_model(owner) || return
      ClassName.new(owner.decl.name, {} of String => String, model)
    end

    # Only project fields for the simple Pydantic comprehension that
    # copies every required field except one named key. Other create_model
    # calls still establish a body, but not its individual fields.
    private def generated_body(call, env) : BodySource?
      return if call.callee.starts_with?("self.")
      factory = definition(@path, @source, @index, call.callee, call.scope, call.row) || return
      index = factory.index
      scope = factory.decl.row
      constructor = index.returned_call(scope)
      unless constructor
        result = index.returned_values[scope]? || return
        assignments = index.assignments.select { |a| a.scope == scope && a.name == result }
        return if assignments.size != 1 || assignments.first.conditional
        constructor = index.calls.find { |c| c.scope == scope && c.binding == result } || return
      end
      binding = index.visible_binding(constructor.callee, scope, constructor.row)
      return unless binding.is_a?(Index::Import) && binding.target == "pydantic.create_model"
      opaque = BodySource.new
      args = constructor.args.reject(&.keyword.==("__model_name"))
      return opaque unless args.size == 1 && args.first.kind == "dictionary_splat"
      mapping = index.visible_binding(args.first.value.lchop("**"), scope, constructor.row)
      return opaque unless mapping.is_a?(Index::Assignment) && mapping.kind == "dictionary_comprehension"
      parts = mapping.value.match(/\A\{\s*(\w+)\.name\s*:\s*\(\1\.type_,\s*\.\.\.\)\s+for\s+\1\s+in\s+(\w+)\.__fields__\.values\(\)\s+if\s+\1\.name\s*!=\s*(\w+)\s*\}\z/) || return opaque
      model_arg = factory.decl.params.index(&.name.==(parts[2])) || return opaque
      key_arg = factory.decl.params.index(&.name.==(parts[3])) || return opaque
      input = call.argument(model_arg, parts[2]) || return opaque
      model = lookup(input.value, env).as?(ClassName).try(&.model) || return opaque
      key = call.argument(key_arg, parts[3]) || return opaque
      excluded = key.literal || lookup(key.value, env).as?(String) || return opaque
      model.copy_with(excluded: excluded)
    end

    private def returned_dependency(call) : Tuple(String, Int32)?
      factory = definition(@path, @source, @index, call.callee, call.scope, call.row) || return
      wrapper = factory.index.returned_call(factory.decl.row) || return
      marker = factory.index.visible_binding(wrapper.callee, wrapper.scope, wrapper.row)
      return unless marker.is_a?(Index::Import) && marker.target == "fastapi.Depends"
      name = wrapper.argument(0, "dependency").try(&.reference) || return
      dependency = nested_function(factory, name) || return
      {factory.file, dependency.row}
    end

    private def arguments(fn, call, env, instance, owner) : Env
      locals = Env.new
      locals[SITE] = env[SITE]? || call.row
      if instance
        locals["self"] = instance
        locals[OWNER] = owner
      end
      args = unpack(call, env)
      params = fn.decl.params
      forwarded = call.copy_with(args: args)
      params.each_with_index do |param, i|
        next if instance && i == 0
        if param.name.starts_with?("**")
          extras = args.select { |arg| arg.kind == "dictionary_splat" || (arg.keyword && params.none?(&.name.==(arg.keyword))) }
          locals[param.name.lchop("**")] = Keywords.new(extras)
          next
        end
        arg = forwarded.argument(instance ? i - 1 : i, param.name)
        next if !arg && args.any?(&.kind.==("dictionary_splat"))
        expr = arg.try(&.value) || param.default
        value = actual(expr, arg ? env : Env.new)
        value ||= imported_model(arg, call) if arg
        value ||= verbs_for(arg, env) if arg && arg.elements
        if !arg && (expr.starts_with?('(') || expr.starts_with?('['))
          value ||= Index.parse("f(#{expr})").calls.first?.try(&.args.first?).try { |a| verbs_for(a, env) }
        end
        value ||= returned_handler(arg, call, env) if arg && arg.kind == "call"
        if !value && arg && (helper = @helpers[expr]?)
          binding = @index.visible_binding(expr, call.scope, call.row)
          if binding.is_a?(Index::Declaration) && binding.row == TS.node_start_row(helper)
            value = HandlerRef.new(expr, HandlerSite.new(@path, binding.row))
          end
        end
        locals[param.name] = value if value
      end
      locals
    end

    private def invoke(fn, call, env, depth, guarded, instance = nil, owner = 0) : Nil
      return if depth > 6
      locals = arguments(fn, call, env, instance, owner)
      conditional = guarded || (!env.has_key?(SITE) && call.branch.conditional?)
      execute(fn, locals, depth, conditional)
    end

    private def execute(fn : Definition, locals : Env, depth : Int32, conditional : Bool) : Nil
      return if depth > 6
      if fn.file == @path
        run_method(fn.decl, locals, depth, conditional)
      elsif @state.parses < 32
        @state.parses += 1
        TS.parse_python(fn.source) do |root|
          frame = PythonRouteExpansion.new(fn.source, fn.index, fn.file, @resolver, @state)
          frame.prepare(root)
          frame.run_method(fn.decl, locals, depth, conditional)
        end
      end
    end

    protected def run_method(decl, locals, depth, guarded) : Nil
      fn = @functions[decl.row]? || return
      body = TS.field(fn, "body") || return
      @index.assignments.each do |item|
        next if item.scope || decl.params.any?(&.name.==(item.name))
        if !item.conditional && (value = item.literal || item.value.to_i?)
          locals[item.name] = value
        else
          locals.delete(item.name)
        end
      end
      visit(body, locals, depth + 1, true, guarded)
    end

    # Only a simple, local path formatter with one return can be folded.
    private def method_path(arg, call, env) : String?
      return unless arg.kind == "call"
      inner = nested_call(call, arg) || return
      instance = env["self"]?.as?(Instance) || return
      return unless inner.receiver == "self"
      fn, owner = instance.method(inner.name) || return
      return unless fn.file == @path
      node = @functions[fn.decl.row]? || return
      body = TS.field(node, "body") || return
      statements = parts(body)
      if statements.first?.try { |s| TS.python_node_type(s) == "try_statement" }
        statements = parts(TS.field(statements.first, "body") || return)
      end
      return unless statements.size == 1 && TS.python_node_type(statements.first) == "return_statement"
      expr = TS.first_named_arg(statements.first) || return
      return unless TS.python_node_type(expr) == "string"
      locals = arguments(fn, inner, env, instance, owner)
      return if text(expr).bytesize > MAX_PATH
      template = text(expr).gsub(/\{(\w+)\[(\w+)\]\}/) do
        table, key = $1, $2
        item = locals[key]?.as?(String) || return
        bindings = @index.assignments.select { |a| a.name == table }
        return if bindings.size != 1 || bindings.first.scope || bindings.first.conditional
        value = Index.string_mapping(@source, table).to_h[item]? || return
        slot = "__route_lookup_#{locals.size}"
        return if locals.has_key?(slot)
        locals[slot] = value
        "{#{slot}}"
      end
      string_value(template, locals)
    end
  end
end
