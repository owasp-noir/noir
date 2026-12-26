module Noir
  class PythonRouteExpansion
    # The two keys cannot collide with Python identifiers.
    private SITE  = "@site"
    private OWNER = "@owner"

    private enum Flag
      Enabled
      Disabled
    end

    private record ClassName, name : String, attributes : Hash(String, String)
    private record TableName, name : String
    private record Keywords, args : Array(Index::Argument)
    private record Definition, file : String, source : String, index : Index, decl : Index::Declaration

    private class Instance
      getter fields = Env.new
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
      return unless TS.node_type(last) == "return_statement"
      value = TS.first_named_arg(last) || return
      values = TS.node_type(value).in?("expression_list", "tuple") ? parts(value) : [value]
      targets = TS.node_type(left).in?("pattern_list", "tuple_pattern") ? parts(left) : [left]
      return unless values.size == targets.size
      values.each_with_index do |item, i|
        next unless TS.node_type(item) == "identifier" && text(item) == text(targets[i])
        definitions = @index.assignments.select { |a| a.scope == binding.row && a.name == text(item) }
        next if definitions.size != 1 || definitions.first.conditional
        return text(item) if @index.calls.any? { |c| c.scope == binding.row && c.binding == text(item) && c.name == "FastAPI" }
      end
      nil
    end

    private def table_name(call) : TableName?
      binding = @index.visible_binding(call.callee, call.scope, call.row)
      return unless binding.is_a?(Index::Import) && binding.target == "sqlalchemy.Table"
      call.argument(0, "name").try(&.literal).try { |name| TableName.new(name) }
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
      @index.calls.find do |other|
        other.start_byte > call.start_byte && other.end_byte < call.end_byte &&
          other.callee == arg.reference && @source.byte_slice(other.start_byte, other.end_byte - other.start_byte) == arg.value
      end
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

    private def unpack(call, env) : Array(Index::Argument)
      call.args.flat_map do |arg|
        if arg.kind == "dictionary_splat" && (kw = env[arg.value.lchop("**")]?.as?(Keywords))
          kw.args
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
          return value if value.is_a?(String) && !value.empty?
          return lookup(right, env) if value == Flag::Disabled || value == ""
          return
        end
        lookup(expr, env) || string_value(expr, env) || integer(expr, env)
      end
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
        value ||= verbs_for(arg, env) if arg && arg.elements
        if !arg && (expr.starts_with?('(') || expr.starts_with?('['))
          value ||= Index.parse("f(#{expr})").calls.first?.try(&.args.first?).try { |a| verbs_for(a, env) }
        end
        value ||= HandlerRef.new(expr) if arg && @helpers.has_key?(expr)
        locals[param.name] = value if value
      end
      locals
    end

    private def invoke(fn, call, env, depth, guarded, instance = nil, owner = 0) : Nil
      return if depth > 6
      locals = arguments(fn, call, env, instance, owner)
      conditional = guarded || (!env.has_key?(SITE) && call.branch.conditional?)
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
      if statements.first?.try { |s| TS.node_type(s) == "try_statement" }
        statements = parts(TS.field(statements.first, "body") || return)
      end
      return unless statements.size == 1 && TS.node_type(statements.first) == "return_statement"
      expr = TS.first_named_arg(statements.first) || return
      return unless TS.node_type(expr) == "string"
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
