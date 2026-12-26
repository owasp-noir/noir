require "./python_source_index"

module Noir
  # A bounded pass for registrations that depend on a numeric loop or
  # a local helper's arguments. Keep router identity per iteration, so
  # paths and prefixes from different iterations cannot cross-multiply.
  class PythonRouteExpansion
    alias TS = TreeSitter
    alias Node = LibTreeSitter::TSNode
    alias Index = PythonSourceIndex
    alias Call = Index::Call
    private record HandlerRef, name : String
    alias Value = String | Int32 | Target | HandlerRef
    alias Env = Hash(String, Value)

    private class Target
      getter name : String
      getter prefix : String?
      getter parents = [] of Tuple(Target, String)
      getter? temporary : Bool

      def initialize(@name, @prefix, @temporary)
      end
    end

    MAX_RANGE  = TreeSitterPythonRouteExtractor::LOOP_ITERATION_LIMIT
    MAX_PATH   =  4096
    MAX_STEPS  = 32768
    MAX_ROUTES =  4096
    @steps = 0
    @globals = Env.new
    @helpers = {} of String => Node
    @pending = [] of Tuple(Target, Call, String, Bool)
    @expanded = {} of Tuple(Int32, String, String, Array(String)) => Call
    @calls : Hash(Tuple(Int32, Int32), Call)
    @inactive = Set(Int32).new

    def self.registrations(source : String, index : Index) : Array(Call)
      return index.calls unless source.includes?(":0") || source.matches?(/\brange\s*\(/) || source.includes?(".add_api_route(") || source.includes?(".add_api_websocket_route(")
      # The expansion and all borrowed syntax nodes stay inside the parse.
      calls = index.calls
      TS.parse_python(source) { |root| calls = new(source, index).expand(root) }
      calls
    end

    def initialize(@source : String, @index : Index)
      @calls = @index.calls.to_h { |call| { {call.start_byte, call.end_byte}, call } }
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
      @calls[{LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i}]?
    end

    def expand(root : Node) : Array(Call)
      TS.each_named_arg(root) do |statement|
        fn = TS.field(statement, "definition") || statement
        next unless TS.node_type(fn) == "function_definition"
        decl = @index.function_rows[TS.node_start_row(fn)]? || next
        @helpers[decl.name] = fn
      end
      visit(root, @globals, 0, false, false)
      @helpers.each do |name, fn|
        decl = @index.function_rows[TS.node_start_row(fn)]
        # Uncalled route helpers must not register on a same-named global.
        next unless decl.body.includes?("FastAPI(") || decl.body.includes?("APIRouter(")
        body = TS.field(fn, "body") || next
        locals = @globals.dup
        decl.params.each { |param| locals.delete(param.name) }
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
      @pending.each { |target, call, path, guarded| emit(target, call, path, guarded, 0) }
      return @index.calls if @expanded.empty? && @inactive.empty?
      replaced = @expanded.keys.map(&.[0]).to_set
      @index.calls.reject { |call| replaced.includes?(call.start_byte) || @inactive.includes?(call.start_byte) } + @expanded.values
    rescue LimitExceeded
      @index.calls
    end

    private class LimitExceeded < Exception
    end

    private def tick
      @steps += 1
      raise LimitExceeded.new if @steps > MAX_STEPS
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
          next unless TS.node_type(node) == "comparison_operator"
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
        case TS.node_type(statement)
        when "expression_statement"
          expr = TS.first_named_arg(statement) || next
          case TS.node_type(expr)
          when "assignment"
            assign(expr, env, bind)
          when "call"
            register(expr, env, depth, bind, guarded)
          end
        when "decorated_definition"
          TS.each_named_arg(statement) do |child|
            next unless TS.node_type(child) == "decorator"
            call = TS.first_named_arg(child) || next
            register(call, env, depth, bind, guarded) if TS.node_type(call) == "call"
          end
        when "for_statement"
          expand_loop(statement, env, depth, guarded)
        when "if_statement"
          alternative = selected_body(statement, env)
          visit(alternative, env, depth + 1, bind, guarded) if alternative
        when "return_statement", "raise_statement"
          break
        end
      end
    end

    private def assign(node, env, bind) : Nil
      left = TS.field(node, "left") || return
      return unless TS.node_type(left) == "identifier"
      key = text(left)
      right = TS.field(node, "right") || return
      if (call = call_at(right)) && call.name.in?("FastAPI", "APIRouter")
        prefix = call.keyword("prefix")
        path = prefix ? string_value(prefix, env) : ""
        env[key] = Target.new(key, path, bind && call.name == "APIRouter")
      elsif value = evaluate(right, env)
        env[key] = value
      else
        env.delete(key)
      end
    end

    private def expand_loop(loop_node, env, depth, guarded) : Nil
      target = TS.field(loop_node, "left") || return
      return unless TS.node_type(target) == "identifier"
      iterable = TS.field(loop_node, "right") || return
      body = TS.field(loop_node, "body") || return
      values = iterations(iterable, env) || return
      if values.empty?
        # A literal route in an empty loop would otherwise survive the
        # ordinary registration pass. A separate non-empty expansion of
        # the same site is still retained.
        TS.walk(body) do |node|
          if TS.node_type(node) == "call" && (call = call_at(node))
            @inactive << call.start_byte
          end
        end
        return
      end
      # A jump can skip arbitrary iterations. Do not report the full set.
      jumps = false
      TS.walk(body) { |n| jumps ||= TS.node_type(n).in?("break_statement", "continue_statement") }
      return if jumps
      values.each do |value|
        local = env.dup
        local[text(target)] = value
        visit(body, local, depth + 1, true, guarded)
      end
    end

    private def iterations(node, env) : Array(Int32)?
      if TS.node_type(node).in?("tuple", "list")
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
        case TS.node_type(child)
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
        if TS.node_type(child) == "assignment" && (lhs = TS.field(child, "left"))
          env.delete(text(lhs))
        end
      end
    end

    private def test(node : Node, env : Env, depth : Int32 = 0) : Bool?
      return if depth > 12
      case TS.node_type(node)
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
          return unless TS.node_type(pair.last).in?("tuple", "list", "set")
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
      case TS.node_type(node)
      when "identifier"                then env[text(node)]?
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
      if value = env[expr]?.as?(String)
        return value
      end
      match = expr.match(/\A([fF]?)(["'])([^"'\\\n]*)\2\z/) || return
      body = match[3]
      return body if match[1].empty?
      length = 0
      body.gsub(/\{\{|\}\}|\{\w+(?::(?:0[1-9]\d?)?d?)?\}|[{}]/) do |field|
        next "{" if field == "{{"
        next "}" if field == "}}"
        return if field.size < 3
        key, _, format = field[1...-1].partition(':')
        raw = env[key]? || return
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
      if fn = @helpers[call.callee]?
        return if depth > 6
        decl = @index.function_rows[TS.node_start_row(fn)]
        binding = @index.visible_binding(call.callee, call.scope, call.row)
        return unless binding.is_a?(Index::Declaration) && binding.row == decl.row
        locals = @globals.dup
        has_router = false
        decl.params.each_with_index do |param, i|
          arg = call.argument(i, param.name)
          expr = arg.try(&.value) || param.default
          value = env[expr]? || string_value(expr, env) || integer(expr, env)
          value ||= HandlerRef.new(expr) if @helpers.has_key?(expr)
          has_router ||= value.is_a?(Target)
          if value
            locals[param.name] = value
          else
            locals.delete(param.name)
          end
        end
        if has_router && (body = TS.field(fn, "body"))
          visit(body, locals, depth + 1, true, guarded || call.branch.conditional?)
        end
        return
      end

      # Also accept the explicit decorator application app.get(path)(fn).
      if (inner = TS.field(node, "function")) && TS.node_type(inner) == "call"
        handler = call.args.first? || return
        call = call_at(inner) || return
        return unless call.name.in?("get", "post", "put", "patch", "delete", "head", "options")
        methods = Index::Argument.new(%(methods=["#{call.name.upcase}"]), "methods", "", "list", nil, [call.name.upcase], nil, nil)
        call = call.copy_with(name: "add_api_route", args: [call.args.first? || return, handler, methods])
      end
      target = env[call.receiver]?.as?(Target) || return
      if call.name == "include_router"
        ref = call.argument(0, "router") || return
        child = env[ref.value]?.as?(Target) || return
        prefix = call.keyword("prefix")
        mount = prefix ? (string_value(prefix, env) || return) : ""
        child.parents << {target, mount}
        return
      end
      return unless call.definition_row || call.name.in?("add_api_route", "add_api_websocket_route")
      path = call.argument(0, "path") || return
      return unless bind || path.value.includes?(":0")
      value = string_value(path.value, env) || return
      return if value.bytesize > MAX_PATH || !value.starts_with?('/')
      registration = bind_arguments(call, env) || return
      @pending << {target, registration, value, guarded || call.branch.conditional?}
    end

    # Preserve the actual verb and handler passed through a helper.
    # Do not turn an unreadable method list into the default GET.
    private def bind_arguments(call, env) : Call?
      args = call.args.map do |arg|
        if arg.keyword == "methods" && (elements = arg.elements)
          verbs = elements.map { |item| string_value(item, env) || return }
          arg.copy_with(strings: verbs)
        elsif arg.keyword == "methods" && !arg.strings && !arg.literal
          return
        elsif ref = env[arg.value]?.as?(HandlerRef)
          arg.copy_with(text: arg.keyword ? "#{arg.keyword}=#{ref.name}" : ref.name, value: ref.name)
        else
          arg
        end
      end
      call.copy_with(args: args)
    end

    private def emit(target : Target, call, path, guarded, depth) : Nil
      tick
      return if depth > 12 || path.bytesize > MAX_PATH
      unless target.parents.empty?
        prefix = target.prefix || return
        target.parents.each do |parent, mount|
          emit(parent, call, mount + prefix + path, guarded, depth + 1)
        end
        return
      end
      return if target.temporary?
      key = {call.start_byte, target.name, path, call.methods}
      return if @expanded.has_key?(key)
      raise LimitExceeded.new if @expanded.size >= MAX_ROUTES
      raw = call.argument(0, "path") || return
      literal = path.inspect
      replacement = raw.copy_with(value: literal, literal: path, text: raw.keyword ? "path=#{literal}" : literal)
      args = call.args.map { |arg| arg == raw ? replacement : arg }
      @expanded[key] = call.copy_with(receiver: target.name, args: args, branch: guarded ? Index::Branch::Conditional : Index::Branch::Always)
    end
  end
end
