# Spring WebFlux and MVC Kotlin router DSL. Only registrations in a router
# or nest body belong to the DSL. A handler's calls are not registrations.
module Noir
  module TreeSitterKotlinRouteExtractor
    private alias FluxNode = LibTreeSitter::TSNode
    private alias FluxTS = Noir::TreeSitter

    private record RouterContext, source : String, constants : Hash(String, String),
      local_constants : Hash(String, String), routes : Array(Route), include_callees : Bool

    private def collect_webflux_functional_routes(root, source, constants, locals, routes, include_callees)
      return unless source.includes?("coRouter") || source.includes?("router")
      ctx = RouterContext.new(source, constants, locals, routes, include_callees)
      find_router_blocks(root, ctx)
    end

    private def find_router_blocks(node : FluxNode, ctx : RouterContext) : Nil
      case FluxTS.kotlin_node_type(node)
      when "string_literal", "import_list", "modifiers", "user_type"
        return
      when "call_expression"
        if (callee = FluxTS.first_named_arg(node)) && router_entry?(callee, ctx.source) &&
           (call = lambda_dsl_call(node, ctx.source)) && (body = lambda_dsl_handler_lambda(call))
          types = router_receiver_types(node, ctx.source)
          walk_router_body(body, ctx, types, "", 0)
          return
        end
      end
      FluxTS.each_named_child(node) { |child| find_router_blocks(child, ctx) }
    end

    private def router_entry?(callee, source)
      case FluxTS.kotlin_node_type(callee)
      when "simple_identifier"
        FluxTS.node_text(callee, source).in?("router", "coRouter")
      when "navigation_expression"
        return false unless last_navigation_segment(callee, source).in?("router", "coRouter")
        owner = FluxTS.first_named_arg(callee)
        owner && FluxTS.node_text(owner, source).in?("org.springframework.web.reactive.function.server", "org.springframework.web.servlet.function")
      else
        false
      end
    end

    # Look outwards from this router only. The closest argument with a
    # given name wins over a constructor field or an outer function.
    private def router_receiver_types(node : FluxNode, source : String)
      types = Hash(String, String).new
      while ancestor = FluxTS.parent(node)
        case FluxTS.kotlin_node_type(ancestor)
        when "statements"
          # Only declarations before the containing statement are in scope.
          FluxTS.each_named_child(ancestor) do |statement|
            break if LibTreeSitter.ts_node_start_byte(statement) >= LibTreeSitter.ts_node_start_byte(node)
            next unless FluxTS.node_type?(statement, "property_declaration")
            if local = builder_decl_name(statement, source)
              types[local] ||= ""
            end
          end
        when "function_declaration", "class_declaration"
          FluxTS.each_named_child(ancestor) do |list|
            next unless FluxTS.kotlin_node_type(list).in?("function_value_parameters", "primary_constructor")
            FluxTS.each_named_child(list) do |param|
              next unless FluxTS.kotlin_node_type(param).in?("parameter", "class_parameter")
              name = nil
              type = ""
              FluxTS.each_named_child(param) do |part|
                case FluxTS.kotlin_node_type(part)
                when "simple_identifier"
                  name ||= FluxTS.node_text(part, source)
                when "user_type", "nullable_type"
                  type = FluxTS.node_text(part, source).partition('<').first.rchop('?').rpartition('.').last
                end
              end
              types[name] ||= type if name
            end
          end
        end
        node = ancestor
      end
      types
    end

    private def walk_router_body(node : FluxNode, ctx, types, prefix : String, depth : Int32) : Nil
      return if depth > FluxTS::MAX_AST_DEPTH
      case FluxTS.kotlin_node_type(node)
      when "lambda_literal", "control_structure_body", "statements"
        locals = nil
        FluxTS.each_named_child(node) do |child|
          if FluxTS.node_type?(child, "property_declaration")
            if name = builder_decl_name(child, ctx.source)
              locals ||= types.dup
              value = builder_decl_value(child)
              target = FluxTS.node_text(value, ctx.source) if value && FluxTS.node_type?(value, "simple_identifier")
              locals[name] = (target && locals[target]?) || ""
            end
          else
            walk_router_body(child, ctx, locals || types, prefix, depth + 1)
          end
        end
      when "if_expression", "when_expression", "when_entry", "for_statement"
        FluxTS.each_named_child(node) do |child|
          next unless FluxTS.kotlin_node_type(child).in?("control_structure_body", "when_entry")
          walk_router_body(child, ctx, types, prefix, depth + 1)
        end
      when "call_expression"
        return unless call = lambda_dsl_call(node, ctx.source)
        if call.name == "nest" && (predicate = call.receiver)
          return unless body = lambda_dsl_handler_lambda(call)
          return unless path = router_path(predicate, ctx, types)
          walk_router_body(body, ctx, types, Noir::URLPath.join_absorbing(prefix, path), depth + 1)
        elsif call.name.in?(BUILDER_VERBS) && (!call.receiver || call.receiver.try { |owner| FluxTS.node_type?(owner, "this_expression") })
          register_router_verb(call, node, ctx, types, prefix)
        end
      end
    end

    private def register_router_verb(call, node, ctx, types, prefix)
      # GET("/path") on its own constructs a predicate. A method reference
      # or handler lambda can also be mounted without a path under a nest.
      first = call.args.first?
      handler = call.lambda || call.args.last?
      return unless handler
      handler_type = FluxTS.kotlin_node_type(handler)
      return unless handler_type.in?("callable_reference", "lambda_literal", "anonymous_function", "simple_identifier", "navigation_expression")
      if first && (call.lambda || call.args.size > 1)
        path = router_path(first, ctx, types)
        return unless path
      else
        return if prefix.empty? || !handler_type.in?("callable_reference", "lambda_literal", "anonymous_function")
        path = ""
      end
      ctx.routes << functional_route(call.name, Noir::URLPath.join_absorbing(prefix, path), call, node,
        ctx.source, types, ctx.include_callees)
    end

    # A pathless predicate contributes an empty prefix. An unknown one
    # contributes nil so its children cannot escape to the parent path.
    private def router_path(node : FluxNode, ctx, types, depth = 0) : String?
      return if depth > MAX_ANNOTATION_VALUE_DEPTH
      case FluxTS.kotlin_node_type(node)
      when "parenthesized_expression"
        if child = FluxTS.first_named_arg(node)
          router_path(child, ctx, types, depth + 1)
        end
      when "infix_expression"
        parts = [] of FluxNode
        FluxTS.each_named_arg(node) { |part| parts << part }
        return unless parts.size == 3 && FluxTS.node_text(parts[1], ctx.source) == "and"
        combine_router_predicates(parts[0], parts[2], ctx, types, depth)
      when "call_expression"
        return unless call = lambda_dsl_call(node, ctx.source)
        return if call.lambda
        if receiver = call.receiver
          return unless call.name == "and" && call.args.size == 1
          return combine_router_predicates(receiver, call.args.first, ctx, types, depth)
        end
        return "" if call.name.in?(PATHLESS_PREDICATES)
        if call.name == "path" && call.args.size == 1
          router_path(call.args.first, ctx, types, depth + 1)
        end
      else
        if FluxTS.node_type?(node, "string_literal") && LibTreeSitter.ts_node_named_child_count(node) == 1 &&
           (content = FluxTS.first_named_child(node)) && FluxTS.node_type?(content, "string_content")
          return FluxTS.kotlin_string_content(content, node, ctx.source)
        end
        known = true
        FluxTS.walk(node) do |part|
          kind = FluxTS.kotlin_node_type(part)
          next unless kind.in?("simple_identifier", "interpolated_identifier", "interpolated_expression")
          name = FluxTS.node_text(part, ctx.source).strip
          known &&= !types.has_key?(name)
          next if kind == "simple_identifier" || name == "'$'"
          known &&= ctx.local_constants.has_key?(name) || ctx.constants.has_key?(name)
        end
        resolve_string_value(node, ctx.source, ctx.constants, ctx.local_constants) if known
      end
    end

    private def combine_router_predicates(lhs, rhs, ctx, types, depth) : String?
      return unless left = router_path(lhs, ctx, types, depth + 1)
      return unless right = router_path(rhs, ctx, types, depth + 1)
      return unless left.empty? || right.empty?
      left.empty? ? right : left
    end

    # Both the Kotlin DSL and RouterFunctions builders use these handlers.
    private def functional_route(verb, path, call, node, source, types, include_callees = true) : Route
      line = FluxTS.call_name_row(node)
      handler = call.lambda || call.args.last?
      if handler && FluxTS.node_type?(handler, "callable_reference")
        receiver = ""
        method = ""
        FluxTS.each_named_child(handler) do |part|
          case FluxTS.kotlin_node_type(part)
          when "type_identifier"   then receiver = FluxTS.node_text(part, source)
          when "simple_identifier" then method = FluxTS.node_text(part, source)
          end
        end
        return Route.new(verb, path, types[receiver]? || "", method, line, "#{receiver}::#{method}")
      end
      callees = [] of NamedTuple(name: String, line: Int32)
      if handler && FluxTS.node_type?(handler, "lambda_literal")
        span = {LibTreeSitter.ts_node_start_byte(handler), LibTreeSitter.ts_node_end_byte(handler)}
        if include_callees
          Noir::KotlinCalleeExtractor.append_inline_callees(handler, source, callees)
        end
      end
      Route.new(verb, path, "", "", line, nil, callees, inline_span: span)
    end
  end
end
