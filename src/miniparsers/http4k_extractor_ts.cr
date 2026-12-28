require "../utils/url_path"
require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"
require "./kotlin_callee_extractor"
require "./kotlin_handler_bindings"
require "./jvm_ts_helpers"
require "./kotlin_route_extractor_ts"

module Noir
  # Tree-sitter-backed http4k extractor.
  #
  # http4k uses Kotlin's infix-call syntax to register routes inside
  # a top-level `routes(...)` call:
  #
  # ```
  # val app = routes(
  #     "/users" bind GET to { req: Request -> ... },
  #     "/users/{id}" bind POST to ::createUser,
  #     "/api" bind routes(
  #         "/status" bind GET to handler,
  #         "/v1" bind routes(
  #             "/health" bind Method.GET to other
  #         )
  #     )
  # )
  # ```
  #
  # `path bind VERB to handler` is parsed as a nested `infix_expression`
  # — the inner `bind` glues path to verb, the outer `to` attaches the
  # handler. `path bind routes(...)` is the prefix-grouping form.
  #
  # Recognised:
  #
  #   * Verbs `GET`, `POST`, `PUT`, `DELETE`, `PATCH`, `HEAD`,
  #     `OPTIONS`, `TRACE`, `CONNECT`, `QUERY` — both bare (`GET`) and
  #     `Method.GET`-qualified.
  #   * Inline lambda handler — scanned for `req.query("name")`,
  #     `req.header("X-Foo")`, `req.form("x")`, `req.bodyString()`
  #     calls. `req.path("id")` is skipped (the URL placeholder
  #     already carries it; the optimizer synthesises a path Param).
  #   * `path bind routes(...)` — prefix composition with
  #     `single-/` joining.
  #
  # Out of scope for this first cut:
  #
  #   * Lens-based body / form / header (`Body.auto<T>()`,
  #     `Header.required("X")`). These are powerful but require
  #     cross-call value tracking — a follow-up.
  #   * Callable references outside the current file or without an
  #     unambiguous top-level Request parameter.
  #   * `static` / `singlePageApp` for static asset routes.
  module TreeSitterHttp4kExtractor
    extend self
    include KotlinHandlerBindings
    extend JvmTsHelpers::KotlinStringValues
    extend JvmTsHelpers::KotlinNavigation

    HTTP_VERBS = Set{
      "GET", "POST", "PUT", "DELETE", "PATCH",
      "HEAD", "OPTIONS", "TRACE", "CONNECT", "QUERY",
    }

    private alias TS = Noir::TreeSitter
    private alias Node = LibTreeSitter::TSNode

    struct Route
      getter verb : String
      getter path : String
      getter line : Int32
      getter? has_body : Bool
      getter query_params : Array(String)
      getter header_params : Array(String)
      getter form_params : Array(String)
      getter cookie_params : Array(String)
      # 1-hop callees out of the handler expression. `path` is filled
      # in by the analyzer (the route extractor doesn't carry the
      # file path); each tuple is (callee_name, line_1_based).
      getter callees : Array(Tuple(String, Int32))
      # Innermost `val name =` / `fun name()` the route is declared in, so
      # the analyzer can place it under every `"/p" bind name` mount.
      getter owner : String?
      # The adapter records a contract helper's declaration file before
      # expanding it at a potentially different mount site.
      getter source_path : String?

      def initialize(@verb, @path, @line, @has_body,
                     @query_params, @header_params, @form_params,
                     @callees, @owner = nil, @cookie_params = [] of String, @source_path = nil)
      end

      def with_path(path : String, owner = @owner) : Route
        Route.new(@verb, path, @line, @has_body, @query_params, @header_params, @form_params, @callees, owner, @cookie_params, @source_path)
      end

      def with_source(path : String) : Route
        Route.new(@verb, @path, @line, @has_body, @query_params, @header_params, @form_params, @callees, @owner, @cookie_params, path)
      end
    end

    # `"/p" bind name` / `"/p" bind name()` inside the declaration `owner`:
    # the routes declared in `name` are served under `prefix`.
    record Mount, name : String, prefix : String, owner : String?

    # The function bodies are borrowed from one live parse tree. Never
    # retain this index in a Route or in a project-wide cache.
    private record Handler, parameter : String, body : Node
    private record FileContext,
      constants : Hash(String, String),
      local_constants : Hash(String, String),
      include_callees : Bool,
      aliases : Hash(String, String),
      handlers : Hash(String, Handler?),
      indexing_contracts : Bool

    private def file_context(root, source, constants, local_constants, include_callees, indexing_contracts = false)
      aliases = Hash(String, String).new
      handlers = Hash(String, Handler?).new
      references = source.includes?("::")
      if references || (source.includes?("import") && source.includes?("as"))
        TS.each_named_arg(root) do |node|
          case TS.kotlin_node_type(node)
          when "import_list"
            TS.each_named_arg(node) do |header|
              next unless TS.node_type?(header, "import_header")
              path = TS.first_named_arg(header)
              next unless path
              TS.each_named_arg(header) do |child|
                next unless TS.node_type?(child, "import_alias")
                if name = TS.first_named_arg(child)
                  aliases[TS.node_text(name, source)] = TS.node_text(path, source)
                end
              end
            end
          when "function_declaration"
            next unless references
            name = function_name(node, source)
            # Overloads require type resolution. Leave the route intact,
            # without attributing reads from one overload arbitrarily.
            handlers[name] = handlers.has_key?(name) ? nil : request_handler(node, source)
          end
        end
      end
      FileContext.new(constants, local_constants, include_callees, aliases, handlers, indexing_contracts)
    end

    private def request_handler(node : Node, source : String) : Handler?
      parameter = body = nil
      request_type = false
      TS.each_named_arg(node) do |child|
        case TS.kotlin_node_type(child)
        when "function_value_parameters"
          return unless TS.named_arg_count(child) == 1
          param = TS.first_named_arg(child)
          return unless param && TS.node_type?(param, "parameter")
          TS.each_named_arg(param) do |part|
            case TS.kotlin_node_type(part)
            when "simple_identifier"
              parameter = TS.node_text(part, source)
            when "user_type"
              request_type = TS.node_text(part, source).in?("Request", "org.http4k.core.Request")
            else
              return
            end
          end
        when "function_body"
          body = child
        end
      end
      Handler.new(parameter, body) if request_type && parameter && body
    end

    def extract_routes(source : String,
                       string_constants = Hash(String, String).new,
                       *,
                       include_callees : Bool = false,
                       contract_routes = Hash(String, Array(Route)).new,
                       mounts = [] of Mount,
                       local_constants : Hash(String, String)? = nil) : Array(Route)
      routes = [] of Route
      local_string_constants = local_constants || extract_string_constants(source)
      Noir::TreeSitter.parse_kotlin(source) do |root|
        ctx = file_context(root, source, string_constants, local_string_constants, include_callees)
        walk(root, source, "", routes, ctx, 0, false, contract_routes, mounts)
      end
      routes
    end

    def extract_contract_route_functions(source : String,
                                         string_constants = Hash(String, String).new,
                                         *,
                                         include_callees : Bool = false,
                                         local_constants : Hash(String, String)? = nil) : Hash(String, Array(Route))
      routes_by_function = Hash(String, Array(Route)).new
      local_string_constants = local_constants || extract_string_constants(source)
      Noir::TreeSitter.parse_kotlin(source) do |root|
        ctx = file_context(root, source, string_constants, local_string_constants, include_callees, indexing_contracts: true)
        collect_contract_route_functions(root, source, routes_by_function, ctx, 0)
      end
      routes_by_function
    end

    def extract_string_constants(source : String) : Hash(String, String)
      TreeSitterKotlinRouteExtractor.extract_string_constants(source)
    end

    # ---- traversal --------------------------------------------------

    private def walk(node : LibTreeSitter::TSNode,
                     source : String,
                     prefix : String,
                     routes : Array(Route),
                     ctx : FileContext,
                     depth : Int32,
                     in_routes : Bool,
                     contract_routes : Hash(String, Array(Route)),
                     mounts : Array(Mount),
                     owner : String? = nil)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      ty = TS.kotlin_node_type(node)
      return if ty.in?("import_list", "package_header", "user_type", "simple_identifier", "string_content")

      if ty == "property_declaration" || ty == "function_declaration"
        owner = declaration_name(node, source) || owner
      end

      if ty == "infix_expression" && handle_bind(node, source, prefix, routes, ctx, depth, in_routes, contract_routes, mounts, owner)
        return
      end

      name = call_function_name(node, source) if ty == "call_expression"
      if name == "routes"
        # Arguments of a `routes(...)` call are inside the routing
        # block — a bare `VERB to handler` arg there is a real route
        # bound to the current prefix (the verbs-under-path idiom).
        walk_routes_args(node, source, prefix, routes, ctx, depth, contract_routes, mounts, owner)
        return
      end

      if name == "contract"
        return if ctx.indexing_contracts
        emit_contract_routes(node, source, prefix, routes, ctx, depth, contract_routes, mounts, owner)
        return
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk(child, source, prefix, routes, ctx, depth + 1, false, contract_routes, mounts, owner)
      end
    end

    # Try to interpret an `infix_expression` as one of:
    #
    #   - `path bind VERB to handler` — emit a route.
    #   - `path bind routes(...)`     — prefix composition; recurse.
    #
    # Returns true when consumed; false otherwise so the caller can
    # fall through to the generic descent.
    private def handle_bind(node : LibTreeSitter::TSNode,
                            source : String,
                            prefix : String,
                            routes : Array(Route),
                            ctx : FileContext,
                            depth : Int32,
                            in_routes : Bool,
                            contract_routes : Hash(String, Array(Route)),
                            mounts : Array(Mount),
                            owner : String?) : Bool
      lhs, op, rhs = infix_parts(node, source)
      return false unless lhs && rhs

      lhs = unwrapped(lhs)
      rhs = unwrapped(rhs)
      case op
      when "to"
        if TS.kotlin_node_type(lhs) == "infix_expression"
          # `path bind VERB to handler` — the canonical form — or
          # `path[ meta {...}] bindContract VERB to handler` for the
          # contract DSL. Both glue a literal path to a verb on the
          # inner infix, then attach the handler via the outer `to`.
          inner_lhs, inner_op, inner_rhs = infix_parts(lhs, source)
          return false unless inner_op == "bind" || inner_op == "bindContract"
          return false unless inner_lhs && inner_rhs

          # `bindContract` routes are almost always defined in a helper
          # function returning `ContractRoute` and assembled into a
          # `contract { routes += foo() }` block mounted under a prefix
          # elsewhere — so emitting them standalone yields a path that's
          # missing its mount prefix. Separate helper indexing from
          # immediate route emission and explicit contract registrations.
          return false if inner_op == "bindContract" && !in_routes && !ctx.indexing_contracts
          return false if inner_op == "bind" && ctx.indexing_contracts

          verb = resolve_verb(unwrapped(inner_rhs), source, ctx)
          return false unless verb

          path_text = route_path_from(unwrapped(inner_lhs), source, ctx.constants, ctx.local_constants)
          return false unless path_text
          emit_route(verb, Noir::URLPath.join_trimmed(prefix, path_text), node, rhs, source, routes, ctx, owner)
          true
        else
          # Bare `VERB to handler` directly inside a `routes(...)` call
          # — the verbs-under-path idiom, e.g.
          #   "/{id}" bind routes(GET to Get(fs), DELETE to Delete(fs))
          # The path is supplied by the enclosing prefix; only treat it
          # as a route when we actually reached it via `routes(...)` so
          # a stray `a to b` pair elsewhere isn't misread.
          return false if !in_routes || ctx.indexing_contracts
          verb = resolve_verb(lhs, source, ctx)
          return false unless verb
          emit_route(verb, prefix.empty? ? "/" : prefix, node, rhs, source, routes, ctx, owner)
          true
        end
      when "bind"
        # A dynamic prefix is not a root mount. Consume the group even
        # when its prefix cannot be resolved to avoid leaking child URLs.
        if TS.node_type?(rhs, "call_expression") && call_function_name(rhs, source).in?("routes", "contract")
          if path = resolve_string_value(lhs, source, ctx.constants, ctx.local_constants)
            walk(rhs, source, Noir::URLPath.join_trimmed(prefix, path), routes, ctx, depth + 1, false, contract_routes, mounts, owner)
          end
          return true
        end
        return false if TS.node_type?(rhs, "simple_identifier") && HTTP_VERBS.includes?(TS.node_text(rhs, source))
        return false unless name = router_reference(rhs, source)
        return false unless path = resolve_string_value(lhs, source, ctx.constants, ctx.local_constants)
        mounts << Mount.new(name, Noir::URLPath.join_trimmed(prefix, path), owner)
        true
      else
        false
      end
    end

    # A contract owns only assignments in its own lambda. Walking the
    # entire call text also matches examples, other receivers and nested
    # handlers. Keep the last description assignment, as Kotlin does.
    private def emit_contract_routes(node, source, prefix, routes, ctx, depth, contract_routes, mounts, owner)
      description = nil
      start = routes.size
      suffix = nil
      TS.each_named_arg(node) { |child| suffix = child if TS.node_type?(child, "call_suffix") }
      return unless suffix
      each_contract_assignment(suffix, true) do |stmt|
        target = TS.first_named_arg(stmt)
        next unless target && TS.node_type?(target, "directly_assignable_expression")
        first = TS.first_named_arg(target)
        next unless first
        case TS.named_arg_count(target)
        when 1
          next unless TS.node_type?(first, "simple_identifier")
          name = TS.node_text(first, source)
        when 2
          next unless TS.node_type?(first, "this_expression") && TS.node_text(first, source) == "this"
          name = last_navigation_segment(target, source)
        else
          next
        end
        value = nil
        TS.each_named_arg(stmt) { |child| value = child }
        next unless value
        case name
        when "descriptionPath"
          next unless assignment_operator?(stmt, "=")
          description = resolve_string_value(value, source, ctx.constants, ctx.local_constants)
        when "routes"
          next unless assignment_operator?(stmt, "+=")
          register_contract(unwrapped(value), source, prefix, routes, ctx, depth + 1, contract_routes, mounts, owner)
        end
      end
      if path = description
        routes.insert(start, Route.new("GET", Noir::URLPath.join_trimmed(prefix, path), TS.node_start_row(node),
          false, [] of String, [] of String, [] of String, [] of Tuple(String, Int32), owner))
      end
    end

    # Follow branches within the contract, stopping at nested lambdas
    # and function declarations, which can have a different receiver.
    private def each_contract_assignment(node : Node, entering : Bool, &block : Node ->)
      TS.each_named_arg(node) do |child|
        case TS.kotlin_node_type(child)
        when "annotated_lambda", "value_arguments", "value_argument", "parenthesized_expression"
          each_contract_assignment(child, true, &block) if entering
        when "lambda_literal"
          each_contract_assignment(child, false, &block) if entering
        when "statements", "if_expression", "when_expression", "when_entry", "control_structure_body", "for_statement", "while_statement", "try_expression", "catch_block", "finally_block"
          each_contract_assignment(child, false, &block) unless entering
        when "assignment"
          block.call(child) unless entering
        end
      end
    end

    private def assignment_operator?(stmt : Node, operator : String) : Bool
      LibTreeSitter.ts_node_child_count(stmt).times do |i|
        return true if TS.node_type?(LibTreeSitter.ts_node_child(stmt, i.to_u32), operator)
      end
      false
    end

    private def register_contract(value, source, prefix, routes, ctx, depth, contract_routes, mounts, owner)
      return if depth > TS::MAX_AST_DEPTH
      if TS.node_type?(value, "infix_expression")
        handle_bind(value, source, prefix, routes, ctx, depth, true, contract_routes, mounts, owner)
        return
      end
      return unless TS.node_type?(value, "call_expression")
      name = call_function_name(value, source)
      if name == "listOf"
        return unless args = call_value_arguments(value)
        TS.each_named_arg(args) do |arg|
          next unless child = TS.first_named_arg(arg)
          register_contract(unwrapped(child), source, prefix, routes, ctx, depth + 1, contract_routes, mounts, owner)
        end
      elsif helpers = contract_routes[name]?
        helpers.each do |route|
          routes << route.with_path(Noir::URLPath.join_trimmed(prefix, route.path), owner)
        end
      end
    end

    # Build and append a Route from a verb, full path, and handler
    # node. Shared by the canonical `path bind VERB to handler`, the
    # contract `bindContract` form, and the bare verbs-under-path form.
    private def emit_route(verb : String,
                           full : String,
                           node : LibTreeSitter::TSNode,
                           handler : LibTreeSitter::TSNode,
                           source : String,
                           routes : Array(Route),
                           ctx : FileContext,
                           owner : String?)
      line = Noir::TreeSitter.node_start_row(node)

      query, header, form = [] of String, [] of String, [] of String
      cookies = [] of String
      has_body = false
      requests = Bindings.new(HandlerKeys.new(ctx.constants, ctx.local_constants))
      if TS.node_type?(handler, "callable_reference") && TS.named_arg_count(handler) == 1
        if (name = TS.first_named_arg(handler)) && (target = ctx.handlers[TS.node_text(name, source)]?)
          handler = target.body
          requests[target.parameter] = :request
        end
      end
      scan_handler(handler, source, requests, 0) do |kind, value|
        case kind
        when :query  then query << value
        when :header then header << value
        when :form   then form << value
        when :cookie then cookies << value
        when :body   then has_body = true
        end
      end

      # http4k's routing idiom is `"/x" bind GET to handler`, not
      # `get { ... }` — there's no Ktor-style nested routing DSL
      # inside a handler body, so the routing-skip filter is off
      # to avoid silently dropping real handler calls named `get`,
      # `post`, etc.
      callees = [] of Tuple(String, Int32)
      if ctx.include_callees
        Noir::KotlinCalleeExtractor.callees_in_lambda(handler, source, "", skip_routing: false).each do |entry|
          name, _path, line_no = entry
          callees << {name, line_no}
        end
      end

      query.uniq!
      header.uniq!
      form.uniq!
      cookies.uniq!
      routes << Route.new(verb, full, line, has_body, query, header, form, callees, owner, cookies)
    end

    # Resolve the path for a contract/bind LHS. Plain string literals
    # and constants resolve directly; the contract DSL wraps the path
    # in a `"/x" meta { ... }` infix, so peel the `meta` operator and
    # resolve its left operand.
    private def route_path_from(node : LibTreeSitter::TSNode,
                                source : String,
                                string_constants : Hash(String, String),
                                local_string_constants : Hash(String, String)) : String?
      if TS.kotlin_node_type(node) == "infix_expression"
        l, op, _r = infix_parts(node, source)
        return unless l
        return unless op == "meta"
        return resolve_string_value(l, source, string_constants, local_string_constants)
      end
      resolve_string_value(node, source, string_constants, local_string_constants)
    end

    # Walk every argument inside a `routes(...)` call and recurse.
    # Each argument is a `value_argument` wrapping an
    # `infix_expression` (the binding) or another nested `routes(...)`
    # call.
    private def walk_routes_args(call : LibTreeSitter::TSNode,
                                 source : String,
                                 prefix : String,
                                 routes : Array(Route),
                                 ctx : FileContext,
                                 depth : Int32,
                                 contract_routes : Hash(String, Array(Route)),
                                 mounts : Array(Mount),
                                 owner : String?)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      args = call_value_arguments(call)
      return unless args
      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless TS.kotlin_node_type(arg) == "value_argument"
        Noir::TreeSitter.each_named_child(arg) do |child|
          walk(unwrapped(child), source, prefix, routes, ctx, depth + 1, true, contract_routes, mounts, owner)
        end
      end
    end

    private def collect_contract_route_functions(node : LibTreeSitter::TSNode,
                                                 source : String,
                                                 routes_by_function : Hash(String, Array(Route)),
                                                 ctx : FileContext,
                                                 depth : Int32)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      if TS.kotlin_node_type(node) == "function_declaration"
        name = function_name(node, source)
        if !name.empty? && Noir::TreeSitter.node_text(node, source).includes?("bindContract")
          routes = [] of Route
          walk(node, source, "", routes, ctx, 0, false, Hash(String, Array(Route)).new, [] of Mount)
          routes_by_function[name] = routes unless routes.empty?
        end
        return
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        collect_contract_route_functions(child, source, routes_by_function, ctx, depth + 1)
      end
    end

    private def function_name(func : LibTreeSitter::TSNode, source : String) : String
      Noir::TreeSitter.each_named_child(func) do |child|
        return Noir::TreeSitter.node_text(child, source) if TS.kotlin_node_type(child) == "simple_identifier"
      end
      ""
    end

    # `fun name()` or `val name =`.
    private def declaration_name(node : LibTreeSitter::TSNode, source : String) : String?
      return property_name(node, source) unless TS.kotlin_node_type(node) == "function_declaration"
      name = function_name(node, source)
      name.empty? ? nil : name
    end

    # The router a `bind` mounts by name: `userRoutes` or `orderRoutes()`.
    private def router_reference(node : LibTreeSitter::TSNode, source : String) : String?
      case TS.kotlin_node_type(node)
      when "simple_identifier"
        Noir::TreeSitter.node_text(node, source)
      when "call_expression"
        name = call_function_name(node, source)
        args = call_value_arguments(node)
        name if !name.empty? && name != "routes" && args && Noir::TreeSitter.named_arg_count(args) == 0
      end
    end

    # ---- handler-body scan ------------------------------------------

    # Unknown handler wrappers retain the old best-effort scan. Once a
    # lambda binds the request, only reads through that binding count.
    private def scan_handler(node : LibTreeSitter::TSNode, source : String, requests : Bindings, depth : Int32, lambda_body : Bool = false, &block : Symbol, String ->)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      ty = TS.kotlin_node_type(node)
      case ty
      when "property_declaration", "assignment"
        scan_handler_binding(node, ty, source, requests) do |rhs|
          if request_receiver?(rhs, source, requests)
            :request
          else
            scan_handler(rhs, source, requests, depth + 1, &block)
            nil
          end
        end
        return
      when "function_declaration"
        scope = local_function_scope(node, source, requests) { |arg| :request if request_receiver?(arg, source, requests) }
        return unless scope
        requests = scope
      when "class_declaration", "object_declaration"
        return unless local_declaration_referenced?(node, source)
        requests = requests.dup
        requests.receiver = nil
      when "user_type", "type_arguments", "simple_identifier", "lambda_parameters"
        return
      when "string_literal"
        Noir::TreeSitter.each_named_child(node) do |child|
          if TS.kotlin_node_type(child) == "interpolated_expression"
            scan_handler(child, source, requests, depth + 1, &block)
          end
        end
        return
      when "for_statement"
        Noir::TreeSitter.each_named_arg(node) do |child|
          if TS.kotlin_node_type(child) == "control_structure_body"
            scoped = requests.dup
            each_scope_binding(node, source) { |name| scoped[name] = :shadowed }
            scan_handler(child, source, scoped, depth + 1, &block)
          else
            scan_handler(child, source, requests, depth + 1, &block)
          end
        end
        return
      when "catch_block"
        requests = requests.dup
        each_scope_binding(node, source) { |name| requests[name] = :shadowed }
      when "object_literal"
        requests = requests.dup
        requests.receiver = nil
      when "lambda_literal"
        return if depth > 0 && unused_handler_lambda?(node, source)
        requests = lambda_requests(node, source, requests, depth == 0)
      when "statements", "control_structure_body"
        # lambda_requests already created an independent scope.
        requests = requests.dup unless lambda_body
      when "navigation_expression"
        # A property read such as req.body.stream also consumes the body.
        # A call to body(value) is a writer and is handled by its parent.
        if !requests.empty? && navigation_method_name(node, source, requests) == "body"
          parent = Noir::TreeSitter.parent(node)
          block.call(:body, "") unless parent && TS.kotlin_node_type(parent) == "call_expression"
        end
      when "call_expression"
        method = navigation_method_name(Noir::TreeSitter.first_named_arg(node), source, requests)
        # A single literal argument contains no further request reads.
        # Keep descending through dynamic arguments and setter values.
        case method
        when "query", "queries"
          if value = first_string_argument(node, source, requests)
            block.call(:query, value)
            return
          end
        when "header"
          if value = first_string_argument(node, source, requests)
            block.call(:header, value)
            return
          end
        when "cookie"
          if value = first_string_argument(node, source, requests)
            block.call(:cookie, value)
            return
          end
        when "form"
          if value = first_string_argument(node, source, requests)
            block.call(:form, value)
            return
          end
        when "bodyString", "body"
          # The overload with an argument writes a body.
          if (args = call_value_arguments(node)) && Noir::TreeSitter.named_arg_count(args) == 0
            block.call(:body, "")
          end
        end
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        scan_handler(child, source, requests, depth + 1, ty == "lambda_literal", &block)
      end
    end

    private def lambda_requests(node : Node, source : String, outer : Bindings, root : Bool) : Bindings
      names = root ? outer : outer.dup
      binding = outer.empty? ? :request : nested_request_binding(node, source, outer)
      params = TS.first_named_arg(node)
      if params && TS.node_type?(params, "lambda_parameters")
        each_parameter_name(params, source) do |name|
          names[name] = binding == :request && name != "_" ? :request : :shadowed
        end
      elsif binding == :request
        names["it"] = :request
      elsif binding == :other
        names["it"] = :shadowed
      end
      names.receiver = :request if binding == :receiver
      names.receiver = nil if binding == :unrelated
      names
    end

    # Argument lambdas replace it. Receiver lambdas preserve it and
    # replace this, including when the inner receiver is unrelated.
    private def nested_request_binding(node : Node, source : String, outer : Bindings) : Symbol
      parent = TS.parent(node)
      while parent && TS.kotlin_node_type(parent).in?("annotated_lambda", "call_suffix")
        parent = TS.parent(parent)
      end
      return :other unless parent && TS.node_type?(parent, "call_expression")
      callee = TS.first_named_arg(parent) || return :other
      if TS.node_type?(callee, "call_expression")
        target = TS.first_named_arg(callee) || return :other
        return :other unless TS.node_text(target, source).in?("with", "kotlin.with")
        args = call_value_arguments(callee)
        if args && TS.named_arg_count(args) == 1 && (arg = TS.first_named_arg(args))
          value = argument_expression(arg)
          return :receiver if value && request_receiver?(value, source, outer)
        end
        return :unrelated
      end
      name = TS.node_type?(callee, "navigation_expression") ? last_navigation_segment(callee, source) : call_function_name(parent, source)
      receiver = TS.first_named_arg(callee) if TS.node_type?(callee, "navigation_expression")
      if name.in?("run", "apply", "runCatching")
        return :capture unless receiver
        return request_receiver?(receiver, source, outer) ? :receiver : :unrelated
      end
      if name.in?("let", "also", "takeIf", "takeUnless")
        return :request if receiver && request_receiver?(receiver, source, outer)
      end
      :other
    end

    private def request_receiver?(node : Node, source : String, requests : Bindings) : Bool
      receiver = unwrapped(node)
      case TS.kotlin_node_type(receiver)
      when "simple_identifier"
        requests.empty? || requests[TS.node_text(receiver, source)]? == :request
      when "this_expression"
        requests.receiver == :request && TS.node_text(receiver, source) == "this"
      else
        false
      end
    end

    # ---- shape helpers ----------------------------------------------

    # Pull `(lhs, operator_text, rhs)` from a Kotlin `infix_expression`.
    # Tree-sitter-kotlin lays them out as three named children: lhs,
    # operator (a `simple_identifier`), rhs. Returns nils when the
    # node doesn't look like that.
    private def infix_parts(node : LibTreeSitter::TSNode, source : String) : Tuple(LibTreeSitter::TSNode?, String, LibTreeSitter::TSNode?)
      lhs = operator = rhs = nil
      Noir::TreeSitter.each_named_arg(node) do |child|
        if lhs.nil?
          lhs = child
        elsif operator.nil?
          operator = child
        elsif rhs.nil?
          rhs = child
        else
          return {nil, "", nil}
        end
      end
      return {nil, "", nil} unless operator && rhs
      op = Noir::TreeSitter.node_text(operator, source)
      {lhs, op, rhs}
    end

    private def unwrapped(node : Node) : Node
      while TS.node_type?(node, "parenthesized_expression")
        child = TS.first_named_arg(node)
        break unless child
        node = child
      end
      node
    end

    private def resolve_verb(node : Node, source : String, ctx : FileContext) : String?
      case TS.kotlin_node_type(node)
      when "simple_identifier"
        candidate = TS.node_text(node, source)
        if path = ctx.aliases[candidate]?
          return unless path.starts_with?("org.http4k.core.Method.")
          candidate = path.lchop("org.http4k.core.Method.")
        end
      when "navigation_expression"
        receiver = TS.first_named_arg(node)
        return unless receiver
        qualifier = TS.node_text(receiver, source)
        qualifier = ctx.aliases[qualifier]? || qualifier
        return unless qualifier.in?("Method", "org.http4k.core.Method")
        candidate = last_navigation_segment(node, source)
      else
        return
      end
      return candidate if HTTP_VERBS.includes?(candidate)
      upcased = candidate.upcase
      upcased if HTTP_VERBS.includes?(upcased)
    end

    # Recognize both req.query(...) and query(...) in a request scope.
    private def navigation_method_name(callee : LibTreeSitter::TSNode?, source : String, requests : Bindings) : String
      return "" unless callee
      if requests.receiver == :request && TS.node_type?(callee, "simple_identifier")
        name = TS.node_text(callee, source)
        return requests.has_key?(name) ? "" : name
      end
      return "" unless TS.kotlin_node_type(callee) == "navigation_expression"
      receiver = Noir::TreeSitter.first_named_arg(callee)
      return "" unless receiver && request_receiver?(receiver, source, requests)
      last_navigation_segment(callee, source)
    end

    private def call_function_name(call : LibTreeSitter::TSNode, source : String) : String
      first = Noir::TreeSitter.first_named_child(call)
      return "" unless first
      TS.kotlin_node_type(first) == "simple_identifier" ? Noir::TreeSitter.node_text(first, source) : ""
    end

    private def call_value_arguments(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(call) do |child|
        next unless TS.kotlin_node_type(child) == "call_suffix"
        Noir::TreeSitter.each_named_child(child) do |sub|
          return sub if TS.kotlin_node_type(sub) == "value_arguments"
        end
      end
      nil
    end

    private def first_string_argument(call : Node, source : String, requests : Bindings) : String?
      args = call_value_arguments(call)
      # Two-argument overloads write a query, header or form value.
      return unless args && Noir::TreeSitter.named_arg_count(args) == 1
      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless TS.kotlin_node_type(arg) == "value_argument"
        value = argument_expression(arg) || return
        return handler_key(value, source, requests)
      end
      nil
    end

    private def decode_string_literal(node : LibTreeSitter::TSNode,
                                      source : String,
                                      constants : Hash(String, String)? = nil,
                                      local_constants : Hash(String, String)? = nil) : String
      buf = String.build do |io|
        Noir::TreeSitter.each_named_child(node) do |child|
          case TS.kotlin_node_type(child)
          when "string_content"
            io << Noir::TreeSitter.kotlin_string_content(child, node, source)
          when "interpolated_identifier", "interpolated_expression"
            ident = Noir::TreeSitter.node_text(child, source).strip
            if ident == "'$'"
              io << '$'
            elsif value = local_constants.try(&.[ident]?) || constants.try(&.[ident]?)
              io << KotlinStringLiteral.render(value)
            else
              io << '{' << ident << '}'
            end
          end
        end
      end
      buf
    end
  end
end
