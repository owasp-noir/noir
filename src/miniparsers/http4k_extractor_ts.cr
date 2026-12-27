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
  #   * Callable-reference handlers (`::myHandler`) — we emit the
  #     route without scanning the function's body.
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

    struct Route
      getter verb : String
      getter path : String
      getter line : Int32
      getter? has_body : Bool
      getter query_params : Array(String)
      getter header_params : Array(String)
      getter form_params : Array(String)
      # 1-hop callees out of the handler expression. `path` is filled
      # in by the analyzer (the route extractor doesn't carry the
      # file path); each tuple is (callee_name, line_1_based).
      getter callees : Array(Tuple(String, Int32))
      # Innermost `val name =` / `fun name()` the route is declared in, so
      # the analyzer can place it under every `"/p" bind name` mount.
      getter owner : String?

      def initialize(@verb, @path, @line, @has_body,
                     @query_params, @header_params, @form_params,
                     @callees, @owner = nil)
      end

      def with_path(path : String) : Route
        Route.new(@verb, path, @line, @has_body, @query_params, @header_params, @form_params, @callees, @owner)
      end
    end

    # `"/p" bind name` / `"/p" bind name()` inside the declaration `owner`:
    # the routes declared in `name` are served under `prefix`.
    record Mount, name : String, prefix : String, owner : String?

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
        walk(root, source, "", routes, string_constants, local_string_constants, 0, include_callees, false, contract_routes, mounts)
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
        collect_contract_route_functions(root, source, routes_by_function, string_constants, local_string_constants, include_callees, 0)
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
                     string_constants : Hash(String, String),
                     local_string_constants : Hash(String, String),
                     depth : Int32,
                     include_callees : Bool,
                     in_routes : Bool,
                     contract_routes : Hash(String, Array(Route)),
                     mounts : Array(Mount),
                     owner : String? = nil)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      ty = Noir::TreeSitter.node_type(node)

      if ty == "property_declaration" || ty == "function_declaration"
        owner = declaration_name(node, source) || owner
      end

      if ty == "infix_expression" && handle_bind(node, source, prefix, routes, string_constants, local_string_constants, depth, include_callees, in_routes, contract_routes, mounts, owner)
        return
      end

      name = call_function_name(node, source) if ty == "call_expression"
      if name == "routes"
        # Arguments of a `routes(...)` call are inside the routing
        # block — a bare `VERB to handler` arg there is a real route
        # bound to the current prefix (the verbs-under-path idiom).
        walk_routes_args(node, source, prefix, routes, string_constants, local_string_constants, depth, include_callees, true, contract_routes, mounts, owner)
        return
      end

      if name == "contract"
        emit_contract_routes(node, source, prefix, routes, contract_routes)
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk(child, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, in_routes, contract_routes, mounts, owner)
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
                            string_constants : Hash(String, String),
                            local_string_constants : Hash(String, String),
                            depth : Int32,
                            include_callees : Bool,
                            in_routes : Bool,
                            contract_routes : Hash(String, Array(Route)),
                            mounts : Array(Mount),
                            owner : String?) : Bool
      lhs, op, rhs = infix_parts(node, source)
      return false unless lhs && rhs

      case op
      when "to"
        if Noir::TreeSitter.node_type(lhs) == "infix_expression"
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
          # missing its mount prefix (a wrong URL). Only emit them when
          # we're inside a `routes(...)` whose prefix we already know.
          # The canonical `bind` form carries its own absolute-ish path,
          # so it stays unconditional (preserves existing behaviour).
          return false if inner_op == "bindContract" && !in_routes

          verb = resolve_verb(inner_rhs, source)
          return false unless verb

          path_text = route_path_from(inner_lhs, source, string_constants, local_string_constants)
          return false unless path_text
          emit_route(verb, Noir::URLPath.join_trimmed(prefix, path_text), node, rhs, source, routes, include_callees, owner)
          true
        else
          # Bare `VERB to handler` directly inside a `routes(...)` call
          # — the verbs-under-path idiom, e.g.
          #   "/{id}" bind routes(GET to Get(fs), DELETE to Delete(fs))
          # The path is supplied by the enclosing prefix; only treat it
          # as a route when we actually reached it via `routes(...)` so
          # a stray `a to b` pair elsewhere isn't misread.
          return false unless in_routes
          verb = resolve_verb(lhs, source)
          return false unless verb
          emit_route(verb, prefix.empty? ? "/" : prefix, node, rhs, source, routes, include_callees, owner)
          true
        end
      when "bind"
        if name = router_reference(rhs, source)
          path_text = resolve_string_value(lhs, source, string_constants, local_string_constants)
          return false unless path_text
          mounts << Mount.new(name, Noir::URLPath.join_trimmed(prefix, path_text), owner)
          return true
        end
        return false unless Noir::TreeSitter.node_type(rhs) == "call_expression"
        return false unless call_function_name(rhs, source) == "routes"

        path_text = resolve_string_value(lhs, source, string_constants, local_string_constants)
        return false unless path_text
        new_prefix = Noir::URLPath.join_trimmed(prefix, path_text)
        walk_routes_args(rhs, source, new_prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, true, contract_routes, mounts, owner)
        true
      else
        false
      end
    end

    private def emit_contract_routes(node : LibTreeSitter::TSNode,
                                     source : String,
                                     prefix : String,
                                     routes : Array(Route),
                                     contract_routes : Hash(String, Array(Route)))
      line = Noir::TreeSitter.node_start_row(node)
      contract_description_paths(node, source).each do |path|
        routes << Route.new("GET", Noir::URLPath.join_trimmed(prefix, path), line, false, [] of String, [] of String, [] of String, [] of Tuple(String, Int32))
      end

      contract_route_references(node, source).each do |name|
        next unless helper_routes = contract_routes[name]?

        helper_routes.each do |route|
          routes << route.with_path(Noir::URLPath.join_trimmed(prefix, route.path))
        end
      end
    end

    private def contract_description_paths(node : LibTreeSitter::TSNode, source : String) : Array(String)
      paths = [] of String
      Noir::TreeSitter.node_text(node, source).scan(/\bdescriptionPath\s*=\s*"([^"]+)"/) do |match|
        paths << match[1]
      end
      paths
    end

    private def contract_route_references(node : LibTreeSitter::TSNode, source : String) : Array(String)
      refs = [] of String
      Noir::TreeSitter.node_text(node, source).scan(/\broutes\s*\+=\s*([A-Za-z_][A-Za-z0-9_]*)\s*\(/) do |match|
        refs << match[1]
      end
      refs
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
                           include_callees : Bool,
                           owner : String?)
      line = Noir::TreeSitter.node_start_row(node)

      query, header, form = [] of String, [] of String, [] of String
      has_body = false
      scan_handler(handler, source, nil, 0) do |kind, value|
        case kind
        when :query  then query << value
        when :header then header << value
        when :form   then form << value
        when :body   then has_body = true
        end
      end

      # http4k's routing idiom is `"/x" bind GET to handler`, not
      # `get { ... }` — there's no Ktor-style nested routing DSL
      # inside a handler body, so the routing-skip filter is off
      # to avoid silently dropping real handler calls named `get`,
      # `post`, etc.
      callees = [] of Tuple(String, Int32)
      if include_callees
        Noir::KotlinCalleeExtractor.callees_in_lambda(handler, source, "", skip_routing: false).each do |entry|
          name, _path, line_no = entry
          callees << {name, line_no}
        end
      end

      query.uniq!
      header.uniq!
      form.uniq!
      routes << Route.new(verb, full, line, has_body, query, header, form, callees, owner)
    end

    # Resolve the path for a contract/bind LHS. Plain string literals
    # and constants resolve directly; the contract DSL wraps the path
    # in a `"/x" meta { ... }` infix, so peel the `meta` operator and
    # resolve its left operand.
    private def route_path_from(node : LibTreeSitter::TSNode,
                                source : String,
                                string_constants : Hash(String, String),
                                local_string_constants : Hash(String, String)) : String?
      if Noir::TreeSitter.node_type(node) == "infix_expression"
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
                                 string_constants : Hash(String, String),
                                 local_string_constants : Hash(String, String),
                                 depth : Int32,
                                 include_callees : Bool,
                                 in_routes : Bool,
                                 contract_routes : Hash(String, Array(Route)),
                                 mounts : Array(Mount),
                                 owner : String?)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      args = call_value_arguments(call)
      return unless args
      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless Noir::TreeSitter.node_type(arg) == "value_argument"
        Noir::TreeSitter.each_named_child(arg) do |child|
          walk(child, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, in_routes, contract_routes, mounts, owner)
        end
      end
    end

    private def collect_contract_route_functions(node : LibTreeSitter::TSNode,
                                                 source : String,
                                                 routes_by_function : Hash(String, Array(Route)),
                                                 string_constants : Hash(String, String),
                                                 local_string_constants : Hash(String, String),
                                                 include_callees : Bool,
                                                 depth : Int32)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      if Noir::TreeSitter.node_type(node) == "function_declaration"
        name = function_name(node, source)
        if !name.empty? && Noir::TreeSitter.node_text(node, source).includes?("bindContract")
          routes = [] of Route
          walk(node, source, "", routes, string_constants, local_string_constants, 0, include_callees, true, Hash(String, Array(Route)).new, [] of Mount)
          routes_by_function[name] = routes unless routes.empty?
        end
        return
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        collect_contract_route_functions(child, source, routes_by_function, string_constants, local_string_constants, include_callees, depth + 1)
      end
    end

    private def function_name(func : LibTreeSitter::TSNode, source : String) : String
      Noir::TreeSitter.each_named_child(func) do |child|
        return Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type(child) == "simple_identifier"
      end
      ""
    end

    # `fun name()` or `val name =`.
    private def declaration_name(node : LibTreeSitter::TSNode, source : String) : String?
      return property_name(node, source) unless Noir::TreeSitter.node_type(node) == "function_declaration"
      name = function_name(node, source)
      name.empty? ? nil : name
    end

    # The router a `bind` mounts by name: `userRoutes` or `orderRoutes()`.
    private def router_reference(node : LibTreeSitter::TSNode, source : String) : String?
      case Noir::TreeSitter.node_type(node)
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
    private def scan_handler(node : LibTreeSitter::TSNode, source : String, requests : Set(String)?, depth : Int32, lambda_body : Bool = false, &block : Symbol, String ->)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      ty = Noir::TreeSitter.node_type(node)
      binding : String? = nil
      alias_read = false
      case ty
      when "function_declaration"
        return unless local_declaration_referenced?(node, source)
      when "class_declaration", "object_declaration"
        return unless local_declaration_referenced?(node, source)
        requests = requests.try(&.dup)
      when "user_type"
        return
      when "string_literal"
        Noir::TreeSitter.each_named_child(node) do |child|
          if Noir::TreeSitter.node_type(child) == "interpolated_expression"
            scan_handler(child, source, requests, depth + 1, &block)
          end
        end
        return
      when "for_statement"
        Noir::TreeSitter.each_named_arg(node) do |child|
          if Noir::TreeSitter.node_type(child) == "control_structure_body"
            scoped = requests.try(&.dup)
            each_scope_binding(node, source) { |name| scoped.try(&.delete(name)) }
            scan_handler(child, source, scoped, depth + 1, &block)
          else
            scan_handler(child, source, requests, depth + 1, &block)
          end
        end
        return
      when "catch_block"
        requests = requests.try(&.dup)
        each_scope_binding(node, source) { |name| requests.try(&.delete(name)) }
      when "object_literal"
        requests = requests.try(&.dup)
      when "lambda_literal"
        requests = lambda_requests(node, source, requests)
      when "statements", "control_structure_body"
        # lambda_requests already created an independent scope.
        requests = requests.try(&.dup) unless lambda_body
      when "property_declaration", "assignment"
        if requests && (binding = binding_name(node, ty, source))
          value_node = nil
          Noir::TreeSitter.each_named_arg(node) { |child| value_node = child }
          alias_read = request_receiver?(value_node, source, requests) if value_node
        end
      when "navigation_expression"
        # A property read such as req.body.stream also consumes the body.
        # A call to body(value) is a writer and is handled by its parent.
        if requests && navigation_method_name(node, source, requests) == "body"
          parent = Noir::TreeSitter.parent(node)
          block.call(:body, "") unless parent && Noir::TreeSitter.node_type(parent) == "call_expression"
        end
      when "call_expression"
        method = navigation_method_name(Noir::TreeSitter.first_named_arg(node), source, requests)
        # A single literal argument contains no further request reads.
        # Keep descending through dynamic arguments and setter values.
        case method
        when "query"
          if value = first_string_argument(node, source)
            block.call(:query, value)
            return
          end
        when "header"
          if value = first_string_argument(node, source)
            block.call(:header, value)
            return
          end
        when "form"
          if value = first_string_argument(node, source)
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

      # The initializer still sees the previous value of a shadowed name.
      if (names = requests) && binding
        alias_read ? names.add(binding) : names.delete(binding)
      end
    end

    private def lambda_requests(node : LibTreeSitter::TSNode, source : String, outer : Set(String)?) : Set(String)
      binding = outer ? nested_request_binding(node, source, outer) : :request
      names = outer.try(&.dup) || Set(String).new
      params = Noir::TreeSitter.first_named_arg(node)
      if params && Noir::TreeSitter.node_type(params) == "lambda_parameters"
        each_parameter_name(params, source) do |name|
          if binding == :request && name != "_"
            names << name
          else
            names.delete(name)
          end
        end
      elsif binding == :request
        names << "it"
      elsif binding != :capture
        names.delete("it")
      end
      names
    end

    # A trailing lambda on let/also receives the object. Receiver lambdas
    # on run/apply/with do not introduce an implicit parameter.
    private def nested_request_binding(node : LibTreeSitter::TSNode, source : String, outer : Set(String)) : Symbol
      parent = Noir::TreeSitter.parent(node)
      while parent && Noir::TreeSitter.node_type(parent).in?("annotated_lambda", "call_suffix")
        parent = Noir::TreeSitter.parent(parent)
      end
      return :other unless parent && Noir::TreeSitter.node_type(parent) == "call_expression"
      callee = Noir::TreeSitter.first_named_arg(parent)
      return :other unless callee
      name = last_navigation_segment(callee, source)
      name = call_function_name(parent, source) if name.empty?
      return :capture if name.in?("run", "apply", "with", "runCatching")
      if name.in?("let", "also", "takeIf", "takeUnless")
        receiver = Noir::TreeSitter.first_named_arg(callee)
        return :request if receiver && request_receiver?(receiver, source, outer)
      end
      :other
    end

    private def request_receiver?(node : LibTreeSitter::TSNode, source : String, requests : Set(String)?) : Bool
      receiver = node
      while Noir::TreeSitter.node_type(receiver) == "parenthesized_expression"
        child = Noir::TreeSitter.first_named_arg(receiver)
        return false unless child
        receiver = child
      end
      return false unless Noir::TreeSitter.node_type(receiver) == "simple_identifier"
      requests.nil? || requests.includes?(Noir::TreeSitter.node_text(receiver, source))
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

    # Either a bare `simple_identifier` (`GET`) or a
    # `navigation_expression` (`Method.GET`). Returns the upper-case
    # verb name when recognised.
    private def resolve_verb(node : LibTreeSitter::TSNode, source : String) : String?
      ty = Noir::TreeSitter.node_type(node)
      candidate =
        case ty
        when "simple_identifier"
          Noir::TreeSitter.node_text(node, source)
        when "navigation_expression"
          last_navigation_segment(node, source)
        else
          ""
        end
      return if candidate.nil? || candidate.empty?
      upcased = candidate.upcase
      HTTP_VERBS.includes?(upcased) ? upcased : nil
    end

    # Return the receiver-method name for a `call_expression` whose
    # callee is a `navigation_expression` (`req.query` shape).
    # Returns "" when the callee is anything else (`Response(...)`,
    # `routes(...)`, etc.).
    private def navigation_method_name(callee : LibTreeSitter::TSNode?, source : String, requests : Set(String)?) : String
      return "" unless callee
      return "" unless Noir::TreeSitter.node_type(callee) == "navigation_expression"
      receiver = Noir::TreeSitter.first_named_arg(callee)
      return "" unless receiver && request_receiver?(receiver, source, requests)
      last_navigation_segment(callee, source)
    end

    private def call_function_name(call : LibTreeSitter::TSNode, source : String) : String
      first = Noir::TreeSitter.first_named_child(call)
      return "" unless first
      Noir::TreeSitter.node_type(first) == "simple_identifier" ? Noir::TreeSitter.node_text(first, source) : ""
    end

    private def call_value_arguments(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(call) do |child|
        next unless Noir::TreeSitter.node_type(child) == "call_suffix"
        Noir::TreeSitter.each_named_child(child) do |sub|
          return sub if Noir::TreeSitter.node_type(sub) == "value_arguments"
        end
      end
      nil
    end

    private def first_string_argument(call : LibTreeSitter::TSNode, source : String) : String?
      args = call_value_arguments(call)
      # Two-argument overloads write a query, header or form value.
      return unless args && Noir::TreeSitter.named_arg_count(args) == 1
      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless Noir::TreeSitter.node_type(arg) == "value_argument"
        return request_argument_key(arg, source)
      end
      nil
    end

    private def decode_string_literal(node : LibTreeSitter::TSNode,
                                      source : String,
                                      constants : Hash(String, String)? = nil,
                                      local_constants : Hash(String, String)? = nil) : String
      buf = String.build do |io|
        Noir::TreeSitter.each_named_child(node) do |child|
          case Noir::TreeSitter.node_type(child)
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
