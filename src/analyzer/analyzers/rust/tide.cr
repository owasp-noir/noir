require "../../engines/rust_engine"
require "../../../ext/tree_sitter/tree_sitter"
require "../../../miniparsers/rust_callee_extractor_ts"

module Analyzer::Rust
  # Tide analyzer (tree-sitter port). Tide registers routes in two
  # shapes, both handled here:
  #
  #   1. Direct chain:
  #        app.at("/users/:id").get(get_user);
  #
  #   2. Variable + method:
  #        let health_route = app.at("/health");
  #        health_route.get(health_check);
  #
  # We collect both `let <var> = <expr>.at("/path")` bindings and
  # direct `.at("/path").<verb>(handler)` chains in a single AST pass.
  class Tide < RustEngine
    analyzer_for "rust_tide"

    HTTP_VERBS = RustEngine::HTTP_VERBS + Set{"trace", "connect"}

    # Only files inside a crate that depends on `tide`. See
    # `RustEngine#crate_dependencies` — without this every Rust analyzer
    # sees every `.rs` file in the scan.
    protected def crate_dependencies : Array(String)
      ["tide"]
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      source = read_file_content(path)
      include_callee = callees_needed?

      # Inline `#[cfg(test)] mod test { let mut app = tide::new();
      # app.at("/x").get(h); }` blocks live right in `src/` here, so a
      # path filter alone can't tell them apart — gate via the shared scan.
      test_regions = RustEngine.collect_cfg_test_regions(source)

      Noir::TreeSitter.parse_rust(source) do |root|
        function_index = build_function_index(root, source, test_regions)
        bindings = Noir::RustBindings.new(source, test_regions)
        paths = {} of Int32 => RouteRef
        mounts = {} of Int32 => Mount
        routes = [] of Registration

        walk(root) do |node|
          next if RustEngine.inside_test_region?(node, test_regions)
          case Noir::TreeSitter.node_type(node)
          when "let_declaration"
            pattern = Noir::TreeSitter.field(node, "pattern") || next
            next unless Noir::TreeSitter.node_type(pattern) == "identifier"
            value = Noir::TreeSitter.field(node, "value") || next
            ref = resolve_receiver(value, source, bindings, paths, capped: true)
            paths[LibTreeSitter.ts_node_start_byte(node).to_i] = ref if ref.path || ref.server
          when "call_expression"
            fn = Noir::TreeSitter.field(node, "function") || next
            next unless Noir::TreeSitter.node_type(fn) == "field_expression"
            field = Noir::TreeSitter.field(fn, "field") || next
            name = Noir::TreeSitter.node_text(field, source).downcase
            method = route_method(name)
            next unless method || name == "nest"
            receiver = Noir::TreeSitter.field(fn, "value") || next
            ref = resolve_receiver(receiver, source, bindings, paths)
            next unless prefix = ref.path
            arg = first_named_argument(node)
            if method
              routes << Registration.new(node, prefix, ref.server, method, arg)
            elsif arg && (child = mounted_server(arg, bindings))
              mounts[child] = Mount.new(LibTreeSitter.ts_node_end_byte(arg).to_i, prefix, ref.server)
            end
          end
        end

        # Servers are usually mounted after their routes are registered.
        routes.each do |route|
          full_path = mounted_path(route, mounts)
          details = Details.new(PathInfo.new(path, call_line(route.call)))
          RustEngine.fan_out_verbs(route.method).each do |verb|
            endpoint = Endpoint.new(full_path, verb, details)
            extract_path_params(full_path, endpoint)

            if handler_arg = route.handler
              apply_handler(handler_arg, function_index, source, path, endpoint, include_callee)
            end

            endpoints << endpoint
          end
        end
      end

      endpoints
    end

    # A server is identified by the byte offset of its declaration, even
    # through moves and Route::at bindings. Offsets are local to this parse.
    private record RouteRef, path : String?, server : Int32?
    private record Mount, position : Int32, prefix : String, parent : Int32?
    private record Registration, call : LibTreeSitter::TSNode, path : String, server : Int32?,
      method : String, handler : LibTreeSitter::TSNode?

    STATIC_VERBS = Set{"serve_dir", "serve_file"}

    # Storing the entire prefix at every step of a generated chain of
    # let bindings would take quadratic space. Keep only the local segment
    # when the composed path exceeds this limit.
    MAX_COMPOSED_VAR_PATH_BYTES = 2048

    private def route_method(name : String) : String?
      if HTTP_VERBS.includes?(name)
        name.upcase
      elsif STATIC_VERBS.includes?(name)
        "GET"
      elsif name == "all"
        "ANY"
      end
    end

    # Only the receiver spine defines a route. An at() in an argument of
    # another call doesn't make the return value of that call a Route.
    private def resolve_receiver(node : LibTreeSitter::TSNode, source : String,
                                 bindings : Noir::RustBindings, paths : Hash(Int32, RouteRef),
                                 capped : Bool = false) : RouteRef
      path = nil.as(String?)
      own = nil.as(String?)
      server = nil.as(Int32?)
      256.times do
        case Noir::TreeSitter.node_type(node)
        when "identifier"
          binding = bindings.lookup(node) || break
          if base = paths[binding.id]?
            server = base.server
            if prefix = base.path
              path = path ? join_at(prefix, path) : prefix
            end
          else
            server = binding.id
          end
          break
        when "parenthesized_expression"
          node = Noir::TreeSitter.first_named_arg(node) || break
        when "reference_expression"
          node = Noir::TreeSitter.field(node, "value") || break
        when "call_expression"
          fn = Noir::TreeSitter.field(node, "function") || break
          break unless Noir::TreeSitter.node_type(fn) == "field_expression"
          field = Noir::TreeSitter.field(fn, "field") || break
          name = Noir::TreeSitter.node_text(field, source)
          if name == "at"
            segment = first_string_arg(Noir::TreeSitter.field(node, "arguments"), source) || break
            own ||= segment
            path = path ? join_at(segment, path) : segment
          elsif !HTTP_VERBS.includes?(name) && name != "all" && name != "with"
            break
          end
          node = Noir::TreeSitter.field(fn, "value") || break
        else
          break
        end
      end
      path = own if capped && own && path && path.bytesize > MAX_COMPOSED_VAR_PATH_BYTES
      RouteRef.new(path, server)
    end

    # A block passed to nest returns its last expression. Looking up that
    # server avoids prefixing unrelated registrations in the same block.
    private def mounted_server(arg : LibTreeSitter::TSNode, bindings : Noir::RustBindings) : Int32?
      32.times do
        case Noir::TreeSitter.node_type(arg)
        when "block"
          tail = nil.as(LibTreeSitter::TSNode?)
          Noir::TreeSitter.each_named_arg(arg) { |item| tail = item }
          arg = tail || return
        when "parenthesized_expression"
          arg = Noir::TreeSitter.first_named_arg(arg) || return
        when "identifier"
          binding = bindings.lookup(arg) || return
          value = binding.value
          return binding.id unless value && {"identifier", "parenthesized_expression", "block"}.includes?(Noir::TreeSitter.node_type(value))
          arg = value
        else
          return
        end
      end
      nil
    end

    private def mounted_path(route : Registration, mounts : Hash(Int32, Mount)) : String
      path = route.path
      server = route.server
      position = LibTreeSitter.ts_node_start_byte(route.call).to_i
      # A server is moved into its parent. Strictly increasing move
      # positions also terminate cycles in incomplete source.
      32.times do
        break unless server && (mount = mounts[server]?) && mount.position > position
        path = join_at(mount.prefix, path)
        position = mount.position
        server = mount.parent
      end
      path
    end

    # Tide's Route::at leaves the path unchanged for "/".
    private def join_at(prefix : String, path : String) : String
      return prefix if path.empty? || path == "/"
      "#{prefix.rstrip('/')}/#{path.lstrip('/')}"
    end

    # The handler argument is either an identifier (function name we
    # can look up in the file's function index), a closure (no extra
    # param extraction — closures rarely declare `req.query` etc.),
    # or a scoped/generic identifier.
    private def apply_handler(handler_arg : LibTreeSitter::TSNode,
                              function_index : Hash(String, LibTreeSitter::TSNode),
                              source : String,
                              file_path : String,
                              endpoint : Endpoint,
                              include_callee : Bool)
      handler_name =
        case Noir::TreeSitter.node_type(handler_arg)
        when "identifier"
          Noir::TreeSitter.node_text(handler_arg, source)
        when "scoped_identifier"
          Noir::TreeSitter.node_text(handler_arg, source).split("::").last
        when "generic_function"
          inner = Noir::TreeSitter.field(handler_arg, "function")
          inner ? Noir::TreeSitter.node_text(inner, source).split("::").last : nil
        end
      return unless handler_name

      handler_function = function_index[handler_name]?
      return unless handler_function

      scan_function(handler_function, source, endpoint)
      attach_handler_callees(handler_function, source, file_path, endpoint) if include_callee
    end

    # Walk the handler body once, pulling extractor types from
    # `let <ident> : <type> = req.query() / req.body_json() /
    # req.body_form()` shapes, and header / cookie names from
    # `req.header("X")` / `req.cookie("X")` calls.
    private def scan_function(function : LibTreeSitter::TSNode,
                              source : String,
                              endpoint : Endpoint)
      body = Noir::TreeSitter.field(function, "body")
      return unless body

      walk(body) do |node|
        case Noir::TreeSitter.node_type(node)
        when "let_declaration"
          add_typed_extractor(node, source, endpoint)
        when "call_expression"
          add_header_or_cookie(node, source, endpoint)
        end
      end
    end

    # `let user: UserData = req.body_json().await;` — when the RHS
    # eventually calls `req.query()` / `req.body_json()` /
    # `req.body_form()`, the pattern-side type identifier becomes the
    # extractor's param name (matching the legacy `let \w+ : (\w+)`
    # regex).
    private def add_typed_extractor(let_decl : LibTreeSitter::TSNode,
                                    source : String,
                                    endpoint : Endpoint)
      # `let Animal { name, legs } = req.body_json().await?;` names the
      # type in the destructuring pattern instead of an annotation.
      type_node = Noir::TreeSitter.field(let_decl, "type")
      if type_node.nil? && (pattern = Noir::TreeSitter.field(let_decl, "pattern")) &&
         Noir::TreeSitter.node_type(pattern) == "struct_pattern"
        type_node = Noir::TreeSitter.field(pattern, "type")
      end
      return unless type_node
      value = Noir::TreeSitter.field(let_decl, "value")
      return unless value

      kind = nil.as(String?)
      walk(value) do |child|
        next if kind
        next unless Noir::TreeSitter.node_type(child) == "call_expression"
        fn_text = call_function_text(child, source)
        next unless fn_text
        case fn_text
        when "req.query"     then kind = "query"
        when "req.body_json" then kind = "json"
        when "req.body_form" then kind = "form"
        end
      end
      return unless kind

      type_name = type_name_text(type_node, source)
      return unless type_name
      param_type = kind == "query" ? "query" : kind == "json" ? "json" : "form"
      unless endpoint.params.any? { |p| p.name == type_name && p.param_type == param_type }
        endpoint.push_param(Param.new(type_name, "", param_type))
      end
    end

    private def type_name_text(type_node : LibTreeSitter::TSNode, source : String) : String?
      case Noir::TreeSitter.node_type(type_node)
      when "type_identifier"
        Noir::TreeSitter.node_text(type_node, source)
      when "scoped_type_identifier"
        Noir::TreeSitter.node_text(type_node, source).split("::").last
      when "generic_type"
        inner = Noir::TreeSitter.field(type_node, "type")
        inner ? type_name_text(inner, source) : nil
      end
    end

    private def add_header_or_cookie(call : LibTreeSitter::TSNode,
                                     source : String,
                                     endpoint : Endpoint)
      fn_text = call_function_text(call, source)
      return unless fn_text

      case fn_text
      when "req.header"
        name = first_string_arg(Noir::TreeSitter.field(call, "arguments"), source)
        if name && !endpoint.params.any? { |p| p.name == name && p.param_type == "header" }
          endpoint.push_param(Param.new(name, "", "header"))
        end
      when "req.cookie"
        name = first_string_arg(Noir::TreeSitter.field(call, "arguments"), source)
        if name && !endpoint.params.any? { |p| p.name == name && p.param_type == "cookie" }
          endpoint.push_param(Param.new(name, "", "cookie"))
        end
      end
    end

    private def first_named_argument(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      args = Noir::TreeSitter.field(call, "arguments")
      return unless args
      Noir::TreeSitter.each_named_arg(args) do |child|
        return child
      end
      nil
    end
  end
end
