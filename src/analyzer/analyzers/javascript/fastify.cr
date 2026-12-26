require "../../engines/javascript_engine"
require "../../../miniparsers/js_callee_extractor"
require "../../../miniparsers/js_route_extractor"
require "../../../miniparsers/js_handler_resolver"
require "../../../utils/url_path"
require "../../../utils/js_literal_scanner"
require "./express/router_mount_scanner"
require "../../../ext/tree_sitter/tree_sitter"
require "../../../miniparsers/extraction_result_cache"
require "../../../miniparsers/fastify_contract_extractor"
require "../../../miniparsers/fastify_plugin_encapsulation"

module Analyzer::Javascript
  class Fastify < JavascriptEngine
    analyzer_for "js_fastify"

    private alias Contract = Noir::FastifyContractExtractor

    PACKAGE_MARKERS = ["\"fastify\"", "\"@fastify/", "\"fastify-plugin\"", "\"@platformatic/"]

    def analyze
      result = [] of Endpoint
      static_dirs = [] of Hash(String, String)
      include_callee = callees_needed?
      has_query_method = has_query_http_method?

      # `@fastify/autoload` derives each route file's prefix from its
      # directory path relative to the autoload `dir` — the standard
      # Fastify project layout (`fastify-cli` scaffolds it, the official
      # `fastify/demo` uses it). A route registered as `app.get('/:id')`
      # inside `routes/api/tasks/index.ts` is actually served at
      # `/api/tasks/:id`. Resolve those directory roots once up front so
      # the per-file pass can prepend the convention-derived prefix.
      autoload_roots = collect_autoload_roots
      # Cross-file `register(require('./x'), { prefix })` prefixes, read back
      # by the shared route extractor through `CodeLocator`.
      RouterMountScanner.new(all_files, @base_paths, base_path, logger, :fastify).scan
      # A sibling Hapi service's plugin module (`server.route({ method,
      # path })`, no import) reads as a Fastify route config; only the
      # closest package.json tells them apart. No package.json: keep it.
      owners = js_package_owners(PACKAGE_MARKERS)
      contracts = Hash(String, FastifyFileFacts).new

      parallel_file_scan do |path|
        next if (package_dir = js_package_dir(path, owners)) && !owners[package_dir]
        # The plugin-prefix, route-config and QUERY passes below read the
        # text with their own regexes; blanking comments keeps lines.
        content = Noir::JSRouteExtractor.strip_js_comments(read_file_content(path))
        next if Noir::JSRouteExtractor.other_shared_extractor_framework?(content, :fastify)
        facts = fastify_file_facts(path, content, include_callee)
        autoload_prefixes = autoload_prefixes_for(path, autoload_roots, content)
        root_sites = Hash(Int32, Int32).new
        parser_endpoints = Noir::JSRouteExtractor.extract_routes(path, content, @is_debug,
          include_callees: include_callee, comments_stripped: true, root_sites: root_sites)
        # "METHOD url" this file already emitted, for the auxiliary passes'
        # de-duplication (a Set: scanning the whole result per route was
        # quadratic).
        recorded = Set(String).new
        schema_by_line = facts.schema_params_by_line
        parser_endpoints.each_with_index do |parsed, index|
          # The shared JS parser emits `.query(` shorthand for any receiver
          # and without the addHttpMethod('QUERY') gate or plugin prefixes.
          # The Fastify-specific pass below owns all QUERY emission (gated
          # shorthand plus explicit route configs), so shared-parser QUERY
          # results would only add phantom or unprefixed duplicates.
          next if parsed.method == "QUERY"

          autoload_prefixes.each do |autoload_prefix|
            endpoint = parsed
            if autoload_prefixes.size > 1
              # One directory autoloaded under several prefixes: each copy
              # gets arrays of its own (the struct copy shares them).
              endpoint.params = parsed.params.dup
              endpoint.tags = parsed.tags.dup
              endpoint.callees = parsed.callees.dup
              endpoint.details = parsed.details
            end
            unless autoload_prefix.empty?
              endpoint.url = Noir::URLPath.join(autoload_prefix, parsed.url)
            end
            # Preserve the precise route line supplied by the shared extractor.
            # Falling back to path-only keeps older behavior if a parser result
            # somehow lacks location metadata.
            if endpoint.details.code_paths.empty?
              endpoint.details = Details.new(PathInfo.new(path))
            end

            # Parse path parameters from the URL path itself
            Noir::URLPath.add_params(endpoint, endpoint.url, Noir::URLPath::COLON_WORD)

            endpoint.details.code_paths.first?.try(&.line).try { |line| schema_by_line.try(&.[line]?) }.try &.each do |param|
              endpoint.push_param(param)
            end

            mode = root_sites[index]?.try { |at| facts.root_modes[at]? || "both" }
            emit_route(result, endpoint, mode)
            recorded << "#{endpoint.method} #{endpoint.url}"
          end
        end

        # Auxiliary pass for `fastify.route({ method, url })` shapes
        # the parser doesn't yet handle (multi-line config objects
        # and the `methods: ['GET','POST']` array form). Skip test
        # stubs (their `.route(` calls aren't registrations) and
        # minified bundles (a multi-MB single line is pure scan cost,
        # never a real config — issue #1903).
        unless Noir::JSRouteExtractor.test_stub_only?(path, content) ||
               Noir::JSRouteExtractor.minified_content?(content)
          contracts[path] = facts unless facts.contract_configs.empty?
          autoload_prefixes.each do |autoload_prefix|
            extract_route_configs(path, content, result, recorded, include_callee, autoload_prefix, facts)
            if has_query_method
              extract_query_shorthand_routes(path, content, result, recorded, include_callee, autoload_prefix, facts)
            end
          end
        end

        collect_static_paths(path, content, static_dirs, :fastify)
      rescue e
        logger.debug "Parser failed for #{path}: #{e.message}, falling back to regex"

        # Fallback to the original regex-based approach if parser fails
        analyze_with_regex(path, result, static_dirs, has_query_method)
      end

      extract_contract_routes(contracts, owners, autoload_roots, result, include_callee) unless contracts.empty?

      # Process static directories to create endpoints for static files
      process_js_static_dirs(static_dirs, result)

      result
    end

    # Markers that a file configures `@fastify/autoload`. Both the scoped
    # package and the legacy bare name are matched so older projects work.
    # Precompiled once — a single PCRE2-JIT scan replaces two naive
    # String#includes? substring scans. Regex.union auto-escapes each
    # literal, so it is provably equivalent to the OR-of-includes? it
    # replaces.
    AUTOLOAD_MARKERS_RE = Regex.union("@fastify/autoload", "fastify-autoload")

    # A directory `@fastify/autoload` registers. `dir_prefix` records the
    # config's `dirNameRoutePrefix` — when it is `false`, subdirectories
    # do NOT contribute a route prefix (a file's own `autoPrefix` export
    # provides the prefix instead).
    # `prefix` is the `options: { prefix: '/api' }` handed to every plugin
    # the root loads. `route_params` records `routeParams: true`, under which
    # a `_id` directory is the `:id` segment.
    record AutoloadRoot, path : String, dir_prefix : Bool, prefix : String = "", route_params : Bool = false

    AUTO_PREFIX_RE = /\bautoPrefix\s*=\s*['"]([^'"]+)['"]/

    record FastifyRouteConfig,
      methods : Array(String),
      url : String,
      line : Int32,
      call_start : Int32,
      body_params : Array(Param),
      callees : Array(Noir::JSCalleeExtractor::Entry),
      # The config's `handler` as written, and the line it starts on.
      handler : Tuple(String, Int32)?,
      # The module declaring the config, when another file registers it.
      file : String? = nil,
      location_file : String? = nil,
      root_mode : String = "both"

    record FastifyQueryCall,
      receiver : String,
      raw_url : String,
      call_start : Int32,
      line : Int32,
      body_params : Array(Param),
      callees : Array(Noir::JSCalleeExtractor::Entry)

    record FastifyFileFacts,
      autoload_roots : Array(AutoloadRoot),
      plugin_ranges : Array(Tuple(Int32, Int32, String)),
      route_configs : Array(FastifyRouteConfig),
      # `route(r)` over an imported table: its local name, and the call's offset.
      route_refs : Array(Tuple(String, Int32)),
      contract_configs : Array(Tuple(Contract::Lookup, FastifyRouteConfig)),
      query_calls : Array(FastifyQueryCall),
      schema_params_by_line : Hash(Int32, Array(Param)),
      # Top-level functions by name with their byte range: a plugin another
      # file registers by name (`register(usersRouter, { prefix })`) carries
      # its prefix on that name.
      function_ranges : Array(Tuple(String, Int32, Int32)),
      root_modes : Hash(Int32, String)

    @@memo = Hash(UInt64, FastifyFileFacts).new
    @@memo_mutex = Mutex.new

    Noir::ExtractionResultCache.register_clearer do
      @@memo_mutex.synchronize { @@memo.clear }
    end

    private def fastify_file_facts(path : String, content : String, include_callee : Bool) : FastifyFileFacts
      key = Noir::ExtractionResultCache.key(content, "fastify_facts", path, include_callee ? "1" : "0")
      Noir::ExtractionResultCache.fetch(@@memo, key, @@memo_mutex) do
        extract_fastify_facts(path, content, include_callee)
      end
    end

    private def extract_fastify_facts(path : String, source : String, include_callees : Bool) : FastifyFileFacts
      autoload_roots = [] of AutoloadRoot
      plugin_ranges = [] of Tuple(Int32, Int32, String)
      route_configs = [] of FastifyRouteConfig
      route_refs = [] of Tuple(String, Int32)
      contract_configs = [] of Tuple(Contract::Lookup, FastifyRouteConfig)
      query_calls = [] of FastifyQueryCall
      schema_params_by_line = Hash(Int32, Array(Param)).new
      function_ranges = [] of Tuple(String, Int32, Int32)
      root_modes = Hash(Int32, String).new

      Noir::TreeSitter.parse_js_family(source, path) do |root|
        declarations = Hash(String, LibTreeSitter::TSNode).new
        collect_top_level_declarations(root, source, declarations)
        declarations.each do |name, decl|
          decl = Noir::TreeSitter.unwrap_expression(decl)
          next unless {"arrow_function", "function_expression", "function_declaration"}.includes?(Noir::TreeSitter.node_type(decl))
          function_ranges << {name, LibTreeSitter.ts_node_start_byte(decl).to_i, LibTreeSitter.ts_node_end_byte(decl).to_i}
        end

        contract_syntax = Contract::Syntax.new(source)
        Noir::TreeSitter.walk(root) do |node|
          next unless Noir::TreeSitter.node_type(node) == "call_expression"

          callee = Noir::TreeSitter.field(node, "function") || next
          callee = Noir::TreeSitter.unwrap_expression(callee)

          method_name = ""
          recv_name = ""
          if Noir::TreeSitter.node_type(callee) == "member_expression"
            if prop = Noir::TreeSitter.field(callee, "property")
              method_name = Noir::TreeSitter.node_text(prop, source)
            end
            if obj = Noir::TreeSitter.field(callee, "object")
              recv_name = Noir::TreeSitter.node_text(Noir::TreeSitter.unwrap_expression(obj), source)
            end
          elsif Noir::TreeSitter.node_type(callee) == "identifier"
            method_name = Noir::TreeSitter.node_text(callee, source)
          end

          args_node = Noir::TreeSitter.field(node, "arguments")
          args = [] of LibTreeSitter::TSNode
          if args_node
            Noir::TreeSitter.each_named_arg(args_node) { |a| args << a }
          end

          case method_name
          when "register"
            # 1. Autoload roots check: { dir: <expr>, dirNameRoutePrefix?: bool }
            args.each do |arg|
              arg_unwrapped = Noir::TreeSitter.unwrap_expression(arg)
              if Noir::TreeSitter.node_type(arg_unwrapped) == "object"
                if dir_prop = extract_prop_value(arg_unwrapped, "dir", source)
                  segments = [] of String
                  Noir::TreeSitter.walk(dir_prop) do |child|
                    case Noir::TreeSitter.node_type(child)
                    when "string", "template_string"
                      if s = decode_string(child, source)
                        segments << s unless s.empty?
                      end
                    end
                  end
                  unless segments.empty?
                    base_dir = File.dirname(Noir::PathScope.expand(path))
                    root_path = Noir::PathScope.expand(File.join([base_dir] + segments))
                    dir_prefix = true
                    if dp = extract_prop_value(arg_unwrapped, "dirNameRoutePrefix", source)
                      dir_prefix = false if Noir::TreeSitter.node_text(dp, source).strip == "false"
                    end
                    options_prefix = extract_prop_value(arg_unwrapped, "options", source)
                      .try { |o| extract_prop_value(o, "prefix", source) }
                      .try { |p| decode_string(p, source) } || ""
                    options_prefix = "/#{options_prefix}" unless options_prefix.empty? || options_prefix.starts_with?('/')
                    route_params = extract_prop_value(arg_unwrapped, "routeParams", source)
                      .try { |rp| Noir::TreeSitter.node_text(rp, source).strip == "true" } || false
                    autoload_root = AutoloadRoot.new(root_path, dir_prefix, options_prefix, route_params)
                    autoload_roots << autoload_root unless autoload_roots.includes?(autoload_root)
                  end
                end
              end
            end

            # 2. Plugin ranges: fastify.register(fn, { prefix: '/x' })
            fn_node = nil.as(LibTreeSitter::TSNode?)
            prefix_val = nil.as(String?)
            args.each do |arg|
              unwrapped = Noir::TreeSitter.unwrap_expression(arg)
              case Noir::TreeSitter.node_type(unwrapped)
              when "arrow_function", "function_expression"
                fn_node = unwrapped
              when "identifier"
                ident = Noir::TreeSitter.node_text(unwrapped, source)
                if decl = declarations[ident]?
                  decl_unwrapped = Noir::TreeSitter.unwrap_expression(decl)
                  if {"arrow_function", "function_expression", "function_declaration"}.includes?(Noir::TreeSitter.node_type(decl_unwrapped))
                    fn_node = decl_unwrapped
                  end
                end
              when "object"
                if p = extract_prop_value(unwrapped, "prefix", source)
                  prefix_val = decode_string(Noir::TreeSitter.unwrap_expression(p), source)
                end
              end
            end

            if fn_node && prefix_val
              body_node = Noir::TreeSitter.field(fn_node, "body") || fn_node
              open_byte = LibTreeSitter.ts_node_start_byte(body_node).to_i
              close_byte = LibTreeSitter.ts_node_end_byte(body_node).to_i
              plugin_ranges << {open_byte, close_byte, prefix_val}
            end
          when "route"
            config_node = args.first?.try { |a| Noir::TreeSitter.unwrap_expression(a) }
            call_start = LibTreeSitter.ts_node_start_byte(node).to_i
            if config_node && Noir::TreeSitter.node_type(config_node) == "object"
              line = Noir::TreeSitter.node_start_row(node) + 1
              if config = route_config(config_node, recv_name, call_start, line, source, path, declarations, include_callees, schema_params_by_line)
                route_configs << config
                root_modes[call_start] = config.root_mode if config.url == "/"
              elsif !recv_name.empty? && (lookup = contract_syntax.lookup(config_node))
                if config = route_config(config_node, recv_name, call_start, line, source, path, declarations, include_callees, schema_params_by_line, contract: true)
                  contract_configs << {lookup, config}
                end
              end
            elsif config_node && Noir::TreeSitter.node_type(config_node) == "identifier"
              # `routes.forEach((route) => fastify.route(route))`,
              # `for (const r of routes) fastify.route(r)`.
              if table = iterated_table(config_node, node, source)
                resolved = resolve_decl_or_expr(table, declarations, source)
                if Noir::TreeSitter.node_type(resolved) == "array"
                  route_table_configs(resolved, recv_name, call_start, source, path, declarations, include_callees, schema_params_by_line, route_configs)
                elsif Noir::TreeSitter.node_type(table) == "identifier"
                  # Bound by an import (`const routes = require('./routes')`).
                  route_refs << {Noir::TreeSitter.node_text(table, source), call_start}
                end
              elsif Noir::TreeSitter.node_type(local = resolve_decl_or_expr(config_node, declarations, source)) == "object"
                # `const opts = { method, url, handler }; fastify.route(opts)`
                route_config(local, recv_name, call_start, Noir::TreeSitter.node_start_row(local) + 1, source, path, declarations, include_callees, schema_params_by_line).try { |rc| route_configs << rc }
              end
            end
          when "query"
            if args.size >= 2
              first_arg = Noir::TreeSitter.unwrap_expression(args[0])
              if raw_url = decode_string(first_arg, source)
                if raw_url.starts_with?('/') || raw_url == "*"
                  unless raw_url.includes?(" ")
                    call_start = LibTreeSitter.ts_node_start_byte(node).to_i
                    line = Noir::TreeSitter.node_start_row(node) + 1

                    body_params = [] of Param
                    args_text = args_node ? Noir::TreeSitter.node_text(args_node, source) : ""
                    args_text.each_line do |handler_line|
                      p = line_to_param(handler_line)
                      body_params << p if !p.name.empty?
                    end

                    callees = [] of Noir::JSCalleeExtractor::Entry
                    if include_callees
                      handler_node = nil.as(LibTreeSitter::TSNode?)
                      args[1..].each do |arg|
                        unwrapped = Noir::TreeSitter.unwrap_expression(arg)
                        if {"arrow_function", "function_expression"}.includes?(Noir::TreeSitter.node_type(unwrapped))
                          handler_node = unwrapped
                          break
                        end
                      end
                      if handler_node
                        callees = Noir::JSCalleeExtractor.callees_for_handler_node(handler_node, source, path)
                      else
                        callees = Noir::JSCalleeExtractor.callees_for_function_body(args_text, path, line)
                      end
                    end

                    root_modes[call_start] = root_mode(args[1], source) if raw_url == "/" && args.size >= 3
                    query_calls << FastifyQueryCall.new(recv_name, raw_url, call_start, line, body_params, callees)
                  end
                end
              end
            end
          else
            if HTTP_METHODS.includes?(method_name) || method_name == "all"
              options_node = nil.as(LibTreeSitter::TSNode?)
              if args.size >= 3
                options_node = Noir::TreeSitter.unwrap_expression(args[1])
              elsif args.size >= 2
                cand = Noir::TreeSitter.unwrap_expression(args[1])
                options_node = cand if Noir::TreeSitter.node_type(cand) == "object"
              end

              if options_node
                if decode_string(args[0], source) == "/"
                  root_modes[LibTreeSitter.ts_node_start_byte(node).to_i] = root_mode(resolve_decl_or_expr(options_node, declarations, source), source)
                end
                if s_val = extract_prop_value(options_node, "schema", source)
                  s_params = extract_schema_params_from_node(s_val, declarations, source, path)
                  line = Noir::TreeSitter.node_start_row(node) + 1
                  schema_params_by_line[line] = s_params unless s_params.empty?
                end
              end
            end
          end
        end
      end

      autoload_roots.sort_by! { |r| -r.path.size }
      FastifyFileFacts.new(autoload_roots, plugin_ranges, route_configs, route_refs, contract_configs, query_calls, schema_params_by_line, function_ranges, root_modes)
    end

    # One `route({ method, url, handler })` config, or nil when it is not
    # a route (no method or url, or neither a Fastify receiver nor a handler).
    private def route_config(config_node : LibTreeSitter::TSNode, recv_name : String, call_start : Int32, line : Int32, source : String, path : String, declarations : Hash(String, LibTreeSitter::TSNode), include_callees : Bool, schema_params_by_line : Hash(Int32, Array(Param)), file : String? = nil, *, contract : Bool = false) : FastifyRouteConfig?
      has_handler_key = false
      Noir::TreeSitter.each_named_child(config_node) do |child|
        t = Noir::TreeSitter.node_type(child)
        if t == "spread_element"
          has_handler_key = true
        elsif t == "method_definition"
          name = Noir::TreeSitter.field(child, "name").try { |n| property_key_name(n, source) }
          has_handler_key = true if name == "handler" || name == "wsHandler"
        elsif contract && t == "shorthand_property_identifier"
          name = Noir::TreeSitter.node_text(child, source)
          has_handler_key = true if name == "handler" || name == "wsHandler"
        elsif t == "pair"
          key = Noir::TreeSitter.field(child, "key").try { |k| property_key_name(k, source) }
          has_handler_key = true if key == "handler" || key == "wsHandler"
        end
      end

      if recv_name.matches?(FASTIFY_INSTANCE_NAME) || has_handler_key
        methods = [] of String
        if m_val = extract_prop_value(config_node, "method", source)
          m_unwrapped = Noir::TreeSitter.unwrap_expression(m_val)
          if s = decode_string(m_unwrapped, source)
            methods << s.downcase if HTTP_METHODS.includes?(s.downcase)
          elsif Noir::TreeSitter.node_type(m_unwrapped) == "array"
            Noir::TreeSitter.each_named_arg(m_unwrapped) do |elem|
              if s = decode_string(Noir::TreeSitter.unwrap_expression(elem), source)
                methods << s.downcase if HTTP_METHODS.includes?(s.downcase) && !methods.includes?(s.downcase)
              end
            end
          end
        end
        if m_val = extract_prop_value(config_node, "methods", source)
          m_unwrapped = Noir::TreeSitter.unwrap_expression(m_val)
          if Noir::TreeSitter.node_type(m_unwrapped) == "array"
            Noir::TreeSitter.each_named_arg(m_unwrapped) do |elem|
              if s = decode_string(Noir::TreeSitter.unwrap_expression(elem), source)
                methods << s.downcase if HTTP_METHODS.includes?(s.downcase) && !methods.includes?(s.downcase)
              end
            end
          end
        end

        url = ""
        if u_val = extract_prop_value(config_node, "url", source) || extract_prop_value(config_node, "path", source)
          url = decode_fastify_route_url(u_val, source) || ""
        end

        if contract || (!methods.empty? && !url.empty?)
          return if source.includes?("405") && Contract::Syntax.new(source).method_rejection?(config_node)
          handler_node = nil.as(LibTreeSitter::TSNode?)
          if h_val = extract_prop_child(config_node, "handler", source) || extract_prop_child(config_node, "wsHandler", source)
            if Noir::TreeSitter.node_type(h_val) == "method_definition"
              handler_node = h_val
            elsif Noir::TreeSitter.node_type(h_val) == "pair"
              if v_node = Noir::TreeSitter.field(h_val, "value")
                val = Noir::TreeSitter.unwrap_expression(v_node)
                if {"arrow_function", "function_expression"}.includes?(Noir::TreeSitter.node_type(val))
                  handler_node = val
                elsif Noir::TreeSitter.node_type(val) == "identifier"
                  ident = Noir::TreeSitter.node_text(val, source)
                  if decl = declarations[ident]?
                    decl_unwrapped = Noir::TreeSitter.unwrap_expression(decl)
                    if {"arrow_function", "function_expression", "function_declaration"}.includes?(Noir::TreeSitter.node_type(decl_unwrapped))
                      handler_node = decl_unwrapped
                    end
                  end
                end
              end
            end
          end

          body_params = [] of Param
          config_text = Noir::TreeSitter.node_text(config_node, source)
          config_text.each_line do |handler_line|
            p = line_to_param(handler_line)
            body_params << p if !p.name.empty? && !body_params.any? { |bp| bp.name == p.name && bp.param_type == p.param_type }
          end

          if s_val = extract_prop_value(config_node, "schema", source)
            s_params = extract_schema_params_from_node(s_val, declarations, source, path)
            body_params.concat(s_params)
            schema_params_by_line[line] = s_params unless s_params.empty?
          end

          callees = [] of Noir::JSCalleeExtractor::Entry
          if include_callees && handler_node
            callees = Noir::JSCalleeExtractor.callees_for_handler_node(handler_node, source, path)
          end

          handler_step = Noir::JSRouteExtractor.options_handler(config_text).try do |step, at|
            {step, Noir::TreeSitter.node_start_row(config_node) + 1 + config_text[0, at].count('\n')}
          end
          # A leading slash from '/' + dynamic is only a partial path.
          mode = if contract || (url == "/" && u_val && decode_string(u_val, source) == "/")
                   root_mode(config_node, source)
                 else
                   "slash"
                 end
          return FastifyRouteConfig.new(methods, url, line, call_start, body_params, callees, handler_step, file, root_mode: mode)
        end
      end
      nil
    end

    # The array a `route(ident)` call iterates: `ARR` in
    # `ARR.forEach((ident) => …)` or `for (const ident of ARR)`.
    private def iterated_table(ident : LibTreeSitter::TSNode, call : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
      name = Noir::TreeSitter.node_text(ident, source)
      node = call
      8.times do
        node = Noir::TreeSitter.parent(node) || return
        case Noir::TreeSitter.node_type(node)
        when "for_in_statement"
          next unless Noir::TreeSitter.field(node, "operator").try { |o| Noir::TreeSitter.node_text(o, source) } == "of"
          next unless Noir::TreeSitter.field(node, "left").try { |l| Noir::TreeSitter.node_text(l, source) } == name
          return Noir::TreeSitter.field(node, "right")
        when "arrow_function", "function_expression"
          param = Noir::TreeSitter.field(node, "parameter") ||
                  Noir::TreeSitter.field(node, "parameters").try { |ps| Noir::TreeSitter.first_named_child(ps) }
          param = Noir::TreeSitter.field(param, "pattern") || param if param && Noir::TreeSitter.node_type(param) == "required_parameter"
          return unless param && Noir::TreeSitter.node_text(param, source) == name
          iteration = Noir::TreeSitter.parent(node).try { |args| Noir::TreeSitter.parent(args) } || return
          return unless Noir::TreeSitter.node_type(iteration) == "call_expression"
          member = Noir::TreeSitter.field(iteration, "function") || return
          return unless Noir::TreeSitter.node_type(member) == "member_expression"
          return unless Noir::TreeSitter.field(member, "property").try { |pr| Noir::TreeSitter.node_text(pr, source) } == "forEach"
          return Noir::TreeSitter.field(member, "object")
        end
      end
      nil
    end

    # Each `{ method, url, handler }` element of a route table; `file` is
    # the table's module when it is not the registering one.
    private def route_table_configs(table : LibTreeSitter::TSNode, recv_name : String, call_start : Int32, source : String, path : String, declarations : Hash(String, LibTreeSitter::TSNode), include_callees : Bool, schema_params_by_line : Hash(Int32, Array(Param)), sink : Array(FastifyRouteConfig), file : String? = nil)
      Noir::TreeSitter.each_named_child(table) do |elem|
        elem = resolve_decl_or_expr(elem, declarations, source)
        next unless Noir::TreeSitter.node_type(elem) == "object"
        route_config(elem, recv_name, call_start, Noir::TreeSitter.node_start_row(elem) + 1, source, path, declarations, include_callees, schema_params_by_line, file).try { |rc| sink << rc }
      end
    end

    # `routes.forEach((r) => fastify.route(r))` with `routes` imported: the
    # table the imported module exports under that binding (`module.exports
    # = routes`, `exports.routes = [...]`, `export const routes`), each
    # config served under the registering call's prefixes.
    private def imported_route_configs(path : String, content : String, refs : Array(Tuple(String, Int32)), include_callee : Bool) : Array(FastifyRouteConfig)
      configs = [] of FastifyRouteConfig
      return configs if refs.empty?
      imports = Noir::JSHandlerResolver.imports_of(content, path)
      refs.each do |name, call_start|
        specifier, exported = imports[name]? || next
        with_imported_route_table(path, specifier, exported) do |table, declarations, source, target|
          next unless Noir::TreeSitter.node_type(table) == "array"
          route_table_configs(table, "", call_start, source, target, declarations, include_callee, Hash(Int32, Array(Param)).new, configs, target)
        end
      end
      configs
    end

    private def with_imported_route_table(path : String, specifier : String, exported : String?, &)
      target = Noir::JSHandlerResolver.resolve_specifier(path, specifier) || return
      source = Noir::JSRouteExtractor.strip_js_comments(read_file_content(target))
      Noir::TreeSitter.parse_js_family(source, target) do |root|
        declarations = Hash(String, LibTreeSitter::TSNode).new
        collect_top_level_declarations(root, source, declarations)
        table = nil.as(LibTreeSitter::TSNode?)
        Noir::TreeSitter.each_named_child(root) do |stmt|
          stmt = Noir::TreeSitter.first_named_child(stmt) || next if Noir::TreeSitter.node_type(stmt) == "expression_statement"
          exported_table(stmt, source, exported, declarations).try { |found| table = found }
        end
        if table
          yield resolve_decl_or_expr(table, declarations, source), declarations, source, target
        end
      end
    end

    # The value a top-level statement exports as `name` (nil: the default export).
    private def exported_table(stmt : LibTreeSitter::TSNode, source : String, name : String?, declarations : Hash(String, LibTreeSitter::TSNode)) : LibTreeSitter::TSNode?
      case Noir::TreeSitter.node_type(stmt)
      when "assignment_expression"
        left = Noir::TreeSitter.field(stmt, "left").try { |l| Noir::TreeSitter.node_text(l, source) } || return
        right = Noir::TreeSitter.field(stmt, "right") || return
        return right if name.nil? && left == "module.exports"
        return unless name
        return right if left == "exports.#{name}" || left == "module.exports.#{name}"
        return unless left == "module.exports"
        # `module.exports = { routes }` / `{ routes: [...] }`
        value = extract_prop_value(right, name, source) || return
        Noir::TreeSitter.node_type(value) == "shorthand_property_identifier" ? declarations[name]? : value
      when "export_statement"
        if name.nil?
          return unless Noir::TreeSitter.node_text(stmt, source).starts_with?("export default")
          Noir::TreeSitter.field(stmt, "value") || Noir::TreeSitter.field(stmt, "declaration")
        else
          decl = Noir::TreeSitter.field(stmt, "declaration") || return
          Noir::TreeSitter.each_named_child(decl) do |declarator|
            next unless Noir::TreeSitter.node_type(declarator) == "variable_declarator"
            next unless Noir::TreeSitter.field(declarator, "name").try { |n| Noir::TreeSitter.node_text(n, source) } == name
            return Noir::TreeSitter.field(declarator, "value")
          end
          nil
        end
      end
    end

    private alias ContractId = Tuple(String, Int32, Bool)
    private alias ContractCall = Tuple(String, Contract::Call)

    private def extract_contract_routes(contracts : Hash(String, FastifyFileFacts), owners : Hash(String, Bool), autoload_roots : Array(AutoloadRoot), result : Array(Endpoint), include_callee : Bool)
      calls = contract_calls(contracts, owners)
      contexts = Hash(String, Tuple(String, FastifyFileFacts, Array(String))).new do |paths, path|
        content = read_file_content(path)
        facts = fastify_file_facts(path, Noir::JSRouteExtractor.strip_js_comments(content), include_callee)
        paths[path] = {content, facts, autoload_prefixes_for(path, autoload_roots, content)}
      end
      recorded = Hash(String, Set(String)).new { |paths, path| paths[path] = Set(String).new }
      result.each do |endpoint|
        if path = endpoint.details.code_paths.first?.try(&.path)
          recorded[path] << "#{endpoint.method} #{endpoint.url}"
        end
      end
      contracts.each do |path, facts|
        isolating_file_errors(path) do
          source = Noir::JSRouteExtractor.strip_js_comments(read_file_content(path))
          facts.contract_configs.each do |lookup, config|
            table_path, entries = contract_table(path, source, lookup) || next
            helper_calls = lookup.helper.try { |helper| calls[{path, helper.offset, helper.factory}]? }
            if helper_calls && (helper = lookup.helper)
              # A literal selection keeps its callsite even if the same
              # route is reachable from a dynamic call in this scope.
              literal, dynamic = helper_calls.partition { |_, call| !call.keys[helper.key_index]?.nil? }
              expanded = Set(Tuple(String, String, Int32)).new
              (literal + dynamic).each do |caller, call|
                key = call.keys[helper.key_index]?
                mount_path = call.mount_offset ? caller : path
                mount_offset = call.mount_offset || config.call_start
                next if key.nil? && !expanded.add?({caller, mount_path, mount_offset})
                config_at = config.copy_with(file: path, call_start: mount_offset, line: call.line, location_file: caller)
                emit_contract_entries(mount_path, config_at, table_path, entries, key, contexts[mount_path], result, recorded[caller], include_callee)
              end
            else
              emit_contract_entries(path, config, table_path, entries, lookup.literal_key, contexts[path], result, recorded[path], include_callee)
            end
          end
        end
      end
    end

    private def contract_calls(contracts : Hash(String, FastifyFileFacts), owners : Hash(String, Bool)) : Hash(ContractId, Array(ContractCall))
      locals = Hash(String, Hash(Int32, Bool)).new { |paths, path| paths[path] = Hash(Int32, Bool).new }
      exports = Hash(Tuple(String, String), ContractId).new
      calls = Hash(ContractId, Array(ContractCall)).new { |ids, id| ids[id] = [] of ContractCall }
      contracts.each do |path, facts|
        facts.contract_configs.each do |lookup, _|
          helper = lookup.helper || next
          locals[path][helper.offset] = helper.factory
          if name = helper.export_name
            exports[{Noir::PathScope.expand(path), name}] = {path, helper.offset, helper.factory}
          end
        end
      end

      exported_names = exports.keys.map(&.[1]).to_set
      parallel_file_scan do |path|
        local = locals[path]? || Hash(Int32, Bool).new
        next if local.empty? && exports.empty?
        next if (dir = js_package_dir(path, owners)) && !owners[dir]
        content = read_file_content(path)
        next if Noir::JSRouteExtractor.test_stub_only?(path, content) || Noir::JSRouteExtractor.minified_content?(content)
        # The caller offsets must match the masked source used for prefix ranges.
        source = Noir::JSRouteExtractor.strip_js_comments(content)
        imports = Hash(String, ContractId).new
        unless exports.empty?
          Noir::JSHandlerResolver.imports_of(source, path).each do |name, (specifier, original)|
            export_name = original || "default"
            next unless exported_names.includes?(export_name)
            target = Noir::JSHandlerResolver.resolve_specifier(path, specifier) || next
            if id = exports[{Noir::PathScope.expand(target), export_name}]?
              imports[name] = id
            end
          end
        end
        next if local.empty? && imports.empty?
        next if Noir::JSRouteExtractor.other_shared_extractor_framework?(source, :fastify)
        Noir::TreeSitter.parse_js_family(source, path) do |root|
          Contract::Syntax.new(source).each_call(root, local, imports.transform_values(&.[2])) do |offset, name, call|
            id = offset ? {path, offset, local[offset]} : imports[name]
            calls[id] << {path, call}
          end
        end
      end
      calls
    end

    private def contract_table(path : String, source : String, lookup : Contract::Lookup) : Tuple(String, Contract::Table)?
      if table = lookup.table
        return {path, table}
      end
      specifier, name = Noir::JSHandlerResolver.imports_of(source, path)[lookup.table_name]? || return
      with_imported_route_table(path, specifier, name) do |object, _, content, target|
        return {target, Contract::Syntax.new(content).entries(object, lookup.url_property)}
      end
      nil
    end

    private def emit_contract_entries(path : String, config : FastifyRouteConfig, table_path : String, entries : Contract::Table, key : String?, context : Tuple(String, FastifyFileFacts, Array(String)), result : Array(Endpoint), recorded : Set(String), include_callee : Bool)
      selected = key ? [entries[key]?].compact : entries.values
      configs = selected.compact_map do |entry|
        method = entry.method.downcase
        next if entry.url.empty? || !HTTP_METHODS.includes?(method)
        if key && config.location_file
          config.copy_with(methods: [method], url: entry.url)
        else
          config.copy_with(methods: [method], url: entry.url, line: entry.line, location_file: table_path)
        end
      end
      return if configs.empty?
      content, facts, prefixes = context
      prefixes.each do |prefix|
        emit_route_configs(path, content, result, recorded, include_callee, prefix, facts, configs)
      end
    end

    private def collect_autoload_roots : Array(AutoloadRoot)
      roots = [] of AutoloadRoot
      all_files.each do |path|
        next unless ExpressConstants::JS_EXTENSIONS.any? { |ext| path.ends_with?(ext) }
        content = read_file_content(path)
        next unless content.matches?(AUTOLOAD_MARKERS_RE)
        next unless content.includes?("dir")
        content = Noir::JSRouteExtractor.strip_js_comments(content)

        facts = fastify_file_facts(path, content, false)
        facts.autoload_roots.each do |r|
          roots << r unless roots.includes?(r)
        end
      rescue
        next
      end
      roots.sort_by! { |r| -r.path.size }
      roots
    end

    # Compute the autoload-derived prefix for a file. Two contributions
    # compose (directory first, then the file's own `autoPrefix`):
    #   * the file's directory path relative to the most specific autoload
    #     root that contains it (skipped when that root set
    #     `dirNameRoutePrefix: false`). `@fastify/autoload` ignores the
    #     filename — an `index.ts` and a sibling `tasks.ts` in `routes/api/`
    #     both mount at `/api`.
    #   * an `export const autoPrefix = '/x'` declared in the file.
    # Under `routeParams: true` a directory segment names path params:
    # `__` reads as `:`, then a leading `_` does (`_id` is `:id`). A file
    # whose default export skips override (`fastify-plugin`) is registered
    # on the parent context, so neither prefix applies to it.
    # A file directly in a root with no autoPrefix yields "" (mounted at
    # "/"), which leaves its routes untouched. One prefix per registration
    # of the most specific root (a directory autoloaded twice, under
    # `options: { prefix: '/v1' }` and `'/v2'`, serves both).
    private def autoload_prefixes_for(path : String, roots : Array(AutoloadRoot), content : String) : Array(String)
      auto_prefix = ""
      if content.includes?("autoPrefix")
        visible = Noir::JSLiteralScanner.blank_literals(content)
        content.scan(AUTO_PREFIX_RE) do |match|
          next if visible.to_slice[match.byte_begin(0)] == ' '.ord.to_u8
          auto_prefix = match[1]
          break
        end
      end
      return [auto_prefix] if roots.empty?

      file_dir = File.dirname(Noir::PathScope.expand(path))
      root_path = roots.find { |root| file_dir == root.path || file_dir.starts_with?("#{root.path}/") }.try(&.path)
      matched = root_path ? roots.select { |root| root.path == root_path } : [] of AutoloadRoot
      return [auto_prefix] if matched.empty?
      return [""] if Noir::FastifyPluginEncapsulation.skip_override(content) == true

      matched.map do |root|
        dir_prefix = ""
        if root.dir_prefix && file_dir != root.path
          segments = file_dir[(root.path.size + 1)..].split('/')
          segments.map! { |segment| route_param_segment(segment) } if root.route_params
          dir_prefix = "/#{segments.join('/')}"
        end
        Noir::URLPath.join(Noir::URLPath.join(root.prefix, dir_prefix), auto_prefix)
      end.uniq!
    end

    private def route_param_segment(segment : String) : String
      segment = segment.gsub("__", ":")
      segment.starts_with?('_') ? ":#{segment[1..]}" : segment
    end

    # Markers indicating that HTTP QUERY method support is registered.
    QUERY_METHOD_MARKERS_RE = Regex.union(
      /\baddHttpMethod\s*\(\s*['"]QUERY['"]/i,
      /fastify-http-query/
    )
    # Cheap per-file gate ahead of the comment strip the markers are read from.
    QUERY_METHOD_GATE_RE = /\baddHttpMethod\b|fastify-http-query/

    private def has_query_http_method? : Bool
      all_files.any? do |path|
        next false unless ExpressConstants::JS_EXTENSIONS.any? { |ext| path.ends_with?(ext) } || path.ends_with?("package.json")
        content = read_file_content(path)
        # Read with comments blanked, so `addHttpMethod(/* x */ 'QUERY')`
        # counts and `// app.addHttpMethod('QUERY')` does not.
        content.matches?(QUERY_METHOD_GATE_RE) &&
          Noir::JSRouteExtractor.strip_js_comments(content).matches?(QUERY_METHOD_MARKERS_RE)
      end
    end

    # Every prefixed plugin body around `offset`, joined outermost first:
    # `register(async (i) => { i.register(async (v2) => { … }, { prefix: '/v2' }) }, { prefix: '/internal' })`
    # serves the inner routes under `/internal/v2`. A body seen twice (a named
    # plugin registered under several prefixes) keeps its first prefix.
    # The cross-file mount prefixes a route at `offset` is served under, as
    # the shared extractor applies them: those of the innermost top-level
    # function another file registers by name, else the file's own.
    private def cross_file_mounts_at(path : String, facts : FastifyFileFacts, offset : Int32) : Array(String)
      locator = CodeLocator.instance
      file = Noir::PathScope.expand(path)
      facts.function_ranges.select { |_, open, close| open <= offset <= close }
        .sort_by! { |_, open, close| close - open }
        .each do |name, _, _|
          mounts = locator.all(ExpressConstants.function_key(file, name)).reject(&.empty?)
          return mounts unless mounts.empty?
        end
      mounts = locator.all(ExpressConstants.file_key(file))
      mounts.empty? ? [""] : mounts
    end

    private def plugin_prefix_at(ranges : Array(Tuple(Int32, Int32, String)), offset : Int32) : String
      ranges.select { |open_brace, close_brace, _| offset >= open_brace && offset <= close_brace }
        .uniq! { |open_brace, close_brace, _| {open_brace, close_brace} }
        .sort_by! { |open_brace, close_brace, _| open_brace - close_brace }
        .reduce("") { |joined, range| Noir::URLPath.join(joined, range[2]) }
    end

    # `.query(` is every database and search client's method, so unlike
    # `route({ …, handler })` the call shape cannot vouch for the receiver.
    # It has to be a Fastify instance: conventionally named, or the first
    # parameter of a plugin function (inline in `register(…)`, a function
    # handed to `register(name, …)`, or a module's default export).
    FASTIFY_INSTANCE_NAME  = /\A(?:fastify|app|server|instance)\z|(?:App|Server)\z/
    INLINE_PLUGIN_PARAM    = /\.register\s*\(\s*(?:async\s+)?(?:function\s*[\w$]*\s*\(\s*([A-Za-z_$][\w$]*)|\(\s*([A-Za-z_$][\w$]*)|([A-Za-z_$][\w$]*)\s*=>)/
    REGISTERED_PLUGIN_NAME = /\.register\s*\(\s*([A-Za-z_$][\w$]*)\s*[,)]/
    # `module.exports = routes` / `export default fp(routes)`: registered elsewhere.
    EXPORTED_PLUGIN_NAME = /(?:export\s+default|module\.exports\s*=)\s*(?:[\w$.]+\s*\(\s*)?([A-Za-z_$][\w$]*)\s*[;)\n]/
    FUNCTION_FIRST_PARAM = /function\s+([A-Za-z_$][\w$]*)\s*\(\s*([A-Za-z_$][\w$]*)|(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s+)?(?:function\s*[\w$]*\s*\(\s*([A-Za-z_$][\w$]*)|\(\s*([A-Za-z_$][\w$]*)|([A-Za-z_$][\w$]*)\s*=>)/
    # Optionally wrapped: `module.exports = fp(async function (f) {…})`.
    EXPORTED_PLUGIN_PARAM = /(?:export\s+default|module\.exports\s*=)\s*(?:[\w$.]+\s*\(\s*)?(?:async\s+)?(?:function\s*[\w$]*\s*\(\s*([A-Za-z_$][\w$]*)|\(\s*([A-Za-z_$][\w$]*)|([A-Za-z_$][\w$]*)\s*=>)/

    private def fastify_instance_names(content : String) : Set(String)
      names = Set(String).new
      {INLINE_PLUGIN_PARAM, EXPORTED_PLUGIN_PARAM}.each do |re|
        content.scan(re) { |m| (m[1]? || m[2]? || m[3]?).try { |n| names << n } }
      end
      registered = Set(String).new
      content.scan(REGISTERED_PLUGIN_NAME) { |m| registered << m[1] }
      content.scan(EXPORTED_PLUGIN_NAME) { |m| registered << m[1] }
      return names if registered.empty?

      # One pass over the file's function declarations, not a regex per
      # registered name.
      content.scan(FUNCTION_FIRST_PARAM) do |m|
        next unless registered.includes?(m[1]? || m[3]? || "")
        (m[2]? || m[4]? || m[5]? || m[6]?).try { |n| names << n }
      end
      names
    end

    # Scans for `fastify.query('/url', ...)` route shorthand calls.
    # Fastify only provides this method when registered via
    # `fastify.addHttpMethod('QUERY')` or the `fastify-http-query` plugin.
    private def extract_query_shorthand_routes(path : String, content : String, result : Array(Endpoint), recorded : Set(String), include_callee : Bool, autoload_prefix : String = "", facts : FastifyFileFacts? = nil)
      ffacts = facts || fastify_file_facts(path, content, include_callee)
      prefix_ranges = ffacts.plugin_ranges
      instances = nil

      ffacts.query_calls.each do |qc|
        unless qc.receiver.matches?(FASTIFY_INSTANCE_NAME)
          next unless (instances ||= fastify_instance_names(content)).includes?(qc.receiver)
        end

        plugin_prefix = plugin_prefix_at(prefix_ranges, qc.call_start)
        local_url = plugin_prefix.empty? ? qc.raw_url : Noir::URLPath.join(plugin_prefix, qc.raw_url)

        cross_file_mounts_at(path, ffacts, qc.call_start).each do |mount|
          prefix = Noir::URLPath.join(autoload_prefix, mount)
          url = prefix.empty? ? local_url : Noir::URLPath.join(prefix, local_url)
          next unless recorded.add?("QUERY #{url}")

          endpoint = Endpoint.new(url, "QUERY")
          endpoint.details = Details.new(PathInfo.new(path, qc.line))

          Noir::URLPath.add_params(endpoint, url, Noir::URLPath::COLON_WORD)

          qc.body_params.each do |p|
            endpoint.push_param(p)
          end
          attach_js_callees(endpoint, qc.callees)

          emit_route(result, endpoint, qc.raw_url == "/" ? (ffacts.root_modes[qc.call_start]? || "both") : nil)
        end
      end
    end

    # Walks a file for `fastify.route({ ... })` registrations that the
    # shared parser misses: the config object may span multiple lines,
    # and `methods` may be an array. For each block, decode the method
    # (or methods) and the url/path and emit one endpoint per method.
    private def extract_route_configs(path : String, content : String, result : Array(Endpoint), recorded : Set(String), include_callee : Bool, autoload_prefix : String = "", facts : FastifyFileFacts? = nil)
      ffacts = facts || fastify_file_facts(path, content, include_callee)
      configs = ffacts.route_configs + imported_route_configs(path, content, ffacts.route_refs, include_callee)
      emit_route_configs(path, content, result, recorded, include_callee, autoload_prefix, ffacts, configs)
    end

    private def emit_route_configs(path : String, content : String, result : Array(Endpoint), recorded : Set(String), include_callee : Bool, autoload_prefix : String, file_facts : FastifyFileFacts, configs : Array(FastifyRouteConfig))
      configs.each do |rc|
        plugin_prefix = plugin_prefix_at(file_facts.plugin_ranges, rc.call_start)
        local_url = plugin_prefix.empty? ? rc.url : Noir::URLPath.join(plugin_prefix, rc.url)

        cross_file_mounts_at(path, file_facts, rc.call_start).each do |mount|
          prefix = Noir::URLPath.join(autoload_prefix, mount)
          url = prefix.empty? ? local_url : Noir::URLPath.join(prefix, local_url)
          rc.methods.each do |http_method|
            method_up = http_method.upcase
            next unless recorded.add?("#{method_up} #{url}")

            endpoint = Endpoint.new(url, method_up)
            endpoint.details = Details.new(PathInfo.new(rc.location_file || rc.file || path, rc.line))

            Noir::URLPath.add_params(endpoint, url, Noir::URLPath::COLON_WORD)

            rc.body_params.each do |bp|
              endpoint.push_param(bp)
            end
            attach_js_callees(endpoint, rc.callees)
            if step = rc.handler
              rc_path = rc.file || path
              rc_content = rc_path == path ? content : read_file_content(rc_path)
              handler = Noir::JSRouteExtractor.named_handler(step[0], rc_content, rc_path)
              facts = handler ? Noir::JSRouteExtractor.handler_definition_facts(handler, include_callee) : nil
              handler = nil unless Noir::JSRouteExtractor.serves?(facts)
              endpoint.handler = handler || Noir::JSRouteExtractor.inline_handler(step[0], step[1], rc_content, rc_path)
              Noir::JSRouteExtractor.apply_handler_facts(endpoint, facts)
            end

            emit_route(result, endpoint, rc.url == "/" ? rc.root_mode : nil)
          end
        end
      end
    end

    private def root_mode(options : LibTreeSitter::TSNode, source : String) : String
      return "slash" unless Noir::TreeSitter.node_type(options) == "object"
      value = extract_prop_value(options, "prefixTrailingSlash", source) || return "both"
      # An unresolved option must not invent another spelling.
      decode_string(value, source) || "slash"
    end

    # Fastify registers a prefixed '/' both with and without the final
    # slash by default. Explicit HEAD and non-root paths are unchanged.
    private def emit_route(result : Array(Endpoint), endpoint : Endpoint, mode : String?)
      if mode.in?("both", "no-slash") && endpoint.method != "HEAD" && endpoint.url != "/" && endpoint.url.ends_with?('/')
        if mode == "both"
          result << endpoint
          endpoint.params = endpoint.params.dup
          endpoint.tags = endpoint.tags.dup
          endpoint.callees = endpoint.callees.dup
        end
        endpoint.url = endpoint.url.rchop('/')
      end
      result << endpoint
    end

    # A route's `schema` is its declared input, validated by Fastify itself.
    SCHEMA_PARAM_TYPES = {"querystring" => "query", "query" => "query", "body" => "json", "headers" => "header"}

    private def extract_prop_child(obj_node : LibTreeSitter::TSNode, name : String, source : String) : LibTreeSitter::TSNode?
      obj_node = Noir::TreeSitter.unwrap_expression(obj_node)
      return unless Noir::TreeSitter.node_type(obj_node) == "object"
      Noir::TreeSitter.each_named_child(obj_node) do |child|
        case Noir::TreeSitter.node_type(child)
        when "pair"
          if key_node = Noir::TreeSitter.field(child, "key")
            return child if property_key_name(key_node, source) == name
          end
        when "method_definition"
          if name_node = Noir::TreeSitter.field(child, "name")
            return child if property_key_name(name_node, source) == name
          end
        when "shorthand_property_identifier"
          return child if Noir::TreeSitter.node_text(child, source) == name
        end
      end
      nil
    end

    private def decode_fastify_route_url(node : LibTreeSitter::TSNode, source : String) : String?
      unwrapped = Noir::TreeSitter.unwrap_expression(node)
      if str = decode_string(unwrapped, source)
        return str
      end

      # For non-literal expressions (e.g. `'/' + 'x'`), match main's behavior:
      # main regex-scanned `/(?:url|path)\s*:\s*['"]([^'"]+)['"]/` on the config text,
      # which extracted the leading string literal if the value started with one,
      # and skipped the route if it did not.
      curr = unwrapped
      while Noir::TreeSitter.node_type(curr) == "binary_expression"
        if left = Noir::TreeSitter.field(curr, "left")
          curr = Noir::TreeSitter.unwrap_expression(left)
        else
          break
        end
      end
      decode_string(curr, source)
    end

    private def extract_schema_params_from_node(node : LibTreeSitter::TSNode, declarations : Hash(String, LibTreeSitter::TSNode), source : String, path : String, depth : Int32 = 0) : Array(Param)
      params = [] of Param
      node = resolve_decl_or_expr(node, declarations, source)
      if typebox_call?(node, source)
        args_node = Noir::TreeSitter.field(node, "arguments")
        node = args_node.try { |a| Noir::TreeSitter.first_named_arg(a) } || return params
        node = resolve_decl_or_expr(node, declarations, source)
      end
      if Noir::TreeSitter.node_type(node) == "identifier"
        return imported_schema(node, source, path, depth) do |decl, decls, text, file|
          extract_schema_params_from_node(decl, decls, text, file, depth + 1)
        end
      end
      return params unless Noir::TreeSitter.node_type(node) == "object"

      SCHEMA_PARAM_TYPES.each do |part, type|
        part_node = extract_prop_value(node, part, source) || next
        params.concat(schema_part_params(part_node, type, declarations, source, path, depth))
      end

      params
    end

    private def schema_part_params(part_node : LibTreeSitter::TSNode, type : String, declarations : Hash(String, LibTreeSitter::TSNode), source : String, path : String, depth : Int32) : Array(Param)
      params = [] of Param
      part_node = resolve_decl_or_expr(part_node, declarations, source)
      if typebox_call?(part_node, source)
        if args_node = Noir::TreeSitter.field(part_node, "arguments")
          if arg = Noir::TreeSitter.first_named_arg(args_node)
            arg = resolve_decl_or_expr(arg, declarations, source)
            if Noir::TreeSitter.node_type(arg) == "object"
              collect_object_property_names(arg, source).each do |pname|
                params << Param.new(pname, "", type)
              end
            end
          end
        end
      elsif Noir::TreeSitter.node_type(part_node) == "object"
        if props = extract_prop_value(part_node, "properties", source)
          props = resolve_decl_or_expr(props, declarations, source)
          if Noir::TreeSitter.node_type(props) == "object"
            collect_object_property_names(props, source).each do |pname|
              params << Param.new(pname, "", type)
            end
          end
        end
      elsif Noir::TreeSitter.node_type(part_node) == "identifier"
        params = imported_schema(part_node, source, path, depth) do |decl, decls, text, file|
          schema_part_params(decl, type, decls, text, file, depth + 1)
        end
      end
      params
    end

    # A schema bound by a named import (`const { listQuery } = require('./schemas')`):
    # the same-named top-level declaration of that module, read in its own tree.
    private def imported_schema(ident : LibTreeSitter::TSNode, source : String, path : String, depth : Int32, & : LibTreeSitter::TSNode, Hash(String, LibTreeSitter::TSNode), String, String -> Array(Param)) : Array(Param)
      params = [] of Param
      return params if depth >= 3
      name = Noir::TreeSitter.node_text(ident, source)
      spec = Noir::JSHandlerResolver.imports_of(source, path)[name]? || return params
      exported = spec[1] || return params
      target = Noir::JSHandlerResolver.resolve_specifier(path, spec[0]) || return params
      text = Noir::JSRouteExtractor.strip_js_comments(read_file_content(target))
      return params if text.empty?
      Noir::TreeSitter.parse_js_family(text, target) do |root|
        decls = Hash(String, LibTreeSitter::TSNode).new
        collect_top_level_declarations(root, text, decls)
        if decl = decls[exported]?
          params = yield decl, decls, text, target
        end
      end
      params
    end

    private def resolve_decl_or_expr(node : LibTreeSitter::TSNode, declarations : Hash(String, LibTreeSitter::TSNode), source : String) : LibTreeSitter::TSNode
      node = Noir::TreeSitter.unwrap_expression(node)
      32.times do
        break unless Noir::TreeSitter.node_type(node) == "identifier"
        name = Noir::TreeSitter.node_text(node, source)
        decl = declarations[name]? || break
        node = Noir::TreeSitter.unwrap_expression(decl)
      end
      node
    end

    private def typebox_call?(node : LibTreeSitter::TSNode, source : String) : Bool
      return false unless Noir::TreeSitter.node_type(node) == "call_expression"
      fn = Noir::TreeSitter.field(node, "function") || return false
      fn_text = Noir::TreeSitter.node_text(fn, source)
      # TypeBox `Type.Object`, zod `z.object` / `z.strictObject`.
      fn_text.ends_with?("Object") || fn_text.ends_with?(".object")
    end

    private def collect_object_property_names(obj_node : LibTreeSitter::TSNode, source : String) : Array(String)
      names = [] of String
      Noir::TreeSitter.each_named_child(obj_node) do |child|
        case Noir::TreeSitter.node_type(child)
        when "pair"
          if k = Noir::TreeSitter.field(child, "key")
            name = property_key_name(k, source)
            names << name unless name.empty?
          end
        when "shorthand_property_identifier"
          names << Noir::TreeSitter.node_text(child, source)
        end
      end
      names
    end

    private def collect_top_level_declarations(root : LibTreeSitter::TSNode, source : String, declarations : Hash(String, LibTreeSitter::TSNode))
      Noir::TreeSitter.each_named_child(root) do |child|
        node = child
        if Noir::TreeSitter.node_type(node) == "export_statement"
          if decl = Noir::TreeSitter.field(node, "declaration")
            node = decl
          end
        end

        case Noir::TreeSitter.node_type(node)
        when "lexical_declaration", "variable_declaration"
          Noir::TreeSitter.each_named_child(node) do |vdecl|
            next unless Noir::TreeSitter.node_type(vdecl) == "variable_declarator"
            name_node = Noir::TreeSitter.field(vdecl, "name")
            val_node = Noir::TreeSitter.field(vdecl, "value")
            if name_node && val_node && Noir::TreeSitter.node_type(name_node) == "identifier"
              name = Noir::TreeSitter.node_text(name_node, source)
              declarations[name] = val_node
            end
          end
        when "function_declaration"
          if name_node = Noir::TreeSitter.field(node, "name")
            name = Noir::TreeSitter.node_text(name_node, source)
            declarations[name] = node
          end
        end
      end
    end

    # Helper method to create an endpoint with details
    private def create_endpoint(path : String, url : String, method : String, params : Array(Param)) : Endpoint
      endpoint = Endpoint.new(url, method)
      endpoint.details = Details.new(PathInfo.new(path, 1))
      params.each do |param|
        endpoint.push_param(param)
      end
      endpoint
    end

    private def analyze_with_regex(path : String, result : Array(Endpoint), static_dirs : Array(Hash(String, String)) = [] of Hash(String, String), has_query : Bool = true)
      # Original regex-based analysis as a fallback
      last_endpoint = Endpoint.new("", "")
      # current_router_base = ""
      fastify_instances = [] of String
      route_plugin_prefixes = {} of String => String
      plugin_functions = {} of String => Bool
      file_content = read_file_content(path)

      collect_static_paths(path, file_content, static_dirs, :fastify)

      # First scan for fastify instances and plugin registrations
      file_content.each_line do |line|
        # Detect Fastify initialization
        if line =~ /(?:const|let|var)\s+(\w+)\s*=\s*(?:require\s*\(\s*['"]fastify['"]\s*\)|\s*fastify\()/
          fastify_instances << $1
        end

        # Detect plugin function declarations
        if line =~ /(?:const|let|var)\s+(\w+)\s*=\s*(?:async\s*)?\(\s*(?:fastify|app|server)\s*,\s*options\s*\)\s*=>/
          plugin_functions[$1] = true
        end

        # Also detect traditional function syntax for plugins
        if line =~ /(?:function\s+(\w+)\s*\(\s*(?:fastify|app|server)(?:\s*,\s*options)?\s*\)|(?:const|let|var)\s+(\w+)\s*=\s*function\s*\(\s*(?:fastify|app|server)(?:\s*,\s*options)?\s*\))/
          plugin_name = $1 || $2
          plugin_functions[plugin_name] = true unless plugin_name.empty?
        end

        # Detect plugin registration with prefix - more flexible pattern matching
        if line =~ /(\w+)\.register\s*\(\s*(\w+)(?:[^{]*|\s*,\s*)\{[^}]*prefix\s*:\s*['"]([^'"]+)['"]/
          # fastify_var = $1
          plugin_var = $2
          prefix = $3
          if plugin_functions.has_key?(plugin_var) || plugin_var.includes?("Routes")
            route_plugin_prefixes[plugin_var] = prefix
          end
        end
      end

      # Now process the file line by line for endpoints
      current_plugin_var = ""
      inside_plugin_function = false
      plugin_indent_level = 0
      plugin_prefix = ""

      file_content.each_line.with_index do |line, index|
        # Detect plugin function definitions
        if !inside_plugin_function && line =~ /(?:const|let|var)\s+(\w+Routes|\w+)\s*=\s*(?:async\s*)?\(\s*(?:fastify|app|server)\s*,\s*options\s*\)\s*=>/
          function_name = $1
          current_plugin_var = function_name
          inside_plugin_function = true
          plugin_indent_level = line.index("{") || 0
          plugin_prefix = route_plugin_prefixes.fetch(current_plugin_var, "")
        end

        # Check if we're exiting a plugin function
        if inside_plugin_function && line =~ /^\s*\}\s*;?\s*$/
          # Check if the indentation level matches with the function start
          if line.strip == "}" || line.strip == "};"
            current_indent = line.index("}") || 0
            if current_indent <= plugin_indent_level
              inside_plugin_function = false
              current_plugin_var = ""
              plugin_prefix = ""
            end
          end
        end

        # Detect regular routes or routes within plugins
        endpoint = line_to_endpoint(line, has_query)
        unless endpoint.method.empty?
          # Apply plugin prefix if inside a plugin function
          if inside_plugin_function && !plugin_prefix.empty?
            # Handle path joining properly
            if endpoint.url.starts_with?("/") && plugin_prefix.ends_with?("/")
              endpoint.url = "#{plugin_prefix[0..-2]}#{endpoint.url}"
            elsif !endpoint.url.starts_with?("/") && !plugin_prefix.ends_with?("/")
              endpoint.url = "#{plugin_prefix}/#{endpoint.url}"
            else
              endpoint.url = "#{plugin_prefix}#{endpoint.url}"
            end
          end

          details = Details.new(PathInfo.new(path, index + 1))
          endpoint.details = details
          result << endpoint
          last_endpoint = endpoint
        end

        param = line_to_param(line)
        if !param.name.empty? && !last_endpoint.method.empty?
          last_endpoint.push_param(param)
        end
      end
    end

    def line_to_param(line : String) : Param
      # Extract params from request object
      if line.includes?("request.body.") || line.includes?("req.body.")
        param_match = line.match(/(?:request|req)\.body\.(\w+)/)
        param = param_match ? param_match[1] : ""
        return Param.new(param, "", "json") if !param.empty?
      end

      if line.includes?("request.query.") || line.includes?("req.query.")
        param_match = line.match(/(?:request|req)\.query\.(\w+)/)
        param = param_match ? param_match[1] : ""
        return Param.new(param, "", "query") if !param.empty?
      end

      if line.includes?("request.cookies.") || line.includes?("req.cookies.")
        param_match = line.match(/(?:request|req)\.cookies\.(\w+)/)
        param = param_match ? param_match[1] : ""
        return Param.new(param, "", "cookie") if !param.empty?
      end

      # Headers
      if line =~ /(?:request|req)\.headers\s*\[\s*['"]([^'"]+)['"]\s*\]/
        return Param.new($1, "", "header")
      end

      if line =~ /(?:request|req)\.header\s*\(\s*['"]([^'"]+)['"]/
        return Param.new($1, "", "header")
      end

      # Path parameters
      if line =~ /(?:request|req)\.params\.(\w+)/
        return Param.new($1, "", "path")
      end

      # Handle destructuring syntax
      if line =~ /(?:const|let|var)\s*\{\s*([^}]+)\s*\}\s*=\s*(?:request|req)\.body/
        param_list = $1.split(",").map(&.strip)
        if !param_list.empty?
          # Return the first param, since we can only return one
          return Param.new(param_list.first, "", "json")
        end
      end

      Param.new("", "", "")
    end

    HTTP_METHODS = %w[get post put delete patch options head query]
    # Compiled once — an interpolated regex literal would otherwise be
    # rebuilt (full PCRE2 compile) for every method on every line.
    ROUTE_CALL_RES = HTTP_METHODS.map { |m| {m, /\b(?:fastify|app|server)\s*\.\s*#{m}\s*\(\s*['"]([^'"]+)['"]/} }.to_h

    def line_to_endpoint(line : String, has_query : Bool = true) : Endpoint
      http_methods = HTTP_METHODS

      http_methods.each do |method|
        next if method == "query" && !has_query
        # Match fastify.method patterns
        if line =~ ROUTE_CALL_RES[method]
          path = $1
          return Endpoint.new(path, method.upcase)
        end
      end

      # Handle route method with method as a parameter
      if line =~ /\b(?:fastify|app|server)\s*\.\s*route\s*\(\s*\{/ &&
         (line.includes?("method:") || line.includes?("url:") || line.includes?("path:"))
        # Extract method and path from route configuration object
        method_match = line.match(/method\s*:\s*['"](\w+)['"]/)
        path_match = line.match(/(?:url|path)\s*:\s*['"]([^'"]+)['"]/)

        if method_match && path_match
          method = method_match[1].downcase
          path = path_match[1]
          if http_methods.includes?(method)
            return Endpoint.new(path, method.upcase)
          end
        end
      end

      Endpoint.new("", "")
    end
  end
end
