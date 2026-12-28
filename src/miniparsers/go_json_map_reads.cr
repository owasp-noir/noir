require "./go_binding"

module Noir::GoRequestParamExtractor
  # Track a decoded object separately from a batch of objects. Only a read
  # on a root object supplies a field name. Keep the opaque binding as well
  # since additional keys may be computed at runtime.
  private class JSONMapReads
    alias TS = Noir::TreeSitter
    alias Env = Hash(String, Symbol)
    getter names = Set(String).new
    @result = :unknown
    @reachable = Set(Void*).new

    def initialize(@resolver : Resolver, @file : String, @method : String, @ctx : Context, @depth = 0)
    end

    # Share the request walk's branch decisions for calls, assignments
    # and indexes. Node identities belong to this parse only.
    def mark_reachable(node)
      @reachable << node.id
    end

    def analyze(body, source, env : Env) : Symbol
      visit(body, source, env)
      @result
    end

    private def visit(node, source, env) : Symbol
      return :unknown unless @reachable.includes?(node.id)
      case TS.go_node_type(node)
      when "identifier"
        return env.fetch(TS.node_text(node, source), :unknown)
      when "assignment_statement", "short_var_declaration", "var_spec"
        assign(node, source, env)
      when "return_statement"
        if exprs = TS.first_named_arg(node)
          first = true
          TS.each_named_arg(exprs) do |expr|
            value = visit(expr, source, env)
            @result = value if first && value.in?(:json, :batch)
            first = false
          end
        end
      when "range_clause"
        right = TS.field(node, "right") || return :unknown
        value = visit(right, source, env)
        names = GoBinding.node_field(node, "left", source).split(',')
        names.each_with_index do |name, i|
          env[name.strip] = i == 1 && value == :batch ? :json : :unknown
        end
      when "if_statement", "expression_switch_statement"
        # An initializer can decode into an existing variable. Only its
        # short declaration is local to the condition and its branches.
        init = TS.field(node, "initializer")
        scoped = env
        if init && TS.node_type?(init, "short_var_declaration")
          scoped = assign(init, source, env, new_scope: true)
        elsif init
          visit(init, source, env)
        end
        TS.each_named_arg(node) do |child|
          visit(child, source, scoped) unless init && child.id == init.id
        end
      when "type_switch_statement"
        scoped = env.dup
        name = GoBinding.node_field(node, "alias", source)
        scoped[name] = env.fetch(GoBinding.node_field(node, "value", source), :unknown)
        TS.each_named_arg(node) { |child| visit(child, source, scoped) }
      when "type_assertion_expression", "parenthesized_expression", "literal_element"
        if inner = TS.first_named_arg(node)
          return visit(inner, source, env)
        end
      when "index_expression"
        return visit_index(node, source, env)
      when "call_expression"
        return visit_call(node, source, env)
      when "literal_value", "composite_literal"
        batch = false
        TS.each_named_arg(node) do |child|
          batch = true if visit(child, source, env).in?(:json, :batch)
        end
        return :batch if batch
      when "func_literal"
        # A callback can read captured maps but its parameters shadow them.
        scoped = env.dup
        if params = TS.field(node, "parameters")
          TS.each_named_arg(params) do |param|
            TS.each_named_arg(param) { |id| scoped.delete(TS.node_text(id, source)) if TS.go_node_type(id) == "identifier" }
          end
        end
        outer = @result
        TS.field(node, "body").try { |body| visit(body, source, scoped) }
        @result = outer
      when "block", "for_statement", "expression_case", "default_case", "type_case"
        scoped = env.dup
        TS.each_named_arg(node) { |child| visit(child, source, scoped) }
      else
        TS.each_named_arg(node) { |child| visit(child, source, env) }
      end
      :unknown
    end

    # Evaluate both sides before updating any identifier. Go assignments
    # pair values by position, including blank identifiers and map writes.
    private def assign(node, source, env, new_scope = false) : Env
      declaration = TS.go_node_type(node) == "var_spec"
      left = declaration ? node : (TS.field(node, "left") || return env)
      names = [] of String?
      TS.each_named_arg(left) do |target|
        if TS.go_node_type(target) == "identifier"
          names << TS.node_text(target, source)
        elsif !declaration
          names << nil
          target = TS.unwrap_expression(target)
          if TS.go_node_type(target) == "index_expression"
            visit_index(target, source, env, write: GoBinding.node_field(node, "operator", source) == "=")
          else
            visit(target, source, env)
          end
        end
      end
      values = [] of Symbol
      if right = TS.field(node, declaration ? "value" : "right")
        TS.each_named_arg(right) { |expr| values << visit(expr, source, env) }
      end
      bindings = new_scope ? env.dup : env
      names.each_with_index do |name, i|
        bindings[name] = values[i]? || :unknown if name && name != "_"
      end
      bindings
    end

    private def visit_index(node, source, env, write = false) : Symbol
      operand = TS.field(node, "operand") || return :unknown
      index = TS.field(node, "index") || return :unknown
      value = visit(operand, source, env)
      visit(index, source, env)
      return :unknown if write
      return :json if value == :batch
      if value == :json && (key = GoRequestParamExtractor.request_key(index, source, @ctx))
        @names << key
      end
      :unknown
    end

    private def visit_call(node, source, env) : Symbol
      list = TS.field(node, "arguments") || return :unknown
      function = TS.field(node, "function") || return :unknown
      visit(function, source, env)
      name = TS.node_text(function, source)
      args = [] of LibTreeSitter::TSNode
      values = [] of Symbol
      TS.each_named_arg(list) do |arg|
        args << arg
        values << visit(arg, source, env)
      end
      if name.ends_with?(".Decode") || name.ends_with?(".Unmarshal")
        requests = env.select { |_, value| value == :request }.keys.to_set
        target = GoRequestParamExtractor.binding_target(node, source, @ctx.copy_with(requests: requests))
        if target.is_a?(Tuple) && target[0] == "json"
          dest = GoBinding.destination(target[1], node, source, @file, @ctx.destinations)
          key = target[1].lchop('&').strip
          batch = dest.try(&.type.starts_with?("[]")) ||
                  GoBinding.local(key, node, source).try(&.expression(source).matches?(/\Amake\s*\(\s*\[\]/))
          env[key] = batch ? :batch : :json
        end
        return :unknown
      end
      return :batch if name == "append" && values.any?(&.in?(:json, :batch))
      return :unknown if @depth >= MAX_HELPER_DEPTH || !values.any?(&.in?(:json, :batch, :request))
      fn = if name.matches?(GoBinding::IDENT)
             @resolver.bodies.functions_for(File.dirname(@file))[name]?
           else
             @resolver.method_value(name, node, source, @file, GoBinding::Arguments.new)
           end
      return :unknown unless fn
      return :unknown if name.matches?(GoBinding::IDENT) && GoBinding.local(name, node, source)
      signature = fn.source.match(HELPER_PARAMS) || return :unknown
      return :unknown unless values.any?(&.in?(:json, :batch)) || fn.source.lines.first.includes?("map[")
      bound = Env.new
      literals = Hash(String, String).new
      signature[1].split(',').each_with_index do |param, i|
        key = param.strip.split(/\s+/).first
        bound[key] = values[i]? || :unknown
        if (arg = args[i]?) && (value = GoRequestParamExtractor.request_key(arg, source, @ctx))
          literals[key] = value
        end
      end
      requests = bound.select { |_, value| value == :request }.keys.to_set
      bindings = @resolver.constants(File.dirname(fn.file_path)).merge(literals)
      ctx = Context.new(@resolver, fn.file_path, fn.source.lines, bindings, requests, route_path: @ctx.route_path, parameter_bindings: literals)
      child = JSONMapReads.new(@resolver, fn.file_path, @method, ctx, @depth + 1)
      result = :unknown
      @resolver.with_binding_tree(fn.source, fn.file_path) do |root, text|
        decl = TS.go_node_type(root) == "source_file" ? TS.first_named_child(root) : root
        if decl && TS.go_node_type(decl) == "package_clause"
          TS.each_named_arg(root) { |n| decl = n if TS.field(n, "body") }
        end
        if decl && (body = TS.field(decl, "body"))
          GoRequestParamExtractor.reachable_nodes(body, text, @method, requests, ctx.route_path) { |part| child.mark_reachable(part) }
          result = child.analyze(body, text, bound)
        end
      end
      @names.concat(child.names)
      result
    end
  end
end
