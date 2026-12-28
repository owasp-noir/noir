require "./python_source_index"
require "./python_route_bindings"
require "./python_route_decorators"

module Noir
  # Expand bounded loops and calls with concrete router arguments. Keep
  # router identity per instance and iteration until mounts are known.
  class PythonRouteExpansion
    alias TS = TreeSitter
    alias Node = LibTreeSitter::TSNode
    alias Index = PythonSourceIndex
    alias Call = Index::Call
    record BodySource, path : String? = nil, model : String = "", excluded : String? = nil, ormar : Bool = false
    # Keep the imported symbols until the adapter can interpret the wrapper.
    record ResponseType, name : String, generic : String? = nil, option : String? = nil
    record HandlerSite, path : String, row : Int32,
      dependencies : Hash(String, Tuple(String, Int32)) = {} of String => Tuple(String, Int32),
      bodies : Hash(String, BodySource) = {} of String => BodySource,
      wrapped_model : Tuple(String, ResponseType)? = nil
    private record HandlerRef, name : String, site : HandlerSite? = nil
    alias Value = String | Int32 | Target | HandlerRef | Instance | Flag | Keywords | Array(String) | ClassName | TableName | ResponseType
    alias Env = Hash(String, Value)

    private class Target
      getter name : String
      property prefix : String?
      getter parents = [] of Tuple(Target, String)
      getter? temporary : Bool
      property wrapper : String?

      def initialize(@name, @prefix, @temporary)
      end
    end

    MAX_RANGE  = TreeSitterPythonRouteExtractor::LOOP_ITERATION_LIMIT
    MAX_PATH   =  4096
    MAX_STEPS  = 32768
    MAX_ROUTES =  4096
    # A registration keeps the file of the call and the caller's row for
    # matching a scoped mount. Syntax nodes never cross a parse boundary.
    record Linked, path : String, call : Call, site : Int32, handler : HandlerSite? = nil
    alias Resolver = Proc(String, String, String, Tuple(String, String, String)?)

    private class State
      property steps = 0
      property parses = 0
      getter pending = [] of Tuple(Target, Call, String, Bool, String, Int32?, HandlerSite?)
    end

    @dictionaries = {} of Int32 => Node
    @functions = {} of Int32 => Node
    @globals = Env.new
    @helpers = {} of String => Node
    @expanded = {} of Tuple(Int32, String, String, Array(String)) => Call
    # The source index owns each Call. Store only offsets into its array
    # so the span table does not duplicate these records for every module.
    @call_indices : Hash(Tuple(Int32, Int32), Int32)
    @inactive = Set(Int32).new

    def self.registrations(source : String, index : Index, path = "", resolver : Resolver? = nil, linked = [] of Linked) : Array(Call)
      return index.calls unless (resolver && (index.calls.any?(&.name.in?("FastAPI", "APIRouter")) || fixture_builder?(source))) || source.includes?(":0") || source.matches?(/\brange\s*\(/) || source.includes?(".add_api_route(") || source.includes?(".add_api_websocket_route(")
      # The expansion and all borrowed syntax nodes stay inside the parse.
      calls = index.calls
      TS.parse_python(source) { |root| calls = new(source, index, path, resolver).expand(root, linked) }
      calls
    end

    def initialize(@source : String, @index : Index, @path = "", @resolver : Resolver? = nil, @state = State.new)
      @call_indices = Hash(Tuple(Int32, Int32), Int32).new(initial_capacity: @index.calls.size)
      @index.calls.each_with_index { |call, i| @call_indices[{call.start_byte, call.end_byte}] = i }
    end

    private def text(node : Node) : String
      TS.node_text(node, @source)
    end

    private def parts(node : Node) : Array(Node)
      nodes = [] of Node
      TS.each_named_arg(node) { |n| nodes << n }
      nodes
    end

    private def call_at(node : Node) : Call?
      call_at(LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i)
    end

    private def call_at(start_byte : Int32, end_byte : Int32) : Call?
      @call_indices[{start_byte, end_byte}]?.try { |i| @index.calls[i] }
    end

    protected def prepare(root : Node) : Nil
      TS.walk(root) do |fn|
        kind = TS.python_node_type(fn)
        if kind.in?("dictionary", "dictionary_comprehension")
          @dictionaries[LibTreeSitter.ts_node_start_byte(fn).to_i] = fn
          next
        end
        next unless kind == "function_definition"
        decl = @index.function_rows[TS.node_start_row(fn)]? || next
        @functions[decl.row] = fn
        @helpers[decl.name] = fn unless decl.scope
      end
    end

    def expand(root : Node, linked = [] of Linked) : Array(Call)
      prepare(root)
      visit(root, @globals, 0, false, false)
      visit_builder_fixtures if @resolver && PythonRouteExpansion.fixture_builder?(@source)
      @helpers.each do |name, fn|
        decl = @index.function_rows[TS.node_start_row(fn)]
        # Uncalled route helpers must not register on a same-named global.
        next unless decl.body.includes?("FastAPI(") || decl.body.includes?("APIRouter(") || (decl.body.includes?(".include_router(") && @index.calls.any? { |call| call.scope == decl.row && call.binding && @helpers.has_key?(call.callee) })
        body = TS.field(fn, "body") || next
        locals = @globals.dup
        decl.params.each { |param| locals.delete(param.name) }
        if decl.params.any?(&.name.starts_with?("**"))
          inputs = factory_inputs(decl)
          unless inputs.empty?
            inputs.each do |call|
              bound = arguments(Definition.new(@path, @source, @index, decl), call, @globals, nil, 0)
              bound.delete(SITE)
              visit(body, locals.merge(bound), 0, false, call.branch.conditional?)
            end
            next
          end
        end
        choices = selector_values(name, decl, body)
        if choices.empty?
          visit(body, locals, 0, false, false)
        else
          choices.each do |candidate|
            env = locals.dup
            env[decl.params.first.name] = candidate
            visit(body, env, 0, false, true)
          end
        end
      end
      @state.pending.each do |target, call, path, guarded, origin, site, handler|
        emit(target, call, path, guarded, 0, origin, site, handler, linked)
      end
      # A direct registration can also use an imported factory. Preserve
      # its original path expression and let the adapter handle its mount.
      if @resolver
        expanded_sites = @expanded.keys.map(&.first).to_set
        @index.calls.each do |call|
          next unless call.name.in?("add_api_route", "add_api_websocket_route")
          next if call.branch.inactive? || @inactive.includes?(call.start_byte)
          endpoint = call.argument(1, "endpoint") || next
          next if endpoint.kind != "call" || call.receiver.empty?
          next if expanded_sites.includes?(call.start_byte)
          site = returned_handler(endpoint, call, Env.new).try(&.site) || next
          raise LimitExceeded.new if linked.size >= MAX_ROUTES
          linked << Linked.new(@path, call, call.row, site)
          @inactive << call.start_byte
        end
      end
      return @index.calls if @expanded.empty? && @inactive.empty?
      replaced = @expanded.keys.map(&.[0]).to_set
      @index.calls.reject { |call| replaced.includes?(call.start_byte) || @inactive.includes?(call.start_byte) } + @expanded.values
    rescue LimitExceeded
      linked.clear
      @index.calls
    end

    private class LimitExceeded < Exception
    end

    private def tick
      @state.steps += 1
      raise LimitExceeded.new if @state.steps > MAX_STEPS
    end

    # Prefer the literal arguments of a factory. When callers supply a
    # runtime selector, consider the explicit strings tested by its guards.
    private def selector_values(name, decl, body) : Array(String)
      values = [] of String
      return values unless decl.params.size == 1
      key = decl.params.first.name
      inputs = @index.calls.select { |call| call.callee == name && !call.branch.inactive? }
      return values if inputs.empty?
      inputs.each { |call| call.argument(0, key).try(&.literal).try { |v| values << v } }
      if values.size < inputs.size
        TS.walk(body) do |node|
          next unless TS.python_node_type(node) == "comparison_operator"
          pair = parts(node)
          next unless pair.size == 2 && text(pair.first) == key
          op = TS.field(node, "operators") || next
          next unless text(op).in?("==", "in")
          options = text(op) == "in" ? parts(pair.last) : [pair.last]
          options.each { |item| TreeSitterPythonRouteExtractor.string_literal(item, @source).try { |v| values << v } }
        end
      end
      values.uniq!
      values.size <= 32 ? values : [] of String
    end

    private def visit(block, env : Env, depth : Int32, bind : Bool, guarded : Bool) : Nil
      return if depth > 12
      TS.each_named_arg(block) do |statement|
        tick
        case TS.python_node_type(statement)
        when "expression_statement"
          expr = TS.first_named_arg(statement) || next
          case TS.python_node_type(expr)
          when "assignment"
            assign(expr, env, bind, depth, guarded)
          when "call"
            register(expr, env, depth, bind, guarded)
          when "await"
            inner = TS.first_named_arg(expr) || next
            register(inner, env, depth, bind, guarded) if TS.python_node_type(inner) == "call"
          end
        when "decorated_definition"
          TS.each_named_arg(statement) do |child|
            next unless TS.python_node_type(child) == "decorator"
            call = TS.first_named_arg(child) || next
            next if apply_decorator(statement, call, env, depth, guarded)
            register(call, env, depth, bind, guarded) if TS.python_node_type(call) == "call"
          end
        when "class_definition"
          if name = TS.field(statement, "name")
            attributes = {} of String => String
            @index.assignments.each do |item|
              next unless item.scope == TS.node_start_row(statement)
              if (literal = item.literal) && !item.conditional
                attributes[item.name] = literal
              else
                attributes.delete(item.name)
              end
            end
            decl = @index.class_rows[TS.node_start_row(statement)]?
            if decl
              owner = Definition.new(@path, @source, @index, decl)
              env[text(name)] = ClassName.new(decl.name, attributes, body_model(owner), primary_key(owner))
            end
          end
        when "for_statement"
          expand_loop(statement, env, depth, guarded)
        when "if_statement"
          if @index.main_guard? && TS.field(statement, "condition").try { |cond| text(cond).matches?(/\A__name__\s*==\s*(["'])__main__\1\z/) }
            body = TS.field(statement, "consequence") || next
            visit(body, env.dup, depth + 1, bind, true)
            next
          end
          alternative = selected_body(statement, env)
          visit(alternative, env, depth + 1, bind, guarded) if alternative
        when "return_statement", "raise_statement"
          break
        end
      end
    end

    private def assign(node, env, bind, depth, guarded) : Nil
      left = TS.field(node, "left") || return
      key = text(left)
      right = TS.field(node, "right") || return
      return assign_option(left, right, env) if TS.python_node_type(left) == "subscript"
      if key.starts_with?("self.") && (instance = env["self"]?.as?(Instance))
        right = TS.unwrap_expression(right)
        if TS.python_node_type(right) == "conditional_expression"
          choices = parts(right)
          if choices.size == 3
            enabled = test(choices[1], env)
            if enabled.nil? && text(choices.first) == key && (probe = call_at(choices[1])) &&
               probe.callee == "hasattr" && probe.args.size == 2 && probe.args.first.value == "self" &&
               probe.args.last.literal == key.lchop("self.") && instance.target
              enabled = instance.fields.has_key?(key) || instance.assigned.includes?(key)
            end
            right = enabled ? choices.first : choices.last unless enabled.nil?
          end
        end
        value = evaluate(right, env) || column_key(right, env)
        instance.assigned << key
        instance.dependencies.delete(key)
        instance.bodies.delete(key)
        if model = value.as?(ClassName).try(&.model)
          instance.bodies[key] = model
        elsif (creation = call_at(right)) && (body = generated_body(creation, env))
          instance.bodies[key] = body
        end
        if (factory = call_at(right)) && (dependency = returned_dependency(factory))
          instance.dependencies[key] = dependency
        end
        value ? (instance.fields[key] = value) : instance.fields.delete(key)
        return
      end
      call = call_at(right)
      update_options(call, env) if call
      if call && !bind && (factory = @helpers[call.callee]?) && (app = returned_app(factory, call, left))
        env[app] = Target.new(app, "", false)
        return
      end
      return unless TS.python_node_type(left) == "identifier"
      if call && call.name.in?("FastAPI", "APIRouter")
        prefix = call.keyword("prefix")
        path = prefix ? string_value(prefix, env) : ""
        env[key] = Target.new(key, path, bind && call.name == "APIRouter")
      elsif call && (builder = env[key]?.as?(Instance)) && keeps_builder?(builder, key, call)
        # This copy still owns a statically known application.
        env[key] = builder
      elsif call && call.name == "Table" && (table = table_name(call))
        env[key] = table
      elsif call && (instance = construct(call, env, depth, guarded))
        env[key] = instance
      elsif value = evaluate(right, env)
        env[key] = value
      else
        env.delete(key)
      end
    end

    private def expand_loop(loop_node, env, depth, guarded) : Nil
      target = TS.field(loop_node, "left") || return
      return unless TS.python_node_type(target) == "identifier"
      iterable = TS.field(loop_node, "right") || return
      body = TS.field(loop_node, "body") || return
      # A callable decorator can iterate over the literal selections
      # stored on its own immutable dataclass instance.
      selections = lookup(text(iterable), env).as?(Array(String)) if env.has_key?(SITE) && text(iterable).starts_with?("self.")
      values = selections || iterations(iterable, env) || return
      return if values.size > MAX_RANGE || (selections && selections.empty?)
      if values.empty?
        # A literal route in an empty loop would otherwise survive the
        # ordinary registration pass. A separate non-empty expansion of
        # the same site is still retained.
        TS.walk(body) do |node|
          if TS.python_node_type(node) == "call" && (call = call_at(node))
            @inactive << call.start_byte
          end
        end
        return
      end
      # A jump can skip arbitrary iterations. Do not report the full set.
      jumps = false
      TS.walk(body) { |n| jumps ||= TS.python_node_type(n).in?("break_statement", "continue_statement") }
      return if jumps
      values.each do |value|
        local = env.dup
        local[text(target)] = value
        visit(body, local, depth + 1, true, guarded)
      end
    end

    private def iterations(node, env) : Array(Int32)?
      if TS.python_node_type(node).in?("tuple", "list")
        items = parts(node)
        return if items.size > MAX_RANGE
        return items.map { |item| evaluate(item, env).as?(Int32) || return }
      end
      call = call_at(node) || return
      return unless call.callee == "range" && (1..3).includes?(call.args.size) && call.args.all?(&.keyword.nil?)
      return if env.has_key?("range") || @index.visible_binding("range", call.scope, call.row)
      args = call.args.map { |arg| integer(arg.value, env) || return }
      current = args.size == 1 ? 0_i64 : args[0].to_i64
      stop = args.size == 1 ? args[0] : args[1]
      step = args[2]? || 1
      return if step == 0
      values = [] of Int32
      while step > 0 ? current < stop : current > stop
        return if values.size == MAX_RANGE
        values << current.to_i32
        current += step
      end
      values
    end

    private def integer(text, env) : Int32?
      env[text]?.as?(Int32) || text.to_i?
    end

    private def selected_body(node, env) : Node?
      condition = TS.field(node, "condition") || return
      enabled = test(condition, env)
      return forget_conditional_writes(node, env) if enabled.nil?
      return TS.field(node, "consequence") if enabled
      TS.each_named_arg(node) do |child|
        case TS.python_node_type(child)
        when "elif_clause"
          guard = TS.field(child, "condition") || return
          enabled = test(guard, env)
          return forget_conditional_writes(node, env) if enabled.nil?
          return TS.field(child, "consequence") if enabled
        when "else_clause"
          return TS.field(child, "body")
        end
      end
      nil
    end

    # A runtime branch can invalidate an earlier literal count or prefix.
    # Retaining that literal would manufacture routes after the branch.
    private def forget_conditional_writes(node, env) : Nil
      TS.walk(node) do |child|
        if (call = call_at(child)) && env[call.receiver]?.is_a?(Keywords) && call.name.in?("pop", "update", "clear", "setdefault", "popitem")
          env.delete(call.receiver)
        end
        if TS.python_node_type(child) == "assignment" && (lhs = TS.field(child, "left"))
          key = text(lhs)
          if TS.python_node_type(lhs) == "subscript" && (object = TS.field(lhs, "value")) && env[text(object)]?.is_a?(Keywords)
            env.delete(text(object))
          end
          env.delete(key)
          if key.starts_with?("self.") && (instance = env["self"]?.as?(Instance))
            instance.assigned << key
            instance.fields.delete(key)
            instance.dependencies.delete(key)
            instance.bodies.delete(key)
          end
        end
      end
    end

    private def test(node : Node, env : Env, depth : Int32 = 0) : Bool?
      return if depth > 12
      case TS.python_node_type(node)
      when "identifier"
        case value = env[text(node)]?
        when ClassName then true
        when Flag      then value.enabled?
        when String    then !value.empty?
        end
      when "true"  then true
      when "false" then false
      when "comparison_operator"
        pair = parts(node)
        return unless pair.size == 2
        value = evaluate(pair.first, env, depth + 1) || return
        op = TS.field(node, "operators") || return
        case text(op)
        when "==" then value == (evaluate(pair.last, env, depth + 1) || return)
        when "in"
          return unless TS.python_node_type(pair.last).in?("tuple", "list", "set")
          found = false
          TS.each_named_arg(pair.last) do |item|
            candidate = evaluate(item, env, depth + 1) || return
            found = true if candidate == value
          end
          found
        end
      when "call"
        call = call_at(node) || return
        return unless call.name == "startswith" && call.args.size == 1
        prefix = call.args.first.literal || return
        env[call.receiver]?.as?(String).try(&.starts_with?(prefix))
      end
    end

    private def evaluate(node : Node, env : Env, depth : Int32 = 0) : Value?
      return if depth > 12
      case TS.python_node_type(node)
      when "identifier", "attribute" then lookup(text(node), env)
      when "true"                    then Flag::Enabled
      when "false", "none"           then Flag::Disabled
      when "call"
        call = call_at(node) || return
        case call.name
        when "str"
          return if call.callee != "str" || @index.visible_binding("str", call.scope, call.row)
          evaluate(parts(TS.field(node, "arguments") || return).first? || return, env, depth + 1).as?(String) if call.args.size == 1
        when "lower", "strip"
          object = TS.field(TS.field(node, "function") || return, "object") || return
          value = evaluate(object, env, depth + 1).as?(String) || return
          return value.downcase if call.name == "lower" && call.args.empty?
          value.strip('/') if call.name == "strip" && call.args.size == 1 && call.args.first.literal == "/"
        end
      when "integer", "unary_operator" then text(node).to_i?
      when "string"
        TreeSitterPythonRouteExtractor.string_literal(node, @source) || string_value(text(node), env)
      when "binary_operator"
        op = TS.field(node, "operator") || return
        return unless text(op) == "+"
        left = evaluate(TS.field(node, "left") || return, env, depth + 1).as?(String) || return
        right = evaluate(TS.field(node, "right") || return, env, depth + 1).as?(String) || return
        left + right if left.bytesize + right.bytesize <= MAX_PATH
      when "conditional_expression"
        items = parts(node)
        return unless items.size == 3
        condition = test(items[1], env, depth + 1)
        evaluate(condition ? items.first : items.last, env, depth + 1) unless condition.nil?
      end
    end

    # Only plain fields and bounded decimal padding are folded. Escaped
    # braces represent FastAPI path parameters, not additional Python reads.
    private def string_value(expr : String, env) : String?
      return if expr.bytesize > MAX_PATH
      if value = lookup(expr, env).as?(String)
        return value
      end
      match = expr.match(/\A([fF]?)(["'])([^"'\\\n]*)\2\z/) || return
      body = match[3]
      return body if match[1].empty?
      length = 0
      body.gsub(/\{\{|\}\}|\{(?:self\.)?\w+(?::(?:0[1-9]\d?)?d?)?\}|[{}]/) do |field|
        next "{" if field == "{{"
        next "}" if field == "}}"
        return if field.size < 3
        key, _, format = field[1...-1].partition(':')
        raw = lookup(key, env) || return
        return unless raw.is_a?(Int32) || raw.is_a?(String)
        return if !format.empty? && !raw.is_a?(Int32)
        width = format.rchop('d').to_i? || 0
        rendered = raw.to_s
        if width > 0
          rendered = rendered.starts_with?('-') ? "-" + rendered.lchop('-').rjust(width - 1, '0') : rendered.rjust(width, '0')
        end
        length += rendered.bytesize
        return if length > MAX_PATH
        rendered
      end
    end

    private def register(node, env, depth, bind, guarded) : Nil
      call = call_at(node) || return
      return if call.branch.inactive?
      update_options(call, env)
      return if dispatch(call, env, depth, guarded)
      if fn = @helpers[call.callee]?
        return if depth > 6
        decl = @index.function_rows[TS.node_start_row(fn)]
        binding = @index.visible_binding(call.callee, call.scope, call.row)
        return unless binding.is_a?(Index::Declaration) && binding.row == decl.row
        locals = @globals.dup
        bound = arguments(Definition.new(@path, @source, @index, decl), call, env, nil, 0)
        locals[SITE] = env[SITE] if env.has_key?(SITE)
        has_router = false
        decl.params.each do |param|
          key = param.name.lstrip('*')
          value = bound[key]?
          has_router ||= value.is_a?(Target)
          if value
            locals[key] = value
          else
            locals.delete(key)
          end
        end
        if has_router && (body = TS.field(fn, "body"))
          visit(body, locals, depth + 1, true, guarded || call.branch.conditional?)
        end
        return
      end

      # Also accept the explicit decorator application app.get(path)(fn).
      if (inner = TS.field(node, "function")) && TS.python_node_type(inner) == "call"
        handler = call.args.first? || return
        call = call_at(inner) || return
        return unless call.name.in?("get", "post", "put", "patch", "delete", "head", "options")
        methods = Index::Argument.new(%(methods=["#{call.name.upcase}"]), "methods", "", "list", nil, [call.name.upcase], nil, nil)
        call = call.copy_with(name: "add_api_route", args: [call.args.first? || return, handler, methods])
      end
      owner = lookup(call.receiver, env)
      target = owner.as?(Target) || owner.as?(Instance).try(&.target) || return
      if call.name == "include_router"
        ref = call.argument(0, "router") || return
        child_ref = env[ref.value]?
        if ref.kind == "call" && (ctor = nested_call(call, ref))
          child_ref = construct(ctor, env, depth, guarded)
        end
        child = child_ref.as?(Target) || child_ref.as?(Instance).try(&.target) || return
        prefix = call.keyword("prefix")
        mount = prefix ? (string_value(prefix, env) || return) : ""
        child.parents << {target, mount}
        return
      end
      return unless call.definition_row || call.name.in?("add_api_route", "add_api_websocket_route")
      path = call.argument(0, "path") || return
      return unless bind || path.value.includes?(":0")
      value = string_value(path.value, env) || method_path(path, call, env) || return
      return if value.bytesize > MAX_PATH || !(value.starts_with?('/') || value.empty?)
      registration = bind_arguments(call, env) || return
      site = env[SITE]?.as?(Int32)
      endpoint = call.argument(1, "endpoint")
      handler = endpoint.try { |arg| env[arg.value]?.as?(HandlerRef).try(&.site) || returned_handler(arg, call, env).try(&.site) }
      if handler && (wrapper = target.wrapper) && (model = selected_response_model(call, env))
        handler = handler.copy_with(wrapped_model: {wrapper, model})
      end
      @state.pending << {target, registration, value, guarded || (!site && call.branch.conditional?), @path, site, handler}
    end

    # Preserve the actual verb and handler passed through a helper.
    # Do not turn an unreadable method list into the default GET.
    private def bind_arguments(call, env) : Call?
      args = unpack(call, env).map do |arg|
        if arg.kind == "dictionary_splat" && !call.keyword("methods")
          return
        elsif arg.keyword == "methods"
          verbs = verbs_for(arg, env) || return
          arg.copy_with(strings: verbs)
        elsif ref = env[arg.value]?.as?(HandlerRef)
          arg.copy_with(text: arg.keyword ? "#{arg.keyword}=#{ref.name}" : ref.name, value: ref.name)
        else
          arg
        end
      end
      call.copy_with(args: args)
    end

    private def emit(target : Target, call, path, guarded, depth, origin, site, handler, linked) : Nil
      tick
      return if depth > 12 || path.bytesize > MAX_PATH
      unless target.parents.empty?
        prefix = target.prefix || return
        target.parents.each do |parent, mount|
          emit(parent, call, mount + prefix + path, guarded, depth + 1, origin, site, handler, linked)
        end
        return
      end
      return if target.temporary?
      key = {call.start_byte, target.name, path, call.methods}
      return if !site && @expanded.has_key?(key)
      raise LimitExceeded.new if @expanded.size + linked.size >= MAX_ROUTES
      raw = call.argument(0, "path") || return
      literal = path.inspect
      replacement = raw.copy_with(value: literal, literal: path, text: raw.keyword ? "path=#{literal}" : literal)
      args = call.args.map { |arg| arg == raw ? replacement : arg }
      resolved = call.copy_with(receiver: target.name, args: args, branch: guarded ? Index::Branch::Conditional : Index::Branch::Always)
      if site
        linked << Linked.new(origin, resolved, site, handler)
      else
        @expanded[key] = resolved
      end
    end
  end
end
