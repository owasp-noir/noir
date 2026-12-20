# Part of Noir::TreeSitterKotlinRouteExtractor: Spring's `RouterFunctions.route()`
# builder chains, evaluated from the root outward. A `path`/`nest` lambda
# parameter is a builder carrying that prefix; a `val`, property or function
# yielding a builder emits under every prefix it is mounted at. An unknown
# receiver, path or predicate emits nothing. `router { }` stays with webflux.cr.
module Noir
  module TreeSitterKotlinRouteExtractor
    BUILDER_VERBS       = %w[GET POST PUT DELETE PATCH HEAD OPTIONS]
    PATHLESS_PREDICATES = %w[accept contentType headers queryParam param all]

    # Where a builder's routes go and the prefix they take (nil: unknown).
    private class BuilderSink
      getter routes : Array(Route)
      getter prefix : String?
      property? returned = false

      def initialize(@routes, @prefix)
      end
    end

    # A builder's own routes and where it is mounted; `state` 2: evaluated.
    private class BuilderVal
      getter buffer = [] of Route
      getter mounts = [] of BuilderSink
      getter sink : BuilderSink
      property state = 0
      property? builder = false

      def initialize
        @sink = BuilderSink.new(@buffer, "")
      end
    end

    private alias BuilderBinding = (BuilderSink | BuilderVal)?

    private class BuilderScope
      def initialize(@parent : BuilderScope? = nil)
        @names = {} of String => BuilderBinding
      end

      def bind(name : String, value : BuilderBinding)
        @names[name] = value
      end

      def lookup(name : String) : BuilderBinding
        @names.has_key?(name) ? @names[name] : @parent.try(&.lookup(name))
      end

      def bound?(name : String) : Bool
        @names.has_key?(name) || !!@parent.try(&.bound?(name))
      end
    end

    # `named`: class- and file-level declarations; `refs`: uses of each name.
    private record BuilderEnv, source : String, constants : Hash(String, String),
      local_constants : Hash(String, String), handler_types : Hash(String, String), imported : Array(String),
      named = {} of String => Array(LibTreeSitter::TSNode), refs = Hash(String, Int32).new(0),
      decls = {} of UInt32 => BuilderVal, vals = [] of BuilderVal

    private def collect_route_builder_routes(root : LibTreeSitter::TSNode, source : String,
                                             string_constants : Hash(String, String),
                                             file_constants : Hash(String, String), routes : Array(Route),
                                             referenced_elsewhere : Proc(String, Bool)? = nil)
      return unless source.includes?("RouterFunctions")
      code = Noir::KotlinSourceMask.visible(source)
      return unless code.includes?("RouterFunctions")
      imported = code.scan(/^\s*import\s+[\w.]*\bRouterFunctions\.(route|nest|\*)\s*$/m).map(&.[1])
      imported = %w[route nest] if imported.includes?("*")
      env = BuilderEnv.new(source, string_constants, file_constants, functional_handler_types(source), imported)
      index_builder_decls(root, env, false)
      root_sink = BuilderSink.new(routes, "")
      walk_route_builders(root, env, BuilderScope.new, root_sink, 0)
      # A declaration serves at the root when it is a bean, or when its name
      # is used nowhere in this file nor in any other source file (which may
      # mount it under a prefix); otherwise only where mounted here.
      env.named.each do |name, decls|
        decls.each do |decl|
          next unless val = env.decls[LibTreeSitter.ts_node_start_byte(decl)]?
          bean = Noir::TreeSitter.node_text(decl, source).split(/\b(?:fun|va[lr])\b/, 2)[0].matches?(/@(?:[\w.]+\.)?Bean\b/)
          next unless bean || env.refs[name] <= 0
          next if val.buffer.empty? && env.vals.none?(&.mounts.any?(&.routes.same?(val.buffer)))
          val.mounts << root_sink if bean || !referenced_elsewhere.try(&.call(name))
        end
      end
      done = Set(BuilderVal).new
      env.vals.each { |val| flush_builder_val(val, env.vals, done) }
    end

    private def index_builder_decls(node : LibTreeSitter::TSNode, env : BuilderEnv, local : Bool) : Nil
      type = Noir::TreeSitter.node_type(node)
      env.refs[Noir::TreeSitter.node_text(node, env.source)] += 1 if type == "simple_identifier"
      if !local && (name = builder_decl_name(node, env.source))
        (env.named[name] ||= [] of LibTreeSitter::TSNode) << node
        env.vals << (env.decls[LibTreeSitter.ts_node_start_byte(node)] = BuilderVal.new)
        env.refs[name] -= 1
      end
      local ||= type.in?("function_declaration", "property_declaration", "lambda_literal", "anonymous_function", "anonymous_initializer")
      Noir::TreeSitter.each_named_child(node) { |child| index_builder_decls(child, env, local) }
    end

    private def builder_decl_name(node : LibTreeSitter::TSNode, source : String) : String?
      case Noir::TreeSitter.node_type(node)
      when "function_declaration"
        Noir::TreeSitter.each_named_child(node) { |child| return Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type(child) == "simple_identifier" }
      when "property_declaration"
        Noir::TreeSitter.each_named_child(node) { |child| return Noir::TreeSitter.first_named_child(child).try { |id| Noir::TreeSitter.node_text(id, source) } if Noir::TreeSitter.node_type(child) == "variable_declaration" }
      end
    end

    private def builder_decl_value(decl : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      value = nil
      Noir::TreeSitter.each_named_child(decl) do |child|
        value = child unless Noir::TreeSitter.node_type(child).in?("variable_declaration", "binding_pattern_kind", "modifiers")
      end
      value
    end

    # Evaluates a declaration once; its and its classes' parameters shadow constants.
    private def named_builder(decl : LibTreeSitter::TSNode, env : BuilderEnv, depth : Int32) : BuilderVal
      val = env.decls[LibTreeSitter.ts_node_start_byte(decl)]
      return val unless val.state == 0
      val.state = 1
      scope = BuilderScope.new
      node = decl.as(LibTreeSitter::TSNode?)
      while node
        bind_declared(node, %w[function_value_parameters primary_constructor], scope, env.source, nil)
        node = Noir::TreeSitter.parent(node)
      end
      if Noir::TreeSitter.node_type(decl) == "function_declaration"
        Noir::TreeSitter.each_named_child(decl) do |child|
          next unless Noir::TreeSitter.node_type(child) == "function_body"
          body = Noir::TreeSitter.first_named_child(child)
          next if body && Noir::TreeSitter.node_type(body) != "statements" && (val.builder = !!eval_route_builder(body, env, scope, val.sink, true, depth))
          walk_route_builders(child, env, scope, val.sink, depth + 1)
        end
      else
        val.builder = !!builder_decl_value(decl).try { |value| eval_route_builder(value, env, scope, val.sink, true, depth) }
        Noir::TreeSitter.each_named_child(decl) { |child| walk_route_builders(child, env, scope, val.sink, depth + 1) } unless val.builder?
      end
      val.builder = true if val.sink.returned?
      val.state = 2
      val
    end

    # The sole builder declaration `name` of `kind`, mounted into `sink` when used.
    private def named_builder_ref(name : String, kind : String, env : BuilderEnv, sink : BuilderSink,
                                  mount : Bool, depth : Int32) : BuilderSink?
      decls = env.named[name]?
      return unless decls && decls.size == 1 && Noir::TreeSitter.node_type(decls[0]) == kind
      val = named_builder(decls[0], env, depth + 1)
      return unless val.builder? && val.state == 2
      val.mounts << sink if mount
      mount ? sink : BuilderSink.new([] of Route, sink.prefix)
    end

    private def walk_route_builders(node : LibTreeSitter::TSNode, env : BuilderEnv, scope : BuilderScope,
                                    sink : BuilderSink, depth : Int32) : Nil
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      case type = Noir::TreeSitter.node_type(node)
      when "function_declaration", "property_declaration"
        # A local function is not followed; a local val is a statement.
        return named_builder(node, env, depth) if env.decls.has_key?(LibTreeSitter.ts_node_start_byte(node))
        return if type == "function_declaration"
      when "statements"
        return builder_statements(node, env, BuilderScope.new(scope), sink, depth)
      when "jump_expression"
        value = Noir::TreeSitter.first_named_child(node)
        return sink.returned = true if value && eval_route_builder(value, env, scope, sink, true, depth)
      when "lambda_literal", "for_statement"
        # Their parameters, or a lambda's implicit `it`, shadow outer builders and constants.
        scope = BuilderScope.new(scope)
        bind_declared(node, %w[lambda_parameters variable_declaration multi_variable_declaration], scope, env.source, nil)
        scope.bind("it", nil) if type == "lambda_literal" && implicit_it_lambda?(node)
      when "call_expression"
        call = lambda_dsl_call(node, env.source)
        return if call && call.receiver.nil? && call.lambda && call.name.in?("router", "coRouter")
        return if eval_route_builder(node, env, scope, sink, false, depth)
      end
      Noir::TreeSitter.each_named_child(node) { |child| walk_route_builders(child, env, scope, sink, depth + 1) }
    end

    # `val b = <builder>` builds into its own buffer; other locals shadow names.
    private def builder_statements(node : LibTreeSitter::TSNode, env : BuilderEnv, scope : BuilderScope,
                                   sink : BuilderSink, depth : Int32) : Nil
      Noir::TreeSitter.each_named_child(node) do |statement|
        name = builder_decl_name(statement, env.source) if Noir::TreeSitter.node_type(statement) == "property_declaration"
        val = BuilderVal.new
        if name && (value = builder_decl_value(statement)) && eval_route_builder(value, env, scope, val.sink, true, depth)
          env.vals << val
          next scope.bind(name, val)
        end
        walk_route_builders(statement, env, scope, sink, depth + 1)
        scope.bind(name, nil) if name
      end
    end

    # Emits a val under each mount, after the vals mounted into it; unmounted: nothing.
    private def flush_builder_val(val : BuilderVal, vals : Array(BuilderVal), done : Set(BuilderVal)) : Nil
      return unless done.add?(val)
      vals.each { |other| flush_builder_val(other, vals, done) if other.mounts.any?(&.routes.same?(val.buffer)) }
      val.mounts.uniq { |mount| {mount.routes.object_id, mount.prefix} }.each do |mount|
        next if mount.routes.same?(val.buffer)
        next unless prefix = mount.prefix
        val.buffer.each do |route|
          mount.routes << Route.new(route.verb, Noir::URLPath.join_absorbing(prefix, route.path), route.class_name,
            route.method_name, route.line, route.handler_reference, route.inline_callees)
        end
      end
    end

    # The sink `node` builds into; nil (before emitting anything) for no builder.
    private def eval_route_builder(node : LibTreeSitter::TSNode, env : BuilderEnv, scope : BuilderScope,
                                   sink : BuilderSink, mount : Bool, depth : Int32) : BuilderSink?
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      node = Noir::TreeSitter.unwrap_expression(node)
      case Noir::TreeSitter.node_type(node)
      when "simple_identifier"
        name = Noir::TreeSitter.node_text(node, env.source)
        return named_builder_ref(name, "property_declaration", env, sink, mount, depth) unless scope.bound?(name)
        case binding = scope.lookup(name)
        when BuilderSink then binding
        when BuilderVal
          binding.mounts << sink if mount
          binding.sink
        end
      when "call_expression"
        call = lambda_dsl_call(node, env.source)
        return unless call
        if builder_root_call?(call, env)
          return sink if call.name == "route" && call.args.empty? && call.lambda.nil?
          return unless call.args.size == 2 && call.lambda.nil?
          call.name == "route" ? emit_builder_predicate_route(call, node, env, scope, sink) : nest_route_builder(call.args[0], call.args[1], env, scope, sink, depth)
          return sink
        end
        # A call of this file's builder function, unless a local shadows it.
        return (call.lambda || scope.bound?(call.name) ? nil : named_builder_ref(call.name, "function_declaration", env, sink, mount, depth)) unless receiver = call.receiver
        builder = eval_route_builder(receiver, env, scope, sink, mount, depth + 1)
        return unless builder
        # `and*` returns a new router: a val receiver stays as it was.
        builder = mount ? sink : BuilderSink.new([] of Route, sink.prefix) if call.name.in?("and", "andOther", "andRoute", "andNest") && !builder.same?(sink)
        case call.name
        when .in?(BUILDER_VERBS)
          emit_builder_verb(call, node, env, scope, builder)
        when "route", "andRoute"
          emit_builder_predicate_route(call, node, env, scope, builder)
        when "path"
          if (lambda = lambda_dsl_handler_lambda(call)) && (arg = call.args.first?)
            prefix = builder.prefix.try { |outer| builder_string(arg, env, scope).try { |path| Noir::URLPath.join_absorbing(outer, path) } }
            builder_lambda(lambda, env, scope, BuilderSink.new(builder.routes, prefix), depth)
          end
        when "nest", "andNest"
          target = lambda_dsl_handler_lambda(call) || call.args[1]?
          nest_route_builder(call.args[0], target, env, scope, builder, depth) if target && call.args.first?
        when "add", "and", "andOther"
          call.args.first?.try { |arg| eval_route_builder(arg, env, scope, builder, true, depth + 1) }
        end
        builder
      end
    end

    private def builder_root_call?(call : LambdaDslCall, env : BuilderEnv) : Bool
      return false unless call.name.in?("route", "nest")
      if receiver = call.receiver
        text = Noir::TreeSitter.node_text(receiver, env.source)
        text == "RouterFunctions" || text.ends_with?(".RouterFunctions")
      else
        env.imported.includes?(call.name)
      end
    end

    # `nest(predicate, lambda | router)` under the predicate path (unknown: nil).
    private def nest_route_builder(predicate : LibTreeSitter::TSNode, target : LibTreeSitter::TSNode, env : BuilderEnv,
                                   scope : BuilderScope, builder : BuilderSink, depth : Int32) : Nil
      info = builder_predicate(predicate, env, scope)
      outer = builder.prefix
      prefix = Noir::URLPath.join_absorbing(outer, info[0]) if outer && info && info[1].nil?
      inner = BuilderSink.new(builder.routes, prefix)
      return builder_lambda(target, env, scope, inner, depth) if Noir::TreeSitter.node_type(target) == "lambda_literal"
      eval_route_builder(target, env, scope, inner, true, depth + 1)
    end

    private def builder_lambda(lambda : LibTreeSitter::TSNode, env : BuilderEnv, scope : BuilderScope,
                               sink : BuilderSink, depth : Int32) : Nil
      inner = BuilderScope.new(scope)
      bind_declared(lambda, %w[lambda_parameters], inner, env.source, sink)
      inner.bind("it", sink) if implicit_it_lambda?(lambda)
      Noir::TreeSitter.each_named_child(lambda) do |child|
        builder_statements(child, env, BuilderScope.new(inner), sink, depth + 1) if Noir::TreeSitter.node_type(child) == "statements"
      end
    end

    # A lambda without declared parameters, whose one argument is `it`.
    private def implicit_it_lambda?(lambda : LibTreeSitter::TSNode) : Bool
      Noir::TreeSitter.each_named_child(lambda) { |child| return false if Noir::TreeSitter.node_type(child) == "lambda_parameters" }
      true
    end

    # Binds each name declared under `node`'s children of `types`.
    private def bind_declared(node : LibTreeSitter::TSNode, types : Array(String), scope : BuilderScope,
                              source : String, value : BuilderBinding) : Nil
      Noir::TreeSitter.each_named_child(node) do |child|
        next unless Noir::TreeSitter.node_type(child).in?(types)
        Noir::TreeSitter.walk(child) do |part|
          scope.bind(Noir::TreeSitter.node_text(part, source), value) if Noir::TreeSitter.node_type(part) == "simple_identifier"
        end
      end
    end

    # `.GET("/x", h::x)`, `.GET("/x", accept(JSON), h::x)`, `.GET(path("/x"), h::x)`
    # or a path-less `.GET(h::x)`, kept only under a known non-empty prefix.
    private def emit_builder_verb(call : LambdaDslCall, node : LibTreeSitter::TSNode, env : BuilderEnv,
                                  scope : BuilderScope, builder : BuilderSink) : Nil
      return unless prefix = builder.prefix
      path =
        if first = call.args.first?
          case Noir::TreeSitter.node_type(first)
          when "callable_reference", "lambda_literal", "anonymous_function"
            ""
          when "call_expression"
            builder_predicate(first, env, scope).try { |info| info[0] unless info[1] }
          else
            builder_string(first, env, scope) ||
              ("" if call.args.size == 1 && call.lambda.nil? && Noir::TreeSitter.node_type(first).in?("simple_identifier", "navigation_expression"))
          end
        else
          ""
        end
      return if path.nil? || (path.empty? && prefix.empty?)
      builder.routes << builder_route(call.name, Noir::URLPath.join_absorbing(prefix, path), call, node, env)
    end

    # `route(RequestPredicates.GET("/x"), h::x)` / `.andRoute(...)`.
    private def emit_builder_predicate_route(call : LambdaDslCall, node : LibTreeSitter::TSNode, env : BuilderEnv,
                                             scope : BuilderScope, builder : BuilderSink) : Nil
      return unless (prefix = builder.prefix) && call.args.size >= 2
      info = builder_predicate(call.args[0], env, scope)
      return unless info && (verb = info[1])
      return if info[0].empty? && prefix.empty?
      builder.routes << builder_route(verb, Noir::URLPath.join_absorbing(prefix, info[0]), call, node, env)
    end

    # A predicate's `{path, verb}`; nil when unreadable (`method(..)`, two paths).
    private def builder_predicate(node : LibTreeSitter::TSNode, env : BuilderEnv, scope : BuilderScope) : Tuple(String, String?)?
      node = Noir::TreeSitter.unwrap_expression(node)
      return unless Noir::TreeSitter.node_type(node) == "call_expression"
      call = lambda_dsl_call(node, env.source)
      return unless call && call.lambda.nil?
      receiver = call.receiver
      if receiver.nil? || Noir::TreeSitter.node_text(receiver, env.source).matches?(/(?:^|\.)RequestPredicates$/)
        if call.name == "path" || call.name.in?(BUILDER_VERBS)
          path = builder_string(call.args[0], env, scope) if call.args.size == 1
          return path ? {path, call.name == "path" ? nil : call.name} : nil
        end
        return call.name.in?(PATHLESS_PREDICATES) ? {"", nil.as(String?)} : nil
      end
      left = builder_predicate(receiver, env, scope)
      return unless left
      case call.name
      when "and"
        right = call.args.first?.try { |arg| builder_predicate(arg, env, scope) }
        return unless right
        return if (!left[0].empty? && !right[0].empty?) || (left[1] && right[1])
        {left[0].empty? ? right[0] : left[0], left[1] || right[1]}
      when "or", "negate"
        right = call.name == "negate" ? left : call.args.first?.try { |arg| builder_predicate(arg, env, scope) }
        {"", nil.as(String?)} if right && left[0].empty? && right[0].empty? && !left[1] && !right[1]
      end
    end

    # A literal or known constant; nil if a part is unknown or a shadowing local.
    private def builder_string(node : LibTreeSitter::TSNode, env : BuilderEnv, scope : BuilderScope) : String?
      known = true
      Noir::TreeSitter.walk(node) do |part|
        type = Noir::TreeSitter.node_type(part)
        next unless type.in?("interpolated_identifier", "interpolated_expression", "simple_identifier")
        name = Noir::TreeSitter.node_text(part, env.source).strip
        known &&= !scope.bound?(name)
        known &&= env.local_constants.has_key?(name) || env.constants.has_key?(name) unless type == "simple_identifier"
      end
      resolve_string_value(node, env.source, env.constants, env.local_constants) if known
    end

    # As in the DSL: `h::name` names the handler, a lambda gives inline callees.
    private def builder_route(verb : String, path : String, call : LambdaDslCall, node : LibTreeSitter::TSNode, env : BuilderEnv) : Route
      line = Noir::TreeSitter.call_name_row(node)
      if reference = call.args.find { |arg| Noir::TreeSitter.node_type(arg) == "callable_reference" }
        receiver = nil
        method = ""
        Noir::TreeSitter.each_named_child(reference) do |part|
          case Noir::TreeSitter.node_type(part)
          when "type_identifier"   then receiver = Noir::TreeSitter.node_text(part, env.source)
          when "simple_identifier" then method = Noir::TreeSitter.node_text(part, env.source)
          end
        end
        return Route.new(verb, path, env.handler_types[receiver]? || "", method, line, "#{receiver}::#{method}") if receiver
      end
      callees = [] of NamedTuple(name: String, line: Int32)
      lambda_dsl_handler_lambda(call).try do |lambda|
        Noir::TreeSitter.walk(lambda) do |part|
          next unless Noir::TreeSitter.node_type(part) == "call_expression" && (inner = lambda_dsl_call(part, env.source))
          owner = inner.receiver.try { |rec| Noir::TreeSitter.node_text(rec, env.source) if Noir::TreeSitter.node_type(rec) == "simple_identifier" }
          callees << {name: owner ? "#{owner}.#{inner.name}" : inner.name, line: Noir::TreeSitter.call_name_row(part) + 1}
        end
      end
      Route.new(verb, path, "", "", line, nil, callees)
    end
  end
end
