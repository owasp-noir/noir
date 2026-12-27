# Part of Noir::TreeSitterGoRouteExtractor: net/http ServeMux registrations.
module Noir
  module TreeSitterGoRouteExtractor
    # Collects net/http and httptest aliases in one pass. The net/http package
    # supports its default name and aliases; httptest also supports dot imports
    # for identifying test-server calls.
    # `root` is passed in so the caller's parse is reused: this used to
    # open its own `parse_go` and its only caller then opened a second
    # one over the same buffer, i.e. two full tree-sitter parses per
    # candidate `.go` file.
    private def collect_http_aliases(root : LibTreeSitter::TSNode, source : String) : Tuple(Set(String), Set(String))
      aliases = Set(String).new
      httptest_aliases = Set(String).new
      # Imports are direct source-file children, so avoid walking function and
      # type bodies just to find the import specs inside their declarations.
      Noir::TreeSitter.each_named_child(root) do |declaration|
        next unless Noir::TreeSitter.node_type(declaration) == "import_declaration"
        Noir::TreeSitter.walk(declaration) do |node|
          next unless Noir::TreeSitter.go_node_type(node) == "import_spec"

          alias_name : String? = nil
          import_path : String? = nil
          Noir::TreeSitter.each_named_child(node) do |child|
            case Noir::TreeSitter.node_type(child)
            when "package_identifier"
              alias_name = Noir::TreeSitter.node_text(child, source)
            when "interpreted_string_literal", "raw_string_literal"
              txt = Noir::TreeSitter.node_text(child, source)
              import_path = unquote_like(txt)
            end
          end

          case import_path
          when "net/http"
            name = alias_name || (Noir::TreeSitter.node_text(node, source).lstrip.starts_with?('.') ? "." : "http")
            next if name == "_"
            # An empty name is the dot-import marker. The package's
            # unqualified Handle/HandleFunc functions still use its default mux.
            aliases << (name == "." ? "" : name)
          when "net/http/httptest"
            name = alias_name || (Noir::TreeSitter.node_text(node, source).lstrip.starts_with?('.') ? "." : "httptest")
            next if name == "_"
            httptest_aliases << (name == "." ? "" : name)
          end
        end
      end
      {aliases, httptest_aliases}
    end

    private def unquote_like(text : String) : String
      return text[1...-1] if text.size >= 2 && ((text.starts_with?("\"") && text.ends_with?("\"")) || (text.starts_with?("`") && text.ends_with?("`")))
      text
    end

    private def net_http_relevant_names(http_aliases : Set(String), httptest_aliases : Set(String)) : Set(String)
      relevant_names = Set(String).new
      # `new` is a predeclared Go function that can be shadowed like any other name.
      relevant_names << "new"
      http_aliases.each { |name| relevant_names << name unless name.empty? }
      httptest_aliases.each { |name| relevant_names << name unless name.empty? }
      if http_aliases.includes?("")
        {"Handle", "HandleFunc", "NewServeMux", "ServeMux", "DefaultServeMux", "StripPrefix"}.each { |name| relevant_names << name }
        ALLOWED_HTTP_METHODS.each { |verb| relevant_names << "Method#{verb.capitalize}" }
      end
      if httptest_aliases.includes?("")
        HTTPTEST_SERVER_METHODS.each { |name| relevant_names << name }
      end
      relevant_names
    end

    private def collect_go_name_shadow(node : LibTreeSitter::TSNode,
                                       node_type : String,
                                       root : LibTreeSitter::TSNode,
                                       source : String,
                                       relevant_names : Set(String),
                                       shadows : Hash(String, Array(GoNameShadow)))
      left = case node_type
             when "short_var_declaration"
               Noir::TreeSitter.field(node, "left")
             when "var_spec", "const_spec", "type_spec", "type_alias", "parameter_declaration", "receiver"
               Noir::TreeSitter.field(node, "name")
             when "function_declaration"
               Noir::TreeSitter.field(node, "name")
             end
      return unless left

      shadow_names = [] of LibTreeSitter::TSNode
      if Noir::TreeSitter.node_type(left).in?("identifier", "type_identifier")
        name = Noir::TreeSitter.node_text(left, source)
        shadow_names << left if relevant_names.includes?(name)
      else
        Noir::TreeSitter.each_named_child(left) do |child|
          next unless Noir::TreeSitter.node_type(child).in?("identifier", "type_identifier")
          name = Noir::TreeSitter.node_text(child, source)
          shadow_names << child if relevant_names.includes?(name)
        end
      end
      return if shadow_names.empty?

      scope = if node_type == "function_declaration"
                LibTreeSitter.ts_node_start_byte(root).to_i...LibTreeSitter.ts_node_end_byte(root).to_i
              else
                serve_mux_scope(node, root)
              end
      # Go names enter scope at the end of their declaration. In
      # `http := http.NewServeMux()`, the RHS still refers to the import.
      offset = node_type == "function_declaration" ? LibTreeSitter.ts_node_start_byte(root).to_i : LibTreeSitter.ts_node_end_byte(node).to_i
      shadow_names.each do |name_node|
        name = Noir::TreeSitter.node_text(name_node, source)
        (shadows[name] ||= [] of GoNameShadow) << {scope, offset}
      end
    end

    private def go_name_shadowed_at?(shadows : Hash(String, Array(GoNameShadow)), name : String, position : Int32) : Bool
      shadows[name]?.try(&.any? { |scope, offset| offset <= position && scope.includes?(position) }) || false
    end

    private def net_http_alias_at?(alias_name : String, http_aliases : Set(String), shadows : Hash(String, Array(GoNameShadow)), position : Int32) : Bool
      http_aliases.includes?(alias_name) && !go_name_shadowed_at?(shadows, alias_name, position)
    end

    private def net_http_dot_symbol_at?(name : String, http_aliases : Set(String), shadows : Hash(String, Array(GoNameShadow)), position : Int32) : Bool
      http_aliases.includes?("") && !go_name_shadowed_at?(shadows, name, position)
    end

    private def net_http_strip_prefix_call?(wrapper : LibTreeSitter::TSNode,
                                            source : String,
                                            http_aliases : Set(String),
                                            shadows : Hash(String, Array(GoNameShadow)),
                                            position : Int32) : Bool
      case Noir::TreeSitter.node_type(wrapper)
      when "identifier"
        Noir::TreeSitter.node_text(wrapper, source) == "StripPrefix" && net_http_dot_symbol_at?("StripPrefix", http_aliases, shadows, position)
      when "selector_expression"
        operand = Noir::TreeSitter.field(wrapper, "operand")
        field = Noir::TreeSitter.field(wrapper, "field")
        if operand && field
          Noir::TreeSitter.node_type(operand) == "identifier" &&
            Noir::TreeSitter.node_text(field, source) == "StripPrefix" &&
            net_http_alias_at?(Noir::TreeSitter.node_text(operand, source), http_aliases, shadows, position)
        else
          false
        end
      else
        false
      end
    end

    private def httptest_server_muxes(function : LibTreeSitter::TSNode,
                                      source : String,
                                      httptest_aliases : Set(String),
                                      http_aliases : Set(String),
                                      serve_mux_vars : Hash(String, Array(Tuple(Range(Int32, Int32), Int32, Bool))),
                                      shadows : Hash(String, Array(GoNameShadow))) : Hash(String, Array(Range(Int32, Int32)))
      muxes = Hash(String, Array(Range(Int32, Int32))).new
      Noir::TreeSitter.walk(function) do |node|
        next unless Noir::TreeSitter.go_node_type(node) == "call_expression"
        callee = Noir::TreeSitter.field(node, "function") || next
        call_offset = LibTreeSitter.ts_node_start_byte(node).to_i

        method = if Noir::TreeSitter.node_type(callee) == "selector_expression"
                   operand = Noir::TreeSitter.field(callee, "operand") || next
                   next unless Noir::TreeSitter.node_type(operand) == "identifier" && net_http_alias_at?(Noir::TreeSitter.node_text(operand, source), httptest_aliases, shadows, call_offset)
                   field = Noir::TreeSitter.field(callee, "field") || next
                   Noir::TreeSitter.node_text(field, source)
                 elsif Noir::TreeSitter.node_type(callee) == "identifier"
                   name = Noir::TreeSitter.node_text(callee, source)
                   next unless net_http_dot_symbol_at?(name, httptest_aliases, shadows, call_offset)
                   name
                 else
                   next
                 end
        next unless HTTPTEST_SERVER_METHODS.includes?(method)

        args = Noir::TreeSitter.field(node, "arguments") || next
        target = Noir::TreeSitter.first_named_child(args) || next
        mux_name = case Noir::TreeSitter.node_type(target)
                   when "identifier"
                     name = Noir::TreeSitter.node_text(target, source)
                     if serve_mux_var_at?(serve_mux_vars, name, call_offset)
                       name
                     elsif name == "DefaultServeMux" && net_http_dot_symbol_at?(name, http_aliases, shadows, call_offset)
                       "http"
                     end
                   when "selector_expression"
                     operand = Noir::TreeSitter.field(target, "operand")
                     field = Noir::TreeSitter.field(target, "field")
                     if operand && field &&
                        Noir::TreeSitter.node_type(operand) == "identifier" &&
                        net_http_alias_at?(Noir::TreeSitter.node_text(operand, source), http_aliases, shadows, call_offset) &&
                        Noir::TreeSitter.node_text(field, source) == "DefaultServeMux"
                       Noir::TreeSitter.node_text(operand, source)
                     end
                   end
        if mux_name
          rows = serve_mux_function_rows(node, function)
          (muxes[mux_name] ||= [] of Range(Int32, Int32)) << rows
        end
      end
      muxes
    end

    private def serve_mux_function_rows(node : LibTreeSitter::TSNode, fallback : LibTreeSitter::TSNode) : Range(Int32, Int32)
      current = node
      while parent = Noir::TreeSitter.parent(current)
        if Noir::TreeSitter.node_type(parent).in?("function_declaration", "method_declaration", "func_literal")
          return Noir::TreeSitter.node_start_row(parent)..Noir::TreeSitter.node_end_row(parent)
        end
        current = parent
      end
      Noir::TreeSitter.node_start_row(fallback)..Noir::TreeSitter.node_end_row(fallback)
    end

    # Extracts routes registered directly against the Go standard library
    # `net/http` package (and its ServeMux). This covers the very common
    # bare-server pattern used in tutorials, internal tools and minimal
    # services:
    #
    #   http.HandleFunc("/hello", handler)
    #   http.Handle("/api", h)
    #
    #   mux := http.NewServeMux()
    #   mux.HandleFunc("/users", uh)
    #   mux.Handle("/old", oh)
    #
    #   // Go 1.22+ method-in-pattern form (verb is known at registration)
    #   mux.HandleFunc("POST /items", ih)
    #
    # The extractor ONLY returns registrations performed on:
    #   * the net/http package identifier (or alias: `import h "net/http"; h.HandleFunc`)
    #   * variables proven (via same-file assignments and aliases) to have
    #     originated from `http.NewServeMux()`, `&http.ServeMux{}`, or `http.ServeMux{}`
    #
    # This guarantees zero collision with chi's HandleFunc/Handle (which are
    # handled exclusively by the chi walker and would otherwise be mis-attributed
    # if we reused the generic mux handlefunc chain decoder).
    #
    # Routes are emitted with verb "ANY" (classic registrations match whatever
    # the handler decides at runtime) or the concrete verb when the modern
    # "METHOD /path" pattern form is used. Callers (the go_http analyzer) are
    # responsible for fanning ANY via `fan_out_verbs`.
    # `decode_net_http_registration` accepts a registration only when the
    # selector field is the identifier `Handle` or `HandleFunc`. An
    # identifier is a single contiguous token, so a file that does not
    # contain the substring `Handle` anywhere cannot produce a route here
    # — and 15,800 of kubernetes' 17,874 `.go` files don't. Checking that
    # first keeps the tree-sitter parse for the files that can actually
    # match.
    HTTPTEST_SERVER_METHODS = {"NewServer", "NewUnstartedServer", "NewTLSServer"}
    # A function that serves its mux with `httptest.NewServer` builds a
    # mock for a test (gitea's `models/unittest/mock_http.go`, outside any
    # `_test.go` file): its registrations are never routes of the program.
    # `httptest.NewRecorder` is not a server; production code may use it.
    # The mux lookup stays within its function. A mux returned to a caller that serves it with
    # httptest still contributes routes.
    NET_HTTP_HOST_RE = /\A[A-Za-z0-9](?:[A-Za-z0-9.\-]*[A-Za-z0-9])?(?::\d+)?\z/
    private alias GoNameShadow = Tuple(Range(Int32, Int32), Int32)
    private alias ServeMuxTypeBinding = Tuple(Range(Int32, Int32), Int32, Bool)
    private alias LocalServeMuxTypeDeclaration = Tuple(String, String?, Range(Int32, Int32), Int32, Int32)

    record NetHTTPPackageTypeInfo,
      aliases : Set(String),
      type_names : Set(String),
      alias_dependencies : Hash(String, Set(String))

    record NetHTTPPackageMuxVarInfo,
      mux_vars : Set(String),
      package_names : Set(String),
      dependencies : Hash(String, Set(String))

    # Necessary condition for `extract_net_http_routes` to return
    # anything. Exposed so callers can skip the per-directory pre-passes
    # that only ever feed net/http route resolution.
    def net_http_route_source?(source : String) : Bool
      source.includes?("Handle")
    end

    def extract_net_http_routes(source : String,
                                external_string_values : Hash(String, String) = Hash(String, String).new,
                                external_functions : Hash(String, Noir::GoCalleeExtractor::FunctionBody) = Hash(String, Noir::GoCalleeExtractor::FunctionBody).new,
                                external_methods : Hash(String, Array(Noir::GoCalleeExtractor::FunctionBody)) = Hash(String, Array(Noir::GoCalleeExtractor::FunctionBody)).new,
                                router_fields : Set(String) = Set(String).new,
                                external_serve_mux_type_aliases : Set(String) = Set(String).new,
                                external_serve_mux_vars : Set(String) = Set(String).new) : Array(Route)
      routes = [] of Route
      return routes unless net_http_route_source?(source)

      Noir::TreeSitter.parse_go(source) do |root|
        http_aliases, httptest_aliases = collect_http_aliases(root, source)
        next if http_aliases.empty? && external_serve_mux_type_aliases.empty? && external_serve_mux_vars.empty?
        bindings = collect_net_http_bindings(root, source, http_aliases, httptest_aliases, external_serve_mux_type_aliases, external_serve_mux_vars)
        name_shadows = bindings[:shadows]

        net_http_method_values = Hash(String, String).new
        string_seed = Hash(String, String).new
        http_aliases.each do |a|
          ALLOWED_HTTP_METHODS.each do |verb|
            key = a.empty? ? "Method#{verb.capitalize}" : "#{a}.Method#{verb.capitalize}"
            net_http_method_values[key] = verb
            shadow_name = a.empty? ? key : a
            string_seed[key] = verb unless name_shadows.has_key?(shadow_name)
          end
        end
        # Seed stdlib method constants before collecting local values so
        # `const pattern = http.MethodGet + " /users"` resolves in one pass.
        string_values = collect_string_values(root, source, string_seed)
        external_string_values.each { |k, v| string_values[k] ||= v }
        net_http_method_values.each { |k, v| string_values[k] ||= v }

        serve_mux_params = bindings[:params]
        serve_mux_vars = bindings[:vars]

        local_functions = Hash(String, LibTreeSitter::TSNode).new
        local_methods = Hash(String, LibTreeSitter::TSNode).new
        mock_rows = Hash(String, Array(Range(Int32, Int32))).new
        check_mocks = !httptest_aliases.empty? && HTTPTEST_SERVER_METHODS.any? { |method| source.includes?(method) }
        Noir::TreeSitter.each_named_child(root) do |child|
          case Noir::TreeSitter.node_type(child)
          when "function_declaration"
            if name_node = Noir::TreeSitter.field(child, "name")
              local_functions[Noir::TreeSitter.node_text(name_node, source)] = child
            end
          when "method_declaration"
            if name_node = Noir::TreeSitter.field(child, "name")
              local_methods[Noir::TreeSitter.node_text(name_node, source)] = child
            end
          else
            next
          end
          if check_mocks
            httptest_server_muxes(child, source, httptest_aliases, http_aliases, serve_mux_vars, name_shadows).each do |mux, target_ranges|
              mock_ranges = (mock_rows[mux] ||= [] of Range(Int32, Int32))
              mock_ranges.concat(target_ranges)
            end
          end
        end

        mounts = Hash(String, Array(Tuple(String, String, Int32))).new
        track_tables = source.includes?("range")
        tables = [] of TableLoop
        decode = ->(node : LibTreeSitter::TSNode, values : Hash(String, String)) do
          found = [] of Route
          decode_net_http_registration(
            node, source, http_aliases, serve_mux_vars, serve_mux_params, values, name_shadows,
            local_functions, local_methods, external_functions, external_methods, router_fields
          ) do |route|
            found << route
          end
          found
        end
        Noir::TreeSitter.walk(root) do |node|
          node_type = Noir::TreeSitter.go_node_type(node)
          # The pre-order walk visits a table loop before its calls, so the
          # route pass can collect table metadata as it reaches each loop.
          if track_tables && node_type == "for_statement"
            if table = table_loop(node, root, source, string_values)
              tables << table
            end
          end
          next unless node_type == "call_expression"
          collect_serve_mux_mount(node, source, http_aliases, serve_mux_vars, string_values, mounts, name_shadows)
          found = decode.call(node, string_values)
          if found.empty? && !tables.empty?
            found = table_routes(node, source, tables, string_values) { |values| decode.call(node, values) }
          end
          routes.concat(found)
        end
        routes = apply_serve_mux_mounts(routes, mounts) unless mounts.empty?
        routes.reject! { |r| mock_rows[r.router_name]?.try(&.any?(&.includes?(r.line))) || false } unless mock_rows.empty?
        routes = suppress_overridden_head_routes(routes)
      end
      routes
    end

    # Package-level aliases can be declared in a different Go file from the
    # routes that use them. The analyzer calls this only for candidate type
    # files, then passes the resulting package aliases to each route file.
    def extract_net_http_type_aliases(source : String,
                                      external_serve_mux_type_aliases : Set(String) = Set(String).new) : Set(String)
      extract_net_http_package_type_info(source, external_serve_mux_type_aliases).aliases
    end

    # Also returns package type names and simple alias edges so the analyzer
    # can reject names that conflict across build-tagged source files.
    def extract_net_http_package_type_info(source : String,
                                           external_serve_mux_type_aliases : Set(String) = Set(String).new) : NetHTTPPackageTypeInfo
      empty_info = NetHTTPPackageTypeInfo.new(Set(String).new, Set(String).new, Hash(String, Set(String)).new)
      return empty_info unless source.includes?("type")

      Noir::TreeSitter.parse_go(source) do |root|
        http_aliases, _ = collect_http_aliases(root, source)
        next NetHTTPPackageTypeInfo.new(external_serve_mux_type_aliases.dup, empty_info.type_names, empty_info.alias_dependencies) if http_aliases.empty? && external_serve_mux_type_aliases.empty?

        collect_package_serve_mux_type_info(root, source, http_aliases, external_serve_mux_type_aliases)
      end || empty_info
    end

    # Package-level ServeMux values can be initialized in a different file
    # from their registrations. Return their names and every package var name
    # so the analyzer can reject build-tagged declarations that collide.
    def extract_net_http_package_mux_var_info(source : String,
                                              external_serve_mux_type_aliases : Set(String) = Set(String).new,
                                              external_serve_mux_vars : Set(String) = Set(String).new) : NetHTTPPackageMuxVarInfo
      empty_info = NetHTTPPackageMuxVarInfo.new(Set(String).new, Set(String).new, Hash(String, Set(String)).new)
      return empty_info unless source.includes?("var") || source.includes?("type") || source.includes?("const") || source.includes?("func")

      Noir::TreeSitter.parse_go(source) do |root|
        http_aliases, httptest_aliases = collect_http_aliases(root, source)
        bindings = collect_net_http_bindings(root, source, http_aliases, httptest_aliases, external_serve_mux_type_aliases, external_serve_mux_vars)
        vars = bindings[:vars].dup
        root_scope = LibTreeSitter.ts_node_start_byte(root).to_i...LibTreeSitter.ts_node_end_byte(root).to_i
        mux_vars = Set(String).new
        package_names = Set(String).new
        dependencies = Hash(String, Set(String)).new
        Noir::TreeSitter.each_named_child(root) do |declaration|
          declaration_type = Noir::TreeSitter.node_type(declaration)
          case declaration_type
          when "function_declaration"
            if name = Noir::TreeSitter.field(declaration, "name")
              package_names << Noir::TreeSitter.node_text(name, source)
            end
          when "var_declaration", "const_declaration", "type_declaration"
            Noir::TreeSitter.each_named_child(declaration) do |spec|
              spec_type = Noir::TreeSitter.node_type(spec)
              next unless spec_type.in?("var_spec", "const_spec", "type_spec", "type_alias")
              name_node = Noir::TreeSitter.field(spec, "name") || next
              names = [] of LibTreeSitter::TSNode
              if Noir::TreeSitter.node_type(name_node).in?("identifier", "type_identifier")
                names << name_node
              else
                Noir::TreeSitter.each_named_child(name_node) do |child|
                  names << child if Noir::TreeSitter.node_type(child).in?("identifier", "type_identifier")
                end
              end
              names.each { |name| package_names << Noir::TreeSitter.node_text(name, source) }
              next unless declaration_type == "var_declaration" && spec_type == "var_spec"

              values_node = Noir::TreeSitter.field(spec, "value")
              values = [] of LibTreeSitter::TSNode
              if values_node
                if Noir::TreeSitter.node_type(values_node) == "expression_list"
                  Noir::TreeSitter.each_named_child(values_node) { |value| values << value }
                else
                  values << values_node
                end
              end
              type = Noir::TreeSitter.field(spec, "type")
              type_is_mux = type ? serve_mux_type?(type, source, http_aliases, bindings[:type_aliases], Hash(String, Array(ServeMuxTypeBinding)).new, bindings[:shadows]) : false
              offset = LibTreeSitter.ts_node_end_byte(spec).to_i
              names.each_with_index do |variable_node, index|
                name = Noir::TreeSitter.node_text(variable_node, source)
                value = values[index]?
                is_mux = (value ? serve_mux_rhs?(value, source, http_aliases, bindings[:type_aliases], Hash(String, Array(ServeMuxTypeBinding)).new, vars, bindings[:params], bindings[:shadows]) : false) || type_is_mux
                if value && Noir::TreeSitter.node_type(value) == "identifier"
                  (dependencies[name] ||= Set(String).new) << Noir::TreeSitter.node_text(value, source)
                end
                (vars[name] ||= [] of Tuple(Range(Int32, Int32), Int32, Bool)) << {root_scope, offset, is_mux}
                mux_vars << name if is_mux
              end
            end
          end
        end
        NetHTTPPackageMuxVarInfo.new(mux_vars, package_names, dependencies)
      end || empty_info
    end

    # The package prepass needs only top-level type aliases. Keep it out of
    # `collect_net_http_bindings`, whose full walk also resolves function
    # parameters, assignments, and route receivers for the per-file scan.
    private def collect_package_serve_mux_type_info(root : LibTreeSitter::TSNode,
                                                    source : String,
                                                    http_aliases : Set(String),
                                                    external_type_aliases : Set(String)) : NetHTTPPackageTypeInfo
      targets = Hash(String, Tuple(String, Int32)).new
      shadows = Hash(String, Array(GoNameShadow)).new
      type_names = Set(String).new
      dependencies = Hash(String, Set(String)).new
      relevant_names = net_http_relevant_names(http_aliases, Set(String).new)
      root_scope = LibTreeSitter.ts_node_start_byte(root).to_i...LibTreeSitter.ts_node_end_byte(root).to_i
      Noir::TreeSitter.each_named_child(root) do |declaration|
        case Noir::TreeSitter.node_type(declaration)
        when "type_declaration"
          Noir::TreeSitter.each_named_child(declaration) do |node|
            node_type = Noir::TreeSitter.node_type(node)
            next unless node_type.in?("type_spec", "type_alias")
            collect_go_name_shadow(node, node_type, root, source, relevant_names, shadows)
            name = Noir::TreeSitter.field(node, "name") || next
            next unless serve_mux_scope(node, root) == root_scope
            type_name = Noir::TreeSitter.node_text(name, source)
            type_names << type_name
            type = Noir::TreeSitter.field(node, "type") || next
            is_alias = node_type == "type_alias" || Noir::TreeSitter.node_text(node, source).includes?('=')
            next unless is_alias
            target = Noir::TreeSitter.node_text(type, source).strip
            targets[type_name] = {target, LibTreeSitter.ts_node_start_byte(type).to_i}
            if dependency = package_type_alias_dependency(target)
              (dependencies[type_name] ||= Set(String).new) << dependency
            end
          end
        when "var_declaration", "const_declaration"
          Noir::TreeSitter.each_named_child(declaration) do |spec|
            node_type = Noir::TreeSitter.node_type(spec)
            next unless node_type.in?("var_spec", "const_spec")
            collect_go_name_shadow(spec, node_type, root, source, relevant_names, shadows)
          end
        end
      end
      aliases = collect_serve_mux_type_aliases(targets, http_aliases, shadows, external_type_aliases)
      NetHTTPPackageTypeInfo.new(aliases, type_names, dependencies)
    end

    private def package_type_alias_dependency(target : String) : String?
      normalized = target.gsub(/[()\s]/, "").lchop('*')
      normalized if normalized.matches?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
    end

    # An explicit HEAD pattern is more specific than a GET pattern for the
    # same ServeMux host and path. Wildcard names do not change the matched
    # paths, but hosts and exact-end markers do.
    private def suppress_overridden_head_routes(routes : Array(Route)) : Array(Route)
      explicit_head_paths = Set(Tuple(String, String, String)).new
      head_pattern_keys = Array(Tuple(String, String, String, String)?).new(routes.size, nil)
      routes.each_with_index do |route, index|
        next unless route.verb == "HEAD"
        key = net_http_method_pattern_key(route)
        head_pattern_keys[index] = key
        if key && key[0] == "HEAD"
          explicit_head_paths << {key[1], key[2], key[3]}
        end
      end
      return routes if explicit_head_paths.empty?

      kept = Array(Route).new(routes.size)
      routes.each_with_index do |route, index|
        if route.verb == "HEAD"
          if key = head_pattern_keys[index]
            next if key[0] == "GET" && explicit_head_paths.includes?({key[1], key[2], key[3]})
          end
        end
        kept << route
      end
      kept
    end

    private def net_http_method_pattern_key(route : Route) : Tuple(String, String, String, String)?
      match = route.raw_path.match(/\A([^\s]+)\s+(\S.*)\z/) || return

      pattern = match[2]
      host = ""
      if !pattern.starts_with?('/') && (slash = pattern.index('/')) && pattern[0, slash].matches?(NET_HTTP_HOST_RE)
        host = pattern[0, slash]
      end

      path = if route.path.includes?('{')
               route.path.gsub(/\{([^{}]+)\}/) do |_, wildcard|
                 wildcard[1].ends_with?("...") ? "{...}" : "{}"
               end
             else
               route.path
             end
      path = path[0, path.size - "{...}".size] if path.ends_with?("/{...}")
      path += "{$}" if pattern.ends_with?("{$}")
      {match[1], route.router_name, host, path}
    end

    # `mux.Handle("/v1/", http.StripPrefix("/v1", v1))` mounts the tracked
    # ServeMux `v1` under `mux`: records `{v1 => {mux, "/v1", row}}`. The
    # prefix is what `StripPrefix` removes (without it the sub-mux sees the
    # full path, so it adds nothing); other wrappers are peeled through
    # their last argument.
    private def collect_serve_mux_mount(call : LibTreeSitter::TSNode,
                                        source : String,
                                        http_aliases : Set(String),
                                        serve_mux_vars : Hash(String, Array(Tuple(Range(Int32, Int32), Int32, Bool))),
                                        string_values : Hash(String, String),
                                        mounts : Hash(String, Array(Tuple(String, String, Int32))),
                                        shadows : Hash(String, Array(GoNameShadow)))
      function = Noir::TreeSitter.field(call, "function") || return
      call_offset = LibTreeSitter.ts_node_start_byte(call).to_i
      parent = if Noir::TreeSitter.node_type(function) == "identifier"
                 return unless Noir::TreeSitter.node_text(function, source) == "Handle" && net_http_dot_symbol_at?("Handle", http_aliases, shadows, call_offset)
                 "http"
               elsif Noir::TreeSitter.node_type(function) == "selector_expression"
                 operand = Noir::TreeSitter.field(function, "operand") || return
                 field = Noir::TreeSitter.field(function, "field") || return
                 return unless Noir::TreeSitter.node_text(field, source) == "Handle"
                 parent_name = Noir::TreeSitter.node_text(operand, source)
                 parent_name == "DefaultServeMux" && net_http_dot_symbol_at?(parent_name, http_aliases, shadows, call_offset) ? "http" : parent_name
               else
                 return
               end
      return unless serve_mux_var_at?(serve_mux_vars, parent, call_offset) || net_http_alias_at?(parent, http_aliases, shadows, call_offset) || (parent == "http" && net_http_dot_symbol_at?("Handle", http_aliases, shadows, call_offset))
      args = Noir::TreeSitter.field(call, "arguments")
      return unless args
      handler = nil
      Noir::TreeSitter.each_named_arg(args) { |arg| handler = arg }
      return unless handler

      strip = ""
      while Noir::TreeSitter.node_type(handler) == "call_expression"
        inner_args = Noir::TreeSitter.field(handler, "arguments")
        return unless inner_args
        wrapper = Noir::TreeSitter.field(handler, "function")
        inner = [] of LibTreeSitter::TSNode
        Noir::TreeSitter.each_named_arg(inner_args) { |arg| inner << arg }
        return if inner.empty?
        if wrapper && net_http_strip_prefix_call?(wrapper, source, http_aliases, shadows, LibTreeSitter.ts_node_start_byte(handler).to_i) && inner.size == 2
          strip = string_expr_text(inner[0], source, string_values) || return
        end
        handler = inner.last
      end
      return unless Noir::TreeSitter.node_type(handler) == "identifier"
      child = Noir::TreeSitter.node_text(handler, source)
      return unless serve_mux_var_at?(serve_mux_vars, child, call_offset) && child != parent
      (mounts[child] ||= [] of Tuple(String, String, Int32)) << {parent, strip, LibTreeSitter.ts_node_end_byte(call).to_i}
    end

    # Prefixes each mounted sub-mux's routes with its mount path and drops
    # the mount registration itself. A mount whose sub-mux registers nothing
    # in this file keeps its registration as the only visible route.
    private def apply_serve_mux_mounts(routes : Array(Route), mounts : Hash(String, Array(Tuple(String, String, Int32)))) : Array(Route)
      routed = Set(String).new
      routes.each { |route| routed << route.router_name }
      active_mounts = Hash(String, Array(Tuple(String, String, Int32))).new
      mount_offsets = Set(Int32).new
      mounts.each do |child, entries|
        next unless routed.includes?(child)
        active_mounts[child] = entries
        entries.each { |entry| mount_offsets << entry[2] }
      end

      rewritten = Array(Route).new(routes.size)
      routes.each do |route|
        next if mount_offsets.includes?(route.offset)
        prefixes = serve_mux_prefixes(route.router_name, active_mounts, Set(String).new)
        if prefixes.empty? || prefixes.all?(&.empty?)
          rewritten << route
          next
        end
        prefixes.each do |prefix|
          if prefix.empty?
            rewritten << route
          else
            rewritten << Route.new(route.router_name, route.verb, group_join(prefix, route.path), route.raw_path, route.handler, route.line, route.query_params, route.handler_args, offset: route.offset, prefix_unresolved: route.prefix_unresolved?)
          end
        end
      end
      rewritten
    end

    private def serve_mux_prefixes(name : String,
                                   mounts : Hash(String, Array(Tuple(String, String, Int32))),
                                   ancestors : Set(String)) : Array(String)
      return [""] of String if ancestors.includes?(name)
      entries = mounts[name]?
      return [""] of String unless entries
      next_ancestors = ancestors.dup
      next_ancestors << name
      entries.flat_map do |mount|
        parent_prefixes = serve_mux_prefixes(mount[0], mounts, next_ancestors)
        parent_prefixes.map do |parent_prefix|
          if mount[1].empty?
            parent_prefix
          elsif parent_prefix.empty?
            mount[1]
          else
            group_join(parent_prefix, mount[1])
          end
        end
      end.uniq!
    end

    # Gathers shadows, ServeMux parameters, and potential receiver aliases in
    # one pass. Receiver names are filtered against the complete shadow map
    # after the walk, then assignments are resolved in a second pass.
    private def collect_net_http_bindings(root : LibTreeSitter::TSNode,
                                          source : String,
                                          http_aliases : Set(String),
                                          httptest_aliases : Set(String),
                                          external_serve_mux_type_aliases : Set(String) = Set(String).new,
                                          external_serve_mux_vars : Set(String) = Set(String).new)
      relevant_names = net_http_relevant_names(http_aliases, httptest_aliases)
      external_serve_mux_vars.each { |name| relevant_names << name }
      shadows = Hash(String, Array(GoNameShadow)).new
      params = Hash(String, Array(Range(Int32, Int32))).new
      type_alias_targets = Hash(String, Tuple(String, Int32)).new
      local_type_alias_nodes = [] of LocalServeMuxTypeDeclaration
      parameter_nodes = [] of LibTreeSitter::TSNode
      assignment_nodes = [] of LibTreeSitter::TSNode
      receiver_names = external_serve_mux_vars.dup
      receiver_candidates = [] of Tuple(String, Int32)
      alias_sources = Hash(String, Array(String)).new
      root_scope = LibTreeSitter.ts_node_start_byte(root).to_i...LibTreeSitter.ts_node_end_byte(root).to_i
      Noir::TreeSitter.walk(root) do |node|
        node_type = Noir::TreeSitter.go_node_type(node)
        collect_go_name_shadow(node, node_type, root, source, relevant_names, shadows)
        case node_type
        when "parameter_declaration"
          parameter_nodes << node
        when "receiver"
          parameter_nodes << node
        when "type_spec", "type_alias"
          if name = Noir::TreeSitter.field(node, "name")
            type_name = Noir::TreeSitter.node_text(name, source)
            scope = serve_mux_scope(node, root)
            type = Noir::TreeSitter.field(node, "type")
            is_alias = node_type == "type_alias" || Noir::TreeSitter.node_text(node, source).includes?('=')
            target = type.try { |value| is_alias ? Noir::TreeSitter.node_text(value, source).strip : nil }
            if scope == root_scope
              if target && type
                type_alias_targets[type_name] = {target, LibTreeSitter.ts_node_start_byte(type).to_i}
              end
            else
              type_offset = type.try { |value| LibTreeSitter.ts_node_start_byte(value).to_i } || LibTreeSitter.ts_node_start_byte(node).to_i
              offset = LibTreeSitter.ts_node_end_byte(node).to_i
              local_type_alias_nodes << {type_name, target, scope, type_offset, offset}
            end
          end
        when "call_expression"
          function = Noir::TreeSitter.field(node, "function") || next
          next unless Noir::TreeSitter.node_type(function) == "selector_expression"
          operand = Noir::TreeSitter.field(function, "operand") || next
          field = Noir::TreeSitter.field(function, "field") || next
          next unless Noir::TreeSitter.node_type(operand) == "identifier"
          next unless Noir::TreeSitter.node_text(field, source).in?("Handle", "HandleFunc")
          name = Noir::TreeSitter.node_text(operand, source)
          call_offset = LibTreeSitter.ts_node_start_byte(node).to_i
          if http_aliases.includes?(name)
            receiver_candidates << {name, call_offset}
          else
            receiver_names << name
          end
        when "short_var_declaration", "assignment_statement", "var_spec"
          assignment_nodes << node
          left = Noir::TreeSitter.field(node, "left")
          right = Noir::TreeSitter.field(node, "right")
          if Noir::TreeSitter.node_type(node) == "var_spec"
            left = Noir::TreeSitter.field(node, "name")
            right = Noir::TreeSitter.field(node, "value")
          end
          next unless left && right
          left_names = [] of LibTreeSitter::TSNode
          if Noir::TreeSitter.node_type(left) == "identifier"
            left_names << left
          else
            Noir::TreeSitter.each_named_child(left) do |name|
              left_names << name if Noir::TreeSitter.node_type(name) == "identifier"
            end
          end
          right_values = [] of LibTreeSitter::TSNode
          if Noir::TreeSitter.node_type(right) == "expression_list"
            Noir::TreeSitter.each_named_child(right) { |value| right_values << value }
          else
            right_values << right
          end
          left_names.each_with_index do |target, index|
            value = right_values[index]?
            if value && Noir::TreeSitter.node_type(value) == "unary_expression"
              operator = Noir::TreeSitter.field(value, "operator")
              next unless operator && Noir::TreeSitter.node_text(operator, source) == "*"
              value = Noir::TreeSitter.field(value, "operand")
            end
            next unless value && Noir::TreeSitter.node_type(value) == "identifier"
            target_name = Noir::TreeSitter.node_text(target, source)
            source_name = Noir::TreeSitter.node_text(value, source)
            (alias_sources[target_name] ||= [] of String) << source_name
          end
        end
      end

      mux_type_aliases = collect_serve_mux_type_aliases(type_alias_targets, http_aliases, shadows, external_serve_mux_type_aliases)
      local_type_aliases = Hash(String, Array(ServeMuxTypeBinding)).new
      # Resolve local types in source order so aliases can refer to earlier
      # declarations while nested scopes can shadow their parents.
      local_type_alias_nodes.each do |name, target, scope, type_offset, offset|
        is_mux = target ? serve_mux_type_name?(target, http_aliases, mux_type_aliases, shadows, local_type_aliases, type_offset) : false
        (local_type_aliases[name] ||= [] of ServeMuxTypeBinding) << {scope, offset, is_mux}
      end
      # Parameter types are resolved before the function body, where local
      # type declarations can shadow a package alias.
      parameter_type_shadows = Hash(String, Array(GoNameShadow)).new
      parameter_nodes.each do |node|
        collect_serve_mux_param(node, source, http_aliases, mux_type_aliases, parameter_type_shadows, local_type_aliases, params)
      end

      receiver_candidates.each do |name, offset|
        receiver_names << name if go_name_shadowed_at?(shadows, name, offset)
      end
      pending = receiver_names.to_a
      while target = pending.pop?
        alias_sources[target]?.try do |sources|
          sources.each do |source_name|
            next if receiver_names.includes?(source_name)
            receiver_names << source_name
            pending << source_name
          end
        end
      end

      vars = Hash(String, Array(Tuple(Range(Int32, Int32), Int32, Bool))).new
      external_serve_mux_vars.each do |name|
        (vars[name] ||= [] of Tuple(Range(Int32, Int32), Int32, Bool)) << {root_scope, root_scope.begin, true}
      end
      # A function parameter can shadow a package mux even when its type is
      # unknown. Seed that scope before assignments so `mux = fake` updates
      # the local binding instead of the package-level mux.
      parameter_nodes.each do |node|
        name = Noir::TreeSitter.field(node, "name") || next
        names = [] of LibTreeSitter::TSNode
        if Noir::TreeSitter.node_type(name) == "identifier"
          names << name
        else
          Noir::TreeSitter.each_named_child(name) { |child| names << child if Noir::TreeSitter.node_type(child) == "identifier" }
        end
        scope = serve_mux_scope(node, root)
        offset = LibTreeSitter.ts_node_end_byte(node).to_i
        names.each do |name_node|
          name = Noir::TreeSitter.node_text(name_node, source)
          next unless external_serve_mux_vars.includes?(name)
          row = Noir::TreeSitter.node_start_row(node)
          is_mux = params[name]?.try(&.any?(&.includes?(row))) || false
          (vars[name] ||= [] of Tuple(Range(Int32, Int32), Int32, Bool)) << {scope, offset, is_mux}
        end
      end
      assignment_nodes.each do |node|
        collect_serve_mux_assignment(node, root, source, http_aliases, mux_type_aliases, local_type_aliases, receiver_names, vars, params, shadows)
      end
      # Constants and local types can shadow a package mux without producing
      # an assignment binding. Mask those names unless a local variable or
      # parameter binding was already collected for the same scope.
      external_serve_mux_vars.each do |name|
        shadows[name]?.try do |name_shadows|
          name_shadows.each do |scope, offset|
            next if scope == root_scope
            local_binding = vars[name]?.try(&.any? { |binding| binding[0] == scope && binding[1] <= offset }) || false
            next if local_binding
            (vars[name] ||= [] of Tuple(Range(Int32, Int32), Int32, Bool)) << {scope, offset, false}
          end
        end
      end
      {shadows: shadows, params: params, vars: vars, type_aliases: mux_type_aliases}
    end

    private def collect_serve_mux_type_aliases(targets : Hash(String, Tuple(String, Int32)),
                                               http_aliases : Set(String),
                                               shadows : Hash(String, Array(GoNameShadow)),
                                               external_type_aliases : Set(String) = Set(String).new) : Set(String)
      aliases = external_type_aliases.dup
      return aliases if targets.empty?

      no_local_type_aliases = Hash(String, Array(ServeMuxTypeBinding)).new
      # For the common small case, repeated scans avoid the dependency map
      # allocations. Long chains use reverse dependencies so each alias is
      # revisited only when its target has been resolved.
      if targets.size <= 16
        changed = true
        while changed
          changed = false
          targets.each do |name, (target, offset)|
            next if aliases.includes?(name)
            next unless serve_mux_type_name?(target, http_aliases, aliases, shadows, no_local_type_aliases, offset)
            aliases << name
            changed = true
          end
        end
        return aliases
      end

      dependents = Hash(String, Array(String)).new
      pending = [] of String
      targets.each do |name, (target, offset)|
        next if aliases.includes?(name)
        if serve_mux_type_name?(target, http_aliases, aliases, shadows, no_local_type_aliases, offset)
          aliases << name
          pending << name
          next
        end

        dependency = target.gsub(/[()\s]/, "")
        dependency = dependency.lchop('*') if dependency.starts_with?('*')
        next if dependency.starts_with?('*') || dependency.includes?('.') || !targets.has_key?(dependency)
        (dependents[dependency] ||= [] of String) << name
      end
      return aliases if dependents.empty?

      cursor = 0
      while cursor < pending.size
        resolved_name = pending[cursor]
        cursor += 1
        dependents[resolved_name]?.try do |dependent_names|
          dependent_names.each do |name|
            next if aliases.includes?(name)
            target, offset = targets[name]
            next unless serve_mux_type_name?(target, http_aliases, aliases, shadows, no_local_type_aliases, offset)
            aliases << name
            pending << name
          end
        end
      end
      aliases
    end

    private def serve_mux_type_name?(type_name : String,
                                     http_aliases : Set(String),
                                     type_aliases : Set(String),
                                     shadows : Hash(String, Array(GoNameShadow)),
                                     local_type_aliases : Hash(String, Array(ServeMuxTypeBinding)),
                                     position : Int32) : Bool
      name = type_name.gsub(/[()\s]/, "")
      pointer = name.starts_with?('*')
      name = name.lchop('*') if pointer
      return false if name.starts_with?('*')
      if name.ends_with?(".ServeMux")
        net_http_alias_at?(name.rchop(".ServeMux"), http_aliases, shadows, position)
      else
        if binding = serve_mux_type_alias_binding_at(local_type_aliases, name, position)
          binding[2]
        elsif type_aliases.includes?(name)
          true
        elsif name == "ServeMux"
          net_http_dot_symbol_at?("ServeMux", http_aliases, shadows, position)
        else
          false
        end
      end
    end

    private def serve_mux_type_alias_binding_at(aliases : Hash(String, Array(ServeMuxTypeBinding)), name : String, position : Int32) : ServeMuxTypeBinding?
      bindings = aliases[name]?
      return unless bindings

      best = nil.as(ServeMuxTypeBinding?)
      best_scope_size = Int32::MAX
      bindings.each do |binding|
        scope, offset, _ = binding
        next unless offset <= position && scope.includes?(position)
        scope_size = scope.end - scope.begin
        replace = scope_size < best_scope_size
        if !replace && scope_size == best_scope_size
          if current = best
            replace = offset > current[1]
          end
        end
        if replace
          best = binding
          best_scope_size = scope_size
        end
      end
      best
    end

    private def serve_mux_var_at?(vars : Hash(String, Array(Tuple(Range(Int32, Int32), Int32, Bool))), name : String, position : Int32) : Bool
      serve_mux_binding_at(vars, name, position).try(&.[2]) || false
    end

    private def serve_mux_binding_scope(vars : Hash(String, Array(Tuple(Range(Int32, Int32), Int32, Bool))), name : String, position : Int32) : Range(Int32, Int32)?
      serve_mux_binding_at(vars, name, position).try(&.[0])
    end

    private def serve_mux_binding_at(vars : Hash(String, Array(Tuple(Range(Int32, Int32), Int32, Bool))), name : String, position : Int32) : Tuple(Range(Int32, Int32), Int32, Bool)?
      bindings = vars[name]?
      return unless bindings

      best = nil.as(Tuple(Range(Int32, Int32), Int32, Bool)?)
      best_scope_size = Int32::MAX
      bindings.each do |binding|
        scope, offset, _ = binding
        next unless offset <= position && scope.includes?(position)
        scope_size = scope.end - scope.begin
        replace = scope_size < best_scope_size
        if !replace && scope_size == best_scope_size
          if current = best
            replace = offset > current[1]
          end
        end
        if replace
          best = binding
          best_scope_size = scope_size
        end
      end
      best
    end

    private def serve_mux_scope(node : LibTreeSitter::TSNode, root : LibTreeSitter::TSNode) : Range(Int32, Int32)
      current = node
      while parent = Noir::TreeSitter.parent(current)
        if Noir::TreeSitter.node_type(parent) == "block"
          return LibTreeSitter.ts_node_start_byte(parent).to_i...LibTreeSitter.ts_node_end_byte(parent).to_i
        elsif Noir::TreeSitter.node_type(parent).in?("if_statement", "for_statement", "expression_switch_statement", "type_switch_statement")
          # A declaration in a control statement's init clause lives through
          # that statement, not the surrounding function block.
          return LibTreeSitter.ts_node_start_byte(parent).to_i...LibTreeSitter.ts_node_end_byte(parent).to_i
        elsif Noir::TreeSitter.node_type(parent).in?("function_declaration", "method_declaration", "func_literal")
          return LibTreeSitter.ts_node_start_byte(parent).to_i...LibTreeSitter.ts_node_end_byte(parent).to_i
        end
        current = parent
      end
      LibTreeSitter.ts_node_start_byte(root).to_i...LibTreeSitter.ts_node_end_byte(root).to_i
    end

    # `func (s *S) RegisterRoutes(mux *http.ServeMux)`: the caller's mux,
    # tracked only inside the function that declares the parameter. This runs
    # during the ServeMux binding scan so parameter discovery shares its tree walk.
    private def collect_serve_mux_param(node : LibTreeSitter::TSNode,
                                        source : String,
                                        http_aliases : Set(String),
                                        type_aliases : Set(String),
                                        shadows : Hash(String, Array(GoNameShadow)),
                                        local_type_aliases : Hash(String, Array(ServeMuxTypeBinding)),
                                        params : Hash(String, Array(Range(Int32, Int32))))
      return unless type = Noir::TreeSitter.field(node, "type")
      type_name = Noir::TreeSitter.node_text(type, source)
      type_offset = LibTreeSitter.ts_node_start_byte(type).to_i
      return unless serve_mux_type_name?(type_name, http_aliases, type_aliases, shadows, local_type_aliases, type_offset)
      return unless (list = Noir::TreeSitter.parent(node)) && (fn = Noir::TreeSitter.parent(list))
      rows = Noir::TreeSitter.node_start_row(fn)..Noir::TreeSitter.node_end_row(fn)
      Noir::TreeSitter.each_named_child(node) do |child|
        next unless Noir::TreeSitter.node_type(child) == "identifier"
        (params[Noir::TreeSitter.node_text(child, source)] ||= [] of Range(Int32, Int32)) << rows
      end
    end

    private def collect_serve_mux_assignment(node : LibTreeSitter::TSNode,
                                             root : LibTreeSitter::TSNode,
                                             source : String,
                                             http_aliases : Set(String),
                                             type_aliases : Set(String),
                                             local_type_aliases : Hash(String, Array(ServeMuxTypeBinding)),
                                             receiver_names : Set(String),
                                             vars : Hash(String, Array(Tuple(Range(Int32, Int32), Int32, Bool))),
                                             params : Hash(String, Array(Range(Int32, Int32))),
                                             shadows : Hash(String, Array(GoNameShadow)))
      left = Noir::TreeSitter.field(node, "left")
      right = Noir::TreeSitter.field(node, "right")
      type = nil.as(LibTreeSitter::TSNode?)
      if Noir::TreeSitter.node_type(node) == "var_spec"
        left = Noir::TreeSitter.field(node, "name")
        right = Noir::TreeSitter.field(node, "value")
        type = Noir::TreeSitter.field(node, "type")
      end
      return unless left

      name_nodes = [] of LibTreeSitter::TSNode
      if Noir::TreeSitter.node_type(left) == "identifier"
        name_nodes << left
      else
        Noir::TreeSitter.each_named_child(left) do |c|
          name_nodes << c if Noir::TreeSitter.node_type(c) == "identifier"
        end
      end
      return if name_nodes.empty?

      values = [] of LibTreeSitter::TSNode
      if right
        if Noir::TreeSitter.node_type(right) == "expression_list"
          Noir::TreeSitter.each_named_child(right) { |child| values << child }
        else
          values << right
        end
      end

      offset = LibTreeSitter.ts_node_start_byte(node).to_i
      name_nodes.each_with_index do |name_node, index|
        name = Noir::TreeSitter.node_text(name_node, source)
        next unless receiver_names.includes?(name)
        scope = if Noir::TreeSitter.node_type(node) == "assignment_statement"
                  serve_mux_binding_scope(vars, name, offset) || next
                else
                  serve_mux_scope(node, root)
                end
        value = values[index]?
        is_mux = (value ? serve_mux_rhs?(value, source, http_aliases, type_aliases, local_type_aliases, vars, params, shadows) : false) || (type ? serve_mux_type?(type, source, http_aliases, type_aliases, local_type_aliases, shadows) : false)
        (vars[name] ||= [] of Tuple(Range(Int32, Int32), Int32, Bool)) << {scope, offset, is_mux}
      end
    end

    private def serve_mux_type?(type : LibTreeSitter::TSNode,
                                source : String,
                                http_aliases : Set(String),
                                type_aliases : Set(String),
                                local_type_aliases : Hash(String, Array(ServeMuxTypeBinding)),
                                shadows : Hash(String, Array(GoNameShadow))) : Bool
      type_name = Noir::TreeSitter.node_text(type, source)
      offset = LibTreeSitter.ts_node_start_byte(type).to_i
      serve_mux_type_name?(type_name, http_aliases, type_aliases, shadows, local_type_aliases, offset)
    end

    private def serve_mux_rhs?(node : LibTreeSitter::TSNode,
                               source : String,
                               http_aliases : Set(String),
                               type_aliases : Set(String),
                               local_type_aliases : Hash(String, Array(ServeMuxTypeBinding)),
                               vars : Hash(String, Array(Tuple(Range(Int32, Int32), Int32, Bool))),
                               params : Hash(String, Array(Range(Int32, Int32))),
                               shadows : Hash(String, Array(GoNameShadow))) : Bool
      actual = node
      if Noir::TreeSitter.node_type(node) == "expression_list"
        actual = Noir::TreeSitter.first_named_child(node) || node
      end
      if Noir::TreeSitter.node_type(actual) == "unary_expression"
        operator = Noir::TreeSitter.field(actual, "operator")
        if operator && Noir::TreeSitter.node_text(operator, source) == "*"
          actual = Noir::TreeSitter.field(actual, "operand") || return false
        end
      end

      if Noir::TreeSitter.node_type(actual) == "identifier"
        name = Noir::TreeSitter.node_text(actual, source)
        position = LibTreeSitter.ts_node_start_byte(actual).to_i
        if binding = serve_mux_binding_at(vars, name, position)
          return binding[2]
        end
        row = Noir::TreeSitter.node_start_row(actual)
        return params[name]?.try(&.any?(&.includes?(row))) || false
      end

      # http.NewServeMux() or alias.NewServeMux()
      offset = LibTreeSitter.ts_node_start_byte(actual).to_i
      if Noir::TreeSitter.node_type(actual) == "call_expression"
        if fn = Noir::TreeSitter.field(actual, "function")
          if Noir::TreeSitter.node_type(fn) == "identifier"
            function_name = Noir::TreeSitter.node_text(fn, source)
            if function_name == "new" && !go_name_shadowed_at?(shadows, function_name, offset)
              if arguments = Noir::TreeSitter.field(actual, "arguments")
                type = Noir::TreeSitter.first_named_child(arguments)
                if type
                  type_name = Noir::TreeSitter.node_text(type, source)
                  unless type_name.gsub(/[()\s]/, "").starts_with?('*')
                    return true if serve_mux_type_name?(type_name, http_aliases, type_aliases, shadows, local_type_aliases, offset)
                  end
                end
              end
            end
            return true if function_name == "NewServeMux" && net_http_dot_symbol_at?("NewServeMux", http_aliases, shadows, offset)
          elsif Noir::TreeSitter.node_type(fn) == "selector_expression"
            operand = Noir::TreeSitter.field(fn, "operand")
            field = Noir::TreeSitter.field(fn, "field")
            if operand && field &&
               Noir::TreeSitter.node_type(operand) == "identifier" &&
               net_http_alias_at?(Noir::TreeSitter.node_text(operand, source), http_aliases, shadows, offset) &&
               Noir::TreeSitter.node_text(field, source) == "NewServeMux"
              return true
            end
          end
        end
      end

      # &http.ServeMux{}  or http.ServeMux{}  (or alias)
      txt = Noir::TreeSitter.node_text(actual, source)
      type_patterns = [] of String
      http_aliases.each do |a|
        shadowed = a.empty? ? go_name_shadowed_at?(shadows, "ServeMux", offset) : go_name_shadowed_at?(shadows, a, offset)
        next if shadowed
        type_patterns << (a.empty? ? "ServeMux" : "#{Regex.escape(a)}\\.ServeMux")
      end
      type_aliases.each do |name|
        next unless serve_mux_type_name?(name, http_aliases, type_aliases, shadows, local_type_aliases, offset)
        type_patterns << Regex.escape(name)
      end
      local_type_aliases.each_key do |name|
        next if type_aliases.includes?(name)
        binding = serve_mux_type_alias_binding_at(local_type_aliases, name, offset)
        next unless binding && binding[2]
        type_patterns << Regex.escape(name)
      end
      return true if !type_patterns.empty? && txt.matches?(/\A\s*&?\s*(?:#{type_patterns.join("|")})\s*\{/)

      false
    end

    # Decodes a call that looks like `<recv>.HandleFunc("/p", h)` or
    # `<recv>.Handle("/p", h)` when recv is either a net/http alias or a
    # tracked serve-mux variable. Also peels one level of `NewServeMux().HandleFunc`
    # for the inline-creation pattern.
    private def decode_net_http_registration(call : LibTreeSitter::TSNode,
                                             source : String,
                                             http_aliases : Set(String),
                                             serve_mux_vars : Hash(String, Array(Tuple(Range(Int32, Int32), Int32, Bool))),
                                             serve_mux_params : Hash(String, Array(Range(Int32, Int32))),
                                             string_values : Hash(String, String),
                                             shadows : Hash(String, Array(GoNameShadow)),
                                             local_functions : Hash(String, LibTreeSitter::TSNode),
                                             local_methods : Hash(String, LibTreeSitter::TSNode),
                                             external_functions : Hash(String, Noir::GoCalleeExtractor::FunctionBody),
                                             external_methods : Hash(String, Array(Noir::GoCalleeExtractor::FunctionBody)),
                                             router_fields : Set(String),
                                             & : Route -> Nil)
      router_name : String? = nil
      function = Noir::TreeSitter.field(call, "function") || return
      call_offset = LibTreeSitter.ts_node_start_byte(call).to_i
      method_name = case Noir::TreeSitter.node_type(function)
                    when "identifier"
                      # `import . "net/http"` exposes these functions
                      # unqualified; both register on DefaultServeMux.
                      name = Noir::TreeSitter.node_text(function, source)
                      return unless net_http_dot_symbol_at?(name, http_aliases, shadows, call_offset)
                      router_name = "http"
                      name
                    when "selector_expression"
                      operand = Noir::TreeSitter.field(function, "operand") || return
                      field = Noir::TreeSitter.field(function, "field") || return
                      name = Noir::TreeSitter.node_text(field, source)
                      case Noir::TreeSitter.node_type(operand)
                      when "identifier"
                        receiver = Noir::TreeSitter.node_text(operand, source)
                        if receiver == "DefaultServeMux" && net_http_dot_symbol_at?(receiver, http_aliases, shadows, call_offset)
                          # The dot-import spelling refers to the same default
                          # mux as unqualified Handle/HandleFunc calls.
                          router_name = "http"
                        elsif net_http_alias_at?(receiver, http_aliases, shadows, call_offset) || serve_mux_var_at?(serve_mux_vars, receiver, call_offset) ||
                              serve_mux_params[receiver]?.try(&.any?(&.includes?(Noir::TreeSitter.node_start_row(call))))
                          router_name = receiver
                        else
                          return
                        end
                      when "selector_expression"
                        # `s.mux.HandleFunc(...)`: a field the package declares as a
                        # ServeMux (see `GoEngine#package_router_fields`).
                        field_name = Noir::TreeSitter.field(operand, "field").try { |f| Noir::TreeSitter.node_text(f, source) }
                        return unless field_name && router_fields.includes?(field_name)
                        router_name = Noir::TreeSitter.node_text(operand, source)
                      when "call_expression"
                        # http.NewServeMux().HandleFunc — accept only when the New call
                        # is on a known net/http import.
                        if fn2 = Noir::TreeSitter.field(operand, "function")
                          if Noir::TreeSitter.node_type(fn2) == "selector_expression"
                            op2 = Noir::TreeSitter.field(fn2, "operand")
                            fld2 = Noir::TreeSitter.field(fn2, "field")
                            if op2 && fld2 &&
                               Noir::TreeSitter.node_type(op2) == "identifier" &&
                               net_http_alias_at?(Noir::TreeSitter.node_text(op2, source), http_aliases, shadows, LibTreeSitter.ts_node_start_byte(operand).to_i) &&
                               Noir::TreeSitter.node_text(fld2, source) == "NewServeMux"
                              router_name = Noir::TreeSitter.node_text(op2, source)
                            end
                          end
                        end
                        return unless router_name
                      else
                        return
                      end
                      name
                    else
                      return
                    end
      return unless method_name == "HandleFunc" || method_name == "Handle"

      args = Noir::TreeSitter.field(call, "arguments")
      return unless args

      raw_path : String? = nil
      unread = false
      handler_text = ""
      handler_node : LibTreeSitter::TSNode? = nil
      Noir::TreeSitter.each_named_arg(args) do |arg|
        if raw_path.nil?
          if s = route_path_text(arg, source, string_values)
            raw_path = s
            unread = unread_base?(arg, source, string_values)
          elsif Noir::TreeSitter.node_type(arg) == "interpreted_string_literal" || Noir::TreeSitter.node_type(arg) == "raw_string_literal"
            raw_path = decode_string_literal(arg, source)
          end
        elsif handler_text.empty?
          handler_text = Noir::TreeSitter.node_text(arg, source)
          handler_node = arg
        end
      end

      return unless raw_path
      return if handler_text.empty?

      row = Noir::TreeSitter.node_start_row(call)

      # Support Go 1.22+ "METHOD /path" registration pattern.
      # Go uses an exact, case-sensitive method token here. Treating a
      # lowercase token as its uppercase spelling can invent a standard
      # endpoint, while treating an unknown uppercase token as a host
      # pattern fans it out to unrelated methods.
      verb = "ANY"
      path = raw_path
      method_pattern = false
      if m = raw_path.match(/\A([^\s]+)\s+(\S.*)\z/)
        candidate_verb = m[1]
        candidate_path = m[2]
        if candidate_verb.matches?(HTTP_METHOD_TOKEN_RE) && candidate_path.matches?(/\A\S+\z/)
          verb = candidate_verb
          path = candidate_path
          method_pattern = true
        end
      end

      # Go 1.22 host pattern (`api.example.com/v1/status`): the route is
      # the path after the host.
      if !path.starts_with?('/') && (slash = path.index('/')) && path[0, slash].matches?(NET_HTTP_HOST_RE)
        path = path[slash..]
      end
      return unless path.starts_with?("/") || path.starts_with?("{$}")
      path = "/#{path}" unless path.starts_with?("/")
      path = normalize_net_http_pattern_path(path)

      # `mux.Handle("/x", httphandler.GET(h, nil))`: a wrapper named for one
      # verb serves only that verb (see `verb_wrapper`).
      verb = verb_wrapper(handler_node, source) || verb if verb == "ANY"

      if verb != "ANY"
        yield Route.new(router_name, verb, path, raw_path, handler_text, row, offset: LibTreeSitter.ts_node_end_byte(call).to_i, prefix_unresolved: unread)
        # Go 1.22 ServeMux GET patterns also match HEAD. Keep this tied to
        # the registration pattern; a handler wrapper named GET is explicit.
        if method_pattern && verb == "GET"
          yield Route.new(router_name, "HEAD", path, raw_path, handler_text, row, offset: LibTreeSitter.ts_node_end_byte(call).to_i, prefix_unresolved: unread)
        end
        return
      end

      # For classic (verb == "ANY") registrations, inspect the handler body
      # to detect manual dispatch on r.Method (if r.Method == "QUERY",
      # switch r.Method { case http.MethodQuery: ... }, etc.).
      methods = [] of String
      if h_node = handler_node
        if body_node = find_handler_body_node(h_node, source, local_functions, local_methods)
          methods = extract_methods_from_handler_body(body_node, source)
        elsif Noir::TreeSitter.node_type(h_node) == "identifier"
          fn_name = Noir::TreeSitter.node_text(h_node, source)
          if ext_fn = external_functions[fn_name]?
            Noir::TreeSitter.parse_go(ext_fn.source) do |fn_root|
              methods = extract_methods_from_handler_body(fn_root, ext_fn.source)
            end
          end
        elsif Noir::TreeSitter.node_type(h_node) == "selector_expression"
          if field_node = Noir::TreeSitter.field(h_node, "field")
            m_name = Noir::TreeSitter.node_text(field_node, source)
            if ext_methods = external_methods[m_name]?
              ext_methods.each do |ext_m|
                Noir::TreeSitter.parse_go(ext_m.source) do |m_root|
                  methods.concat(extract_methods_from_handler_body(m_root, ext_m.source))
                end
              end
              methods.uniq!
            end
          end
        end
      end

      # A lone OPTIONS mention is almost always a CORS-preflight early
      # return (`if r.Method == http.MethodOptions { return }`) guarding an
      # otherwise method-agnostic handler — keep the ANY fan-out instead of
      # narrowing the surface to OPTIONS.
      if methods.empty? || methods == ["OPTIONS"]
        yield Route.new(router_name, "ANY", path, raw_path, handler_text, row, offset: LibTreeSitter.ts_node_end_byte(call).to_i, prefix_unresolved: unread)
      else
        methods.each do |discovered_verb|
          yield Route.new(router_name, discovered_verb, path, raw_path, handler_text, row, offset: LibTreeSitter.ts_node_end_byte(call).to_i, prefix_unresolved: unread)
        end
      end
    end

    # A handler wrapper of an HTTP helper package (or this one) named for
    # one verb, whose first argument is a handler and whose fallback, if
    # any, is `nil`: `httphandler.GET(httphandler.Func(h), nil)`. With a
    # fallback the other verbs reach that handler, and `cache.GET(key)` or
    # `metrics.POST("x")` is not a handler at all, so those stay ANY.
    # Infer the behavior from the wrapper name alone.
    VERB_WRAPPER_PACKAGE = /http|handler|route|web|server|api|mux/i
    HANDLER_ARG_TYPES    = Set{"identifier", "selector_expression", "func_literal", "call_expression"}

    private def verb_wrapper(handler_node : LibTreeSitter::TSNode?, source : String) : String?
      call = handler_node || return
      return unless Noir::TreeSitter.node_type(call) == "call_expression"
      fn = Noir::TreeSitter.field(call, "function") || return
      leaf = fn
      if Noir::TreeSitter.node_type(fn) == "selector_expression"
        qualifier = Noir::TreeSitter.field(fn, "operand").try { |operand| Noir::TreeSitter.node_text(operand, source) } || ""
        return unless qualifier.matches?(VERB_WRAPPER_PACKAGE)
        leaf = Noir::TreeSitter.field(fn, "field") || return
      end
      name = Noir::TreeSitter.node_text(leaf, source)
      return unless ANY_FAN_OUT_VERBS.includes?(name) || name == "QUERY"
      args = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.field(call, "arguments").try { |list| Noir::TreeSitter.each_named_arg(list) { |arg| args << arg } }
      return if args.empty? || args.size > 2
      return unless HANDLER_ARG_TYPES.includes?(Noir::TreeSitter.node_type(args[0]))
      return if (fallback = args[1]?) && Noir::TreeSitter.node_text(fallback, source) != "nil"
      name
    end

    private def find_handler_body_node(handler_node : LibTreeSitter::TSNode,
                                       source : String,
                                       local_functions : Hash(String, LibTreeSitter::TSNode),
                                       local_methods : Hash(String, LibTreeSitter::TSNode)) : LibTreeSitter::TSNode?
      actual = handler_node

      # Peel wrapper calls like http.HandlerFunc(...) or middleware(...)
      while Noir::TreeSitter.node_type(actual) == "call_expression"
        if args = Noir::TreeSitter.field(actual, "arguments")
          inner = nil
          Noir::TreeSitter.each_named_arg(args) do |arg|
            inner = arg
          end
          break unless inner
          actual = inner
        else
          break
        end
      end

      case Noir::TreeSitter.node_type(actual)
      when "func_literal"
        Noir::TreeSitter.field(actual, "body") || actual
      when "identifier"
        name = Noir::TreeSitter.node_text(actual, source)
        if fn_node = local_functions[name]?
          Noir::TreeSitter.field(fn_node, "body") || fn_node
        end
      when "selector_expression"
        if field = Noir::TreeSitter.field(actual, "field")
          name = Noir::TreeSitter.node_text(field, source)
          if m_node = local_methods[name]?
            Noir::TreeSitter.field(m_node, "body") || m_node
          end
        end
      end
    end

    private def extract_methods_from_handler_body(body_node : LibTreeSitter::TSNode, source : String) : Array(String)
      methods = [] of String
      method_vars = Set(String).new

      # First pass: find any local variables assigned from *.Method (e.g. `m := r.Method` or `method = r.Method`)
      Noir::TreeSitter.walk(body_node) do |node|
        case Noir::TreeSitter.go_node_type(node)
        when "short_var_declaration", "assignment_statement", "var_spec"
          left = Noir::TreeSitter.field(node, "left")
          right = Noir::TreeSitter.field(node, "right")
          if Noir::TreeSitter.node_type(node) == "var_spec"
            left = Noir::TreeSitter.field(node, "name")
            right = Noir::TreeSitter.field(node, "value")
          end
          if left && right && request_method_node?(right, source)
            var_name = Noir::TreeSitter.node_text(left, source)
            method_vars << var_name unless var_name.empty?
          end
        end
      end

      # Second pass: look for `==`, `!=` comparisons and `switch` statements
      Noir::TreeSitter.walk(body_node) do |node|
        case Noir::TreeSitter.go_node_type(node)
        when "binary_expression"
          op = Noir::TreeSitter.field(node, "operator")
          next unless op
          op_text = Noir::TreeSitter.node_text(op, source)
          next unless op_text == "==" || op_text == "!="

          left = Noir::TreeSitter.field(node, "left")
          right = Noir::TreeSitter.field(node, "right")
          next unless left && right

          if request_method_node?(left, source, method_vars)
            if verb = decode_http_method_node(right, source)
              methods << verb
            end
          elsif request_method_node?(right, source, method_vars)
            if verb = decode_http_method_node(left, source)
              methods << verb
            end
          end
        when "expression_switch_statement"
          val = Noir::TreeSitter.field(node, "value")
          if val && request_method_node?(val, source, method_vars)
            Noir::TreeSitter.each_named_child(node) do |case_node|
              case Noir::TreeSitter.node_type(case_node)
              when "expression_case"
                if val_list = Noir::TreeSitter.field(case_node, "value")
                  if Noir::TreeSitter.node_type(val_list) == "expression_list"
                    Noir::TreeSitter.each_named_child(val_list) do |expr|
                      if verb = decode_http_method_node(expr, source)
                        methods << verb
                      end
                    end
                  elsif verb = decode_http_method_node(val_list, source)
                    methods << verb
                  end
                else
                  Noir::TreeSitter.each_named_child(case_node) do |child|
                    if Noir::TreeSitter.node_type(child) == "expression_list"
                      Noir::TreeSitter.each_named_child(child) do |expr|
                        if verb = decode_http_method_node(expr, source)
                          methods << verb
                        end
                      end
                    elsif verb = decode_http_method_node(child, source)
                      methods << verb
                    end
                  end
                end
              end
            end
          end
        end
      end

      methods.uniq
    end

    private def request_method_node?(node : LibTreeSitter::TSNode,
                                     source : String,
                                     method_vars : Set(String) = Set(String).new) : Bool
      case Noir::TreeSitter.node_type(node)
      when "selector_expression"
        if field = Noir::TreeSitter.field(node, "field")
          Noir::TreeSitter.node_text(field, source) == "Method"
        else
          false
        end
      when "identifier"
        name = Noir::TreeSitter.node_text(node, source)
        method_vars.includes?(name) || name == "method" || name == "reqMethod"
      else
        false
      end
    end

    private def decode_http_method_node(node : LibTreeSitter::TSNode, source : String) : String?
      verb = decode_method_token(node, source)
      return verb if !verb.empty? && ALLOWED_HTTP_METHODS.includes?(verb)

      nil
    end

    # Go 1.22 ServeMux uses `{$}` as a special end-of-path wildcard.
    # `GET /{$}` matches exactly `/`, not a literal `/{ $ }` endpoint.
    private def normalize_net_http_pattern_path(path : String) : String
      return path unless path.ends_with?("{$}")

      normalized = path[0, path.size - "{$}".size]
      normalized.empty? ? "/" : normalized
    end
  end
end
