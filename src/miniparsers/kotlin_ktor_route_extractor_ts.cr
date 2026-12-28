require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"
require "./kotlin_callee_extractor"
require "./kotlin_handler_bindings"
require "./jvm_ts_helpers"
require "./kotlin_route_extractor_ts"
require "./kotlin_source_patterns"

module Noir
  # Tree-sitter-backed Ktor DSL route extractor.
  #
  # Walks the canonical Ktor server idiom:
  #
  # ```
  # routing {
  #   get("/x") { ... }
  #   route("/api") {
  #     post("/items") { val item = call.receive < Item > () }
  #   }
  #   authenticate("auth-jwt") {
  #     get("/profile") { ... }
  #   }
  # }
  # ```
  #
  # Recognises:
  #
  #   * Verb DSL calls — `get`/`post`/`put`/`delete`/`patch`/`head`/`options`/`query`
  #     with a string-literal path argument and a trailing lambda body.
  #   * `route("/x") { ... }` blocks contributing to the path prefix.
  #   * `authenticate("realm") { ... }` blocks acting as transparent
  #     wrappers (no prefix change). Tagging is handled elsewhere; we
  #     just descend so wrapped routes are still discovered.
  #   * `routing { ... }` and `application.routing { ... }` entry points.
  #   * Type-safe `@Resource` routing — `get<VideoStream> { }`,
  #     `resource<Login> { post { } }`, `method(HttpMethod.Get) { handle<T> }` —
  #     with cross-file parent-path composition.
  #   * Inside each verb's lambda body:
  #     - `call.receive<T>()` → `body` parameter typed `T` as `json`
  #     - `call.parameters["name"]` → `name` parameter as `query`
  #     - `call.request.headers["name"]` → `name` parameter as `header`
  #
  # Not covered yet:
  #
  #   * `install(plugin) { ... }` plugin scoping that affects routing.
  module TreeSitterKotlinKtorRouteExtractor
    extend self
    include KotlinHandlerBindings
    extend JvmTsHelpers::KotlinStringValues
    extend JvmTsHelpers::KotlinNavigation

    HTTP_VERB_NAMES = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "delete"  => "DELETE",
      "patch"   => "PATCH",
      "head"    => "HEAD",
      "options" => "OPTIONS",
      "query"   => "QUERY",
      # WebSocket / SSE handlers are registered with the same path +
      # trailing-lambda DSL as the HTTP verbs. The connection opens with
      # a GET (the WebSocket upgrade / SSE stream are both GET requests),
      # so surface them as GET routes rather than dropping them.
      "webSocket"    => "GET",
      "webSocketRaw" => "GET",
      "sse"          => "GET",
    }

    HTTP_METHOD_NAMES = {
      "Get" => "GET", "Post" => "POST", "Put" => "PUT", "Delete" => "DELETE",
      "Patch" => "PATCH", "Head" => "HEAD", "Options" => "OPTIONS",
      "Trace" => "TRACE", "Connect" => "CONNECT", "Query" => "QUERY",
    }

    # Pass-through DSL calls — descend into their lambda body without
    # changing the path prefix. `routing` is the entry point;
    # `authenticate` wraps a sub-tree behind an auth realm; the
    # remaining names cover the common Ktor scoping helpers. `install`
    # is handled separately (see `walk`) because only `install(Routing)`
    # contributes routes — every other plugin config block must NOT be
    # walked as routing.
    PASSTHROUGH_NAMES = Set{
      "routing",
      "authenticate",
      "rateLimit",
      "intercept",
      "host",
      "port",
    }

    # API-documentation DSL blocks. They hang off a route
    # (`get("/x") { }.describe { ... }`) or nest inside one, and they
    # describe an endpoint rather than declaring one — no route is ever
    # registered inside them.
    #
    # They have to be skipped because the parameter sub-DSL names a query
    # parameter with `query("name") { ... }`, which is exactly the shape of
    # the QUERY verb call (RFC 10008): a name, a trailing lambda, inside the
    # routing scope. Without this, every documented query parameter became a
    # QUERY route named after the parameter — `query("chunk_size")` in Ktor's
    # own httpbin sample surfaced as `QUERY /chunk_size`.
    #
    # Only the lambda is skipped, never the receiver: the block is chained
    # onto the very route it documents, so dropping the whole call would take
    # the real route with it.
    DOC_DSL_NAMES = Set{
      "describe",
      "documentation",
      "parameters",
    }

    record BodyType, name : String, model_key : String? = nil

    struct Route
      getter verb : String
      getter path : String
      getter line : Int32 # 0-based line of the verb call
      getter body_type : BodyType?
      getter? has_body : Bool
      getter query_params : Array(String)
      getter header_params : Array(String)
      getter form_params : Array(String)
      # 1-hop callees out of the handler lambda body. `path` is left
      # for the caller to fill in (the route extractor doesn't carry
      # the file path itself); each tuple is (callee_name, line_1_based).
      getter callees : Array(Tuple(String, Int32))
      # Byte offset of the verb call, for placing it in its enclosing function.
      getter byte : Int32
      getter cookie_params : Array(String)

      def initialize(@verb, @path, @line, @body_type, @has_body, @query_params, @header_params, @form_params, @callees, @byte = 0, @cookie_params = [] of String)
      end

      def receive_type : String?
        @body_type.try(&.name)
      end

      def with_path(path : String, verb : String = @verb) : Route
        Route.new(verb, path, @line, @body_type, @has_body, @query_params, @header_params, @form_params, @callees, @byte, @cookie_params)
      end
    end

    # A call of a function by name from routing code, with the prefix in
    # force at the call: `route("/{year}") { userRoutes() }`. `prefix` is
    # nil when the call cannot be placed (a receiver other than `this`, or
    # outside any routing scope). `line` is 0-based.
    record Mount, name : String, prefix : String?, byte : Int32, method_constraint : String? = nil

    # A `fun Route.name() { ... }` declaration and its byte span (end exclusive).
    record RouteFunction, name : String, start_byte : Int32, end_byte : Int32

    # A non-optional `authenticate(...) { }` block and its byte span (end exclusive).
    record AuthBlock, description : String, start_byte : Int32, end_byte : Int32

    class FileRoutes
      getter routes = [] of Route
      getter mounts = [] of Mount
      getter functions = [] of RouteFunction
      getter auth_blocks = [] of AuthBlock
    end

    struct ResourceParam
      getter name : String
      getter type_name : String

      def initialize(@name, @type_name)
      end
    end

    # A `@Resource`-annotated class collected from a single file, before
    # cross-class path composition. `lexical_name` is the dotted name as
    # it would be referenced (`Articles.New`); `ctor_params` are the
    # parameters of its primary constructor, one of which (when it names
    # another resource, e.g. `root: Root` / `parent: ArticlesResource`)
    # is the path-composition parent.
    struct RawResource
      getter simple_name : String
      getter lexical_name : String
      getter package_name : String
      getter qualified_name : String
      getter imports : ResourceImports
      getter own_path : String
      getter ctor_params : Array(ResourceParam)

      def initialize(@simple_name, @lexical_name, @package_name, @qualified_name, @imports, @own_path, @ctor_params)
      end
    end

    struct ResolvedResource
      getter path : String
      getter query_params : Array(String)
      getter qualified_name : String

      def initialize(@path, @query_params = [] of String, @qualified_name = "")
      end

      def to_s(io : IO) : Nil
        io << @path
      end
    end

    alias ResourceMap = Hash(String, ResolvedResource) | Hash(String, String)

    def extract_routes(source : String,
                       string_constants = Hash(String, String).new,
                       resource_paths : ResourceMap = Hash(String, ResolvedResource).new,
                       *, include_callees : Bool = false) : Array(Route)
      extract_file_routes(source, string_constants, resource_paths, include_callees: include_callees).routes
    end

    # `extract_routes` plus what the caller needs to place routes declared
    # in `Route.` extension functions under the prefix they are mounted at.
    def extract_file_routes(source : String,
                            string_constants = Hash(String, String).new,
                            resource_paths : ResourceMap = Hash(String, ResolvedResource).new,
                            *, include_callees : Bool = false,
                            local_constants : Hash(String, String)? = nil,
                            wrappers : WrapperIndex? = nil) : FileRoutes
      file = FileRoutes.new
      routes = file.routes
      local_string_constants = local_constants || extract_string_constants(source)

      resources = case resource_paths
                  in Hash(String, String)
                    resource_paths.transform_values { |path| ResolvedResource.new(path) }
                  in Hash(String, ResolvedResource)
                    resource_paths
                  end
      if resources.empty? && Noir::KotlinSourcePatterns.ktor_resource_annotation?(source)
        resources = compose_resources(extract_resource_classes(source))
      end

      Noir::TreeSitter.parse_kotlin(source) do |root|
        unless resources.empty? && (wrappers.nil? || wrappers.empty?)
          scope = ResourceScope.new(resources, ResourceImports.new(root, source), wrappers)
        end
        walk(root, source, "", routes, string_constants, local_string_constants, 0, include_callees, false, scope, [] of String, file)
      end
      file
    end

    # Resolve only types that are actually referenced. A wildcard costs
    # one qualified lookup per use, independent of the project table size.
    class ResourceImports
      getter package_name : String
      @explicit = Hash(String, String).new
      @stars = [] of String

      def initialize(root : LibTreeSitter::TSNode, source : String)
        @package_name = TreeSitterKotlinParameterExtractor.extract_package_name_from(root, source)
        TreeSitterKotlinParameterExtractor.each_import_from(root, source) do |path, wildcard, alias_name|
          if wildcard
            @stars << path
          else
            local = alias_name || path.rpartition('.')[2]
            existing = @explicit[local]?
            @explicit[local] = existing && existing != path ? "" : path
          end
        end
      end

      # An empty key signals ambiguity. A missing explicit target shadows
      # wildcard matches even when it is not itself a resource.
      def resolve(type : String, enclosing : String = "", &) : String?
        until enclosing.empty? || enclosing == @package_name
          key = "#{enclosing}.#{type}"
          return key if yield key
          enclosing = enclosing.rpartition('.')[0]
        end
        head, dot, tail = type.partition('.')
        if path = @explicit[head]?
          return "" if path.empty?
          key = dot.empty? ? path : "#{path}.#{tail}"
          return (yield key) ? key : nil
        end
        local = @package_name.empty? ? type : "#{@package_name}.#{type}"
        return local if yield local
        return type if !dot.empty? && yield type

        match = nil
        @stars.each do |owner|
          key = "#{owner}.#{type}"
          next unless yield key
          return "" if match && match != key
          match = key
        end
        match
      end
    end

    # A wrapper contributes a path only when its first String parameter
    # flows unchanged into route(path) and the trailing block runs there.
    # Keep the edges module-local. Duplicate declarations are ambiguous.
    # A scope wrapper delegates registration to its caller's block. A
    # handler wrapper instead registers the verbs itself and invokes the
    # caller's block inside each handler, possibly through a type alias.
    record Wrapper, parameter : String, target : String, handlers : Array(Route)
    alias WrapperIndex = Hash(String, Wrapper?)

    def index_wrappers(source : String, index : WrapperIndex)
      return unless source.includes?("String") && (source.includes?("->") || source.includes?("route"))
      Noir::TreeSitter.parse_kotlin(source) do |root|
        package = TreeSitterKotlinParameterExtractor.extract_package_name_from(root, source)
        prefix = package.empty? ? "" : "#{package}."
        Noir::TreeSitter.each_named_child(root) do |func|
          next unless Noir::TreeSitter.kotlin_node_type(func) == "function_declaration" && route_extension_function?(func, source)
          name = function_name(func, source) || next
          key = prefix + name
          index[key] = index.has_key?(key) ? nil : wrapper_target(func, source, prefix)
        end
      end
    end

    private def direct_child(node : LibTreeSitter::TSNode, type : String) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(node) do |child|
        return child if Noir::TreeSitter.node_type?(child, type)
      end
      nil
    end

    private def wrapper_target(func : LibTreeSitter::TSNode, source : String, prefix : String) : Wrapper?
      params = direct_child(func, "function_value_parameters") || return
      first = direct_child(params, "parameter") || return
      type = direct_child(first, "user_type") || return
      return unless Noir::TreeSitter.node_text(type, source) == "String"
      path = function_name(first, source) || return
      last = first
      Noir::TreeSitter.each_named_child(params) do |child|
        last = child if Noir::TreeSitter.node_type?(child, "parameter")
      end
      return if start_byte(first) == start_byte(last)
      block = function_name(last, source) || return

      body = function_body(func) || return
      statements = direct_child(body, "statements") || body
      return unless Noir::TreeSitter.named_arg_count(statements) == 1
      expression = direct_child(statements, "jump_expression") || statements
      call = direct_child(expression, "call_expression") || return
      args = call_arguments(call) || return
      arg = direct_child(args, "value_argument") || return
      return unless Noir::TreeSitter.node_text(arg, source) == path
      nested = call_lambda_body(call) || return
      target = call_name(call, source)
      return if target.empty?
      return if target == "route" && Noir::TreeSitter.named_arg_count(args) != 1
      handlers = [] of Route
      Noir::TreeSitter.each_named_child(nested) do |child|
        next unless Noir::TreeSitter.node_type?(child, "call_expression")
        if invokes_block?(child, source, block)
          return Wrapper.new(path, target == "route" ? target : prefix + target, [] of Route)
        end
        next unless target == "route"
        name = call_name(child, source)
        next unless HTTP_VERB_NAMES.has_key?(name) && direct_child(child, "simple_identifier")
        next if call_has_value_arguments?(child)
        handler = call_lambda_body(child) || next
        next unless calls_block?(handler, source, block)
        emit_route(child, source, name, "", handlers, nil, false)
      end
      Wrapper.new(path, target, handlers) unless handlers.empty?
    end

    private def invokes_block?(call : LibTreeSitter::TSNode, source : String, block : String) : Bool
      callee = Noir::TreeSitter.first_named_arg(call) || return false
      Noir::TreeSitter.node_type?(callee, "simple_identifier") && Noir::TreeSitter.node_text(callee, source) == block
    end

    private def calls_block?(handler : LibTreeSitter::TSNode, source : String, block : String) : Bool
      Noir::TreeSitter.each_named_child(handler) do |node|
        type = Noir::TreeSitter.kotlin_node_type(node)
        next if type == "function_declaration"
        return true if type == "call_expression" && invokes_block?(node, source, block)
        return true if calls_block?(node, source, block)
      end
      false
    end

    private class ResourceScope
      def initialize(@table : Hash(String, ResolvedResource), @imports : ResourceImports, @wrappers : WrapperIndex?)
      end

      def wrapper(name : String) : Wrapper?
        index = @wrappers || return
        key = @imports.resolve(name) { |candidate| index.has_key?(candidate) } || return
        first = index[key]? || return
        current = first
        # Bound cycles and overly deep forwarding chains.
        16.times do
          return first.copy_with(handlers: current.handlers) if current.target == "route"
          current = index[current.target]? || return
        end
        nil
      end

      def lookup(type : String) : ResolvedResource?
        # Plain path maps have no declaration metadata. Preserve their
        # caller-supplied names, but never promote global short aliases.
        direct = @table[type]?
        return direct if direct && direct.qualified_name.empty?
        key = @imports.resolve(type) do |candidate|
          item = @table[candidate]?
          !!item && (item.qualified_name.empty? || item.qualified_name == candidate)
        end
        @table[key]? if key && !key.empty?
      end
    end

    # `Type.NAME`, `pkg.Type.NAME` and bare names, with `"$OTHER/x"` and
    # `OTHER + "/x"` values resolved against the same file. Same table the
    # Kotlin Spring extractor builds.
    def extract_string_constants(source : String) : Hash(String, String)
      TreeSitterKotlinRouteExtractor.extract_string_constants(source)
    end

    # ---- type-safe resource routing ----------------------------------

    # Collect every `@Resource("path")`-annotated class/object in a file
    # (including nested ones, with their dotted lexical name). The
    # analyzer gathers these across the whole project before composing
    # full paths, since a resource's parent is often declared in another
    # module (Ktor's KMP `commonMain` resource definitions).
    def extract_resource_classes(source : String) : Array(RawResource)
      result = [] of RawResource
      Noir::TreeSitter.parse_kotlin(source) do |root|
        imports = ResourceImports.new(root, source)
        collect_resource_classes(root, source, "", imports.package_name, imports, result, 0)
      end
      result
    end

    # Resolve each raw resource to its full URL path and query parameters.
    # The parent is the first primary-constructor property whose type is
    # itself a resource (`root: Root` → `/api`); the child path joins onto it.
    # Results include fully-qualified keys, plus unqualified aliases only
    # when those names identify one resource across the configured base.
    def compose_resources(raws : Array(RawResource)) : Hash(String, ResolvedResource)
      by_qualified = Hash(String, RawResource).new
      ambiguous_qualified = Set(String).new
      raws.each do |resource|
        unless ambiguous_qualified.includes?(resource.qualified_name)
          if by_qualified.has_key?(resource.qualified_name)
            by_qualified.delete(resource.qualified_name)
            ambiguous_qualified << resource.qualified_name
          else
            by_qualified[resource.qualified_name] = resource
          end
        end
      end

      result = Hash(String, ResolvedResource).new
      ambiguous_keys = Set(String).new
      raws.each do |r|
        resolved = compose_resource(r, by_qualified, ambiguous_qualified, Set(String).new, 0)
        next if resolved.path.empty?
        result[r.qualified_name] = resolved unless ambiguous_qualified.includes?(r.qualified_name)
        # A global short alias must never displace a real declaration in
        # the default package, even when the alias was encountered first.
        [r.lexical_name, r.simple_name].uniq.each do |key|
          next if by_qualified.has_key?(key) || ambiguous_qualified.includes?(key) || ambiguous_keys.includes?(key)
          if result.has_key?(key)
            result.delete(key)
            ambiguous_keys << key
          else
            result[key] = resolved
          end
        end
      end
      result
    end

    def compose_resource_paths(raws : Array(RawResource)) : Hash(String, ResolvedResource)
      compose_resources(raws)
    end

    private def compose_resource(r : RawResource,
                                 by_qualified : Hash(String, RawResource),
                                 ambiguous_qualified : Set(String),
                                 visiting : Set(String),
                                 depth : Int32) : ResolvedResource
      if depth > Noir::TreeSitter::MAX_AST_DEPTH || visiting.includes?(r.qualified_name)
        return ResolvedResource.new(r.own_path, query_params_for_resource(r, r.own_path, nil), r.qualified_name)
      end
      visiting.add(r.qualified_name)

      parent_resolved : ResolvedResource? = nil
      parent_param_name : String? = nil

      enclosing = r.lexical_name.includes?('.') ? r.qualified_name.rpartition('.')[0] : ""
      r.ctor_params.each do |param|
        next if param.type_name.empty? || param.type_name == r.simple_name
        key = r.imports.resolve(param.type_name, enclosing) do |candidate|
          by_qualified.has_key?(candidate) || ambiguous_qualified.includes?(candidate)
        end
        next unless key
        # Even an ambiguous resource parent is not a query parameter.
        parent_param_name = param.name
        if parent = by_qualified[key]?
          parent_resolved = compose_resource(parent, by_qualified, ambiguous_qualified, visiting, depth + 1)
        end
        break
      end

      visiting.delete(r.qualified_name)

      full_path = if pr = parent_resolved
                    pr.path.empty? ? r.own_path : route_scope_join(pr.path, r.own_path)
                  else
                    r.own_path
                  end

      path_placeholders = Set(String).new
      full_path.scan(/\{([^}]+)\}/) do |m|
        name = m[1].rchop("...").rchop("?")
        path_placeholders << name unless name.empty?
      end

      query_params = [] of String
      if pr = parent_resolved
        pr.query_params.each do |qp|
          query_params << qp unless path_placeholders.includes?(qp) || query_params.includes?(qp)
        end
      end

      r.ctor_params.each do |param|
        next if param.name == parent_param_name
        next if path_placeholders.includes?(param.name)
        query_params << param.name unless query_params.includes?(param.name)
      end

      ResolvedResource.new(full_path, query_params, r.qualified_name)
    end

    private def query_params_for_resource(r : RawResource, path : String, parent_param_name : String?) : Array(String)
      path_placeholders = Set(String).new
      path.scan(/\{([^}]+)\}/) do |m|
        name = m[1].rchop("...").rchop("?")
        path_placeholders << name unless name.empty?
      end
      query_params = [] of String
      r.ctor_params.each do |param|
        next if param.name == parent_param_name
        next if path_placeholders.includes?(param.name)
        query_params << param.name unless query_params.includes?(param.name)
      end
      query_params
    end

    private def collect_resource_classes(node : LibTreeSitter::TSNode,
                                         source : String,
                                         lexical_prefix : String,
                                         package_name : String,
                                         imports : ResourceImports,
                                         sink : Array(RawResource),
                                         depth : Int32)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      ty = Noir::TreeSitter.kotlin_node_type(node)

      if ty == "class_declaration" || ty == "object_declaration"
        add_resource_class(node, source, lexical_prefix, package_name, imports, sink, depth, nil)
        return
      end

      # Iterate the children, carrying a "detached" @Resource path.
      # tree-sitter-kotlin occasionally mis-parses an `@Resource("/p")`
      # that sits behind certain leading comments as a standalone
      # `prefix_expression` sibling, leaving the class that immediately
      # follows it without its `modifiers`/annotation. We pair the
      # orphaned path with that bare class so the resource still resolves
      # (see the youkube sample / the extractor spec). Comments between
      # the two are transparent; anything else clears the carry.
      pending : String? = nil
      Noir::TreeSitter.each_named_child(node) do |child|
        cty = Noir::TreeSitter.kotlin_node_type(child)
        if cty == "class_declaration" || cty == "object_declaration"
          add_resource_class(child, source, lexical_prefix, package_name, imports, sink, depth + 1, pending)
          pending = nil
        elsif dp = detached_resource_path(child, source)
          pending = dp
        elsif cty == "multiline_comment" || cty == "line_comment"
          # transparent — keep the carried path
        else
          pending = nil
          collect_resource_classes(child, source, lexical_prefix, package_name, imports, sink, depth + 1)
        end
      end
    end

    # Record a `@Resource`-annotated class (resolving its own annotation,
    # or `fallback_path` when tree-sitter detached the annotation), then
    # descend into its body for nested resource classes.
    private def add_resource_class(node : LibTreeSitter::TSNode,
                                   source : String,
                                   lexical_prefix : String,
                                   package_name : String,
                                   imports : ResourceImports,
                                   sink : Array(RawResource),
                                   depth : Int32,
                                   fallback_path : String?)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      name = resource_class_name(node, source)
      return if name.empty?
      lexical = lexical_prefix.empty? ? name : "#{lexical_prefix}.#{name}"
      if own = (resource_annotation_path(node, source) || fallback_path)
        qualified = package_name.empty? ? lexical : "#{package_name}.#{lexical}"
        sink << RawResource.new(name, lexical, package_name, qualified, imports, own, ctor_params(node, source))
      end
      if body = resource_class_body(node)
        collect_resource_classes(body, source, lexical, package_name, imports, sink, depth + 1)
      end
    end

    # Recognise a `@Resource("/path")` that tree-sitter-kotlin mis-parsed
    # as a standalone `(prefix_expression (annotation (user_type Resource))
    # (parenthesized_expression (string_literal …)))` node — the
    # annotation detached from the class that follows. Returns the path,
    # or nil for any other node.
    private def detached_resource_path(node : LibTreeSitter::TSNode, source : String) : String?
      return unless Noir::TreeSitter.node_type?(node, "prefix_expression")
      ann : LibTreeSitter::TSNode? = nil
      paren : LibTreeSitter::TSNode? = nil
      Noir::TreeSitter.each_named_child(node) do |c|
        case Noir::TreeSitter.kotlin_node_type(c)
        when "annotation"               then ann = c
        when "parenthesized_expression" then paren = c
        end
      end
      a = ann
      p = paren
      return unless a && p

      is_resource = false
      Noir::TreeSitter.each_named_child(a) do |c|
        if Noir::TreeSitter.kotlin_node_type(c) == "user_type"
          is_resource = simple_type_name(Noir::TreeSitter.node_text(c, source)) == "Resource"
        end
      end
      return unless is_resource

      result : String? = nil
      Noir::TreeSitter.each_named_child(p) do |c|
        result = decode_string_literal(c, source) if Noir::TreeSitter.kotlin_node_type(c) == "string_literal"
      end
      result
    end

    private def resource_class_name(decl : LibTreeSitter::TSNode, source : String) : String
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        child = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        return Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type?(child, "type_identifier")
      end
      ""
    end

    private def resource_class_body(decl : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        child = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        return child if Noir::TreeSitter.node_type?(child, "class_body")
      end
      nil
    end

    # `@Resource("/x")` → `/x`. The annotation parses as a `modifiers`
    # child carrying an `annotation` whose `constructor_invocation` pairs
    # the `Resource` user_type with a `value_arguments` holding the path
    # string. Returns nil when the class has no `@Resource`.
    private def resource_annotation_path(decl : LibTreeSitter::TSNode, source : String) : String?
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        mods = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        next unless Noir::TreeSitter.kotlin_node_type(mods) == "modifiers"
        Noir::TreeSitter.each_named_child(mods) do |ann|
          next unless Noir::TreeSitter.kotlin_node_type(ann) == "annotation"
          Noir::TreeSitter.each_named_child(ann) do |sub|
            next unless Noir::TreeSitter.kotlin_node_type(sub) == "constructor_invocation"
            ann_name = ""
            args : LibTreeSitter::TSNode? = nil
            Noir::TreeSitter.each_named_child(sub) do |c|
              case Noir::TreeSitter.kotlin_node_type(c)
              when "user_type"
                ann_name = simple_type_name(Noir::TreeSitter.node_text(c, source))
              when "value_arguments"
                args = c
              end
            end
            if ann_name == "Resource" && (a = args)
              if path = first_string_in_arguments(a, source)
                return path
              end
            end
          end
        end
      end
      nil
    end

    private def first_string_in_arguments(args : LibTreeSitter::TSNode, source : String) : String?
      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless Noir::TreeSitter.node_type?(arg, "value_argument")
        Noir::TreeSitter.each_named_child(arg) do |child|
          return decode_string_literal(child, source) if Noir::TreeSitter.node_type?(child, "string_literal")
        end
      end
      nil
    end

    private def ctor_params(decl : LibTreeSitter::TSNode, source : String) : Array(ResourceParam)
      result = [] of ResourceParam
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        pc = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        next unless Noir::TreeSitter.kotlin_node_type(pc) == "primary_constructor"
        Noir::TreeSitter.each_named_child(pc) do |param|
          next unless Noir::TreeSitter.node_type?(param, "class_parameter")
          name = ""
          type_name = ""
          Noir::TreeSitter.each_named_child(param) do |c|
            ty = Noir::TreeSitter.kotlin_node_type(c)
            if ty == "simple_identifier" && name.empty?
              name = Noir::TreeSitter.node_text(c, source)
            elsif ty == "user_type" || ty == "nullable_type" || ty == "type_identifier"
              if type_name.empty?
                parts = [] of String
                collect_type_identifiers(c, source, parts, 0)
                type_name = parts.join(".")
              end
            end
          end
          next if name.empty?
          result << ResourceParam.new(name, type_name)
        end
      end
      result
    end

    private def simple_type_name(full : String) : String
      if idx = full.rindex('.')
        full[(idx + 1)..]
      else
        full
      end
    end

    # Pull the dotted type name out of a verb call's `<Type>` argument,
    # e.g. `get<Articles.Id.Edit> { }` → "Articles.Id.Edit". Returns nil
    # when the call carries no type argument (the ordinary string-path
    # `get("/x")` form).
    private def call_type_argument_name(call : LibTreeSitter::TSNode, source : String) : String?
      ta = direct_type_arguments(call)
      unless ta
        first = Noir::TreeSitter.first_named_child(call)
        ta = direct_type_arguments(first) if first && Noir::TreeSitter.node_type?(first, "call_expression")
      end
      return unless ta
      parts = [] of String
      Noir::TreeSitter.each_named_child(ta) do |proj|
        collect_type_identifiers(proj, source, parts, 0)
      end
      parts.empty? ? nil : parts.join(".")
    end

    private def direct_type_arguments(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(node) do |child|
        ty = Noir::TreeSitter.kotlin_node_type(child)
        return child if ty == "type_arguments"
        if ty == "call_suffix"
          Noir::TreeSitter.each_named_child(child) do |sub|
            return sub if Noir::TreeSitter.kotlin_node_type(sub) == "type_arguments"
          end
        end
      end
      nil
    end

    private def collect_type_identifiers(node : LibTreeSitter::TSNode, source : String, parts : Array(String), depth : Int32)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      case Noir::TreeSitter.kotlin_node_type(node)
      when "type_arguments"
        return
      when "type_identifier"
        parts << Noir::TreeSitter.node_text(node, source)
        return
      end
      Noir::TreeSitter.each_named_child(node) do |child|
        collect_type_identifiers(child, source, parts, depth + 1)
      end
    end

    private def handle_type_argument_name(node : LibTreeSitter::TSNode, source : String, depth : Int32 = 0) : String?
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      if Noir::TreeSitter.node_type?(node, "call_expression") && call_name(node, source) == "handle"
        return call_type_argument_name(node, source)
      end
      Noir::TreeSitter.each_named_child(node) do |child|
        if name = handle_type_argument_name(child, source, depth + 1)
          return name
        end
      end
      nil
    end

    # Emit a route for a `verb<Resource> { ... }` call. The path is the
    # composed resource path; the lambda body is scanned for body/query/
    # header params and callees exactly like a string-path verb route.
    private def emit_resource_route(node : LibTreeSitter::TSNode,
                                    source : String,
                                    verb : String,
                                    full_path : String,
                                    routes : Array(Route),
                                    include_callees : Bool,
                                    resource_query_params : Array(String),
                                    keys : HandlerKeys)
      line = Noir::TreeSitter.node_start_row(node)
      receive_type : BodyType? = nil
      has_body = false
      query_params = resource_query_params.dup
      header_params = [] of String
      form_params = [] of String
      cookie_params = [] of String
      callees = [] of Tuple(String, Int32)

      if body = handler_lambda(node)
        receive_type, has_body = scan_handler_body(body, source, keys, query_params, header_params, form_params, cookie_params)
        if include_callees
          Noir::KotlinCalleeExtractor.callees_in_lambda(body, source, "").each do |entry|
            name, _path, line_no = entry
            callees << {name, line_no}
          end
        end
      end

      query_params.uniq!
      header_params.uniq!
      form_params.uniq!
      cookie_params.uniq!
      routes << Route.new(verb, full_path, line, receive_type, has_body, query_params, header_params, form_params, callees, start_byte(node), cookie_params)
    end

    # ---- traversal ----------------------------------------------------

    private def walk(node : LibTreeSitter::TSNode,
                     source : String,
                     prefix : String,
                     routes : Array(Route),
                     string_constants : Hash(String, String),
                     local_string_constants : Hash(String, String),
                     depth : Int32,
                     include_callees : Bool,
                     active : Bool,
                     resources : ResourceScope?,
                     resource_query_params : Array(String),
                     file : FileRoutes,
                     method_constraint : String? = nil)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      ty = Noir::TreeSitter.kotlin_node_type(node)

      if ty == "function_declaration" && route_extension_function?(node, source)
        if name = function_name(node, source)
          file.functions << RouteFunction.new(name, start_byte(node), end_byte(node))
        end
        if body = function_body(node)
          walk(body, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, true, resources, resource_query_params, file, method_constraint)
        end
        return
      end

      if ty == "call_expression"
        callee = call_callee(node)
        name = callee ? callee_name(callee, source) : ""
        case
        when DOC_DSL_NAMES.includes?(name)
          # Documentation, not routing (see `DOC_DSL_NAMES`). Walk everything
          # except the call suffix — that is where the trailing lambda lives,
          # and where a documented `query("name")` would otherwise be read as
          # a QUERY route. The receiver stays on the walk, so the route the
          # block documents is still emitted.
          Noir::TreeSitter.each_named_child(node) do |child|
            next if Noir::TreeSitter.node_type?(child, "call_suffix")
            walk(child, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, active, resources, resource_query_params, file, method_constraint)
          end
          return
        when active && HTTP_VERB_NAMES.has_key?(name)
          return unless route_receiver?(callee, source)
          return if method_constraint && method_constraint != HTTP_VERB_NAMES[name]
          type_name = call_type_argument_name(node, source)
          args = call_arguments(node)
          path_value = argument_value(args, source, "path", 0) if args
          path_arg = resolve_string_value(path_value, source, string_constants, local_string_constants) if path_value
          if type_name && path_arg.nil? && !(args && argument_value(args, source, "path", -1))
            # Type-safe RESOURCE routing: `get<Articles.New> { ... }` —
            # a `<Type>` argument and NO string path. Resolve the type to
            # its @Resource-composed path; if it can't be resolved, skip
            # rather than emit the bare routing prefix (a misleading "/").
            if rp = resources.try(&.lookup(type_name))
              emit_resource_route(node, source, HTTP_VERB_NAMES[name], route_scope_join(prefix, rp.path), routes, include_callees, rp.query_params, HandlerKeys.new(string_constants, local_string_constants))
            end
            return
          end
          # `post<Body>("/path") { req -> }` (kopapi/typed-body DSL) and the
          # plain `post("/path") { }` form both land here — the `<Type>`,
          # when present alongside a path, names the request body, not a
          # resource. Pass it through as the body type so the param surfaces.
          emit_route(node, source, name, prefix, routes, path_arg, include_callees, type_name, resource_query_params, HandlerKeys.new(string_constants, local_string_constants))
          return
        when active && name == "route"
          return unless route_receiver?(callee, source)
          path_arg = call_string_argument(node, source, string_constants, local_string_constants)
          method_arg = call_method_argument(node, source, !path_arg.nil?)
          method = http_method_value(method_arg, source) if method_arg
          return if method_arg && method.nil?
          return if method && method_constraint && method != method_constraint
          return if path_arg.nil? && call_has_value_arguments?(node) && method.nil?
          new_prefix = path_arg ? route_scope_join(prefix, path_arg) : prefix
          if body = call_lambda_body(node)
            walk(body, source, new_prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, true, resources, resource_query_params, file, method || method_constraint)
          end
          return
        when active && name == "resource"
          return unless route_receiver?(callee, source)
          # An unresolved resource cannot contribute a reliable prefix.
          type_name = call_type_argument_name(node, source)
          if type_name && (rp = resources.try(&.lookup(type_name)))
            if body = call_lambda_body(node)
              walk(body, source, route_scope_join(prefix, rp.path), routes, string_constants, local_string_constants, depth + 1, include_callees, true, resources, rp.query_params, file, method_constraint)
            end
            return
          end
          return
        when active && name == "method"
          return unless route_receiver?(callee, source)
          value = call_method_argument(node, source) || return
          method = http_method_value(value, source) || return
          return if method_constraint && method != method_constraint
          if body = call_lambda_body(node)
            walk(body, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, true, resources, resource_query_params, file, method)
          end
          return
        when active && name == "handle"
          return unless route_receiver?(callee, source)
          if call_has_lambda?(node) || call_has_value_arguments?(node)
            emit_method_route(node, call_lambda(node), source, method_constraint || "ANY", prefix, routes, include_callees, resource_query_params, resources, HandlerKeys.new(string_constants, local_string_constants))
          end
          return
        when active && (name == "staticResources" || name == "staticFiles")
          return if method_constraint && method_constraint != "GET"
          # `staticResources("/assets", "files")` / `staticFiles("/r", dir)`
          # mount a static directory at a URL prefix — surface that prefix
          # as a GET route (the served files aren't enumerable from
          # source). The remote path is the first string argument.
          if path = static_mount_path(node, source, string_constants, local_string_constants)
            routes << Route.new("GET", route_scope_join(prefix, path), Noir::TreeSitter.node_start_row(node), nil, false, [] of String, [] of String, [] of String, [] of Tuple(String, Int32), start_byte(node))
          end
          return
        when name == "install"
          # `install(Routing) { ... }` contributes routes, so descend as
          # routing. Every other plugin config block (CachingHeaders,
          # CORS, StatusPages, …) is configuration, not routing — descend
          # with routing disabled so a config-DSL lambda that happens to
          # be named like a verb (e.g. CachingHeaders' `options { }`)
          # isn't mistaken for an OPTIONS route.
          if body = call_lambda_body(node)
            walk(body, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, routing_install_call?(node, source), resources, resource_query_params, file, method_constraint)
          end
          return
        when name == "routing" || routing_install_call?(node, source) || (active && PASSTHROUGH_NAMES.includes?(name))
          if active && name == "authenticate" && (realm = authenticate_realm(node, source))
            file.auth_blocks << AuthBlock.new("Ktor authenticate(\"#{realm}\") block", start_byte(node), end_byte(node))
          end
          if body = call_lambda_body(node)
            walk(body, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, true, resources, resource_query_params, file, method_constraint)
          end
          return
        end
        if active && !name.empty? && resources && call_has_lambda?(node) && (wrapper = resources.wrapper(name))
          # Other string arguments (a description, for example) cannot
          # substitute for an unresolved path.
          args = call_arguments(node) || return
          value = wrapper_path_argument(args, source, wrapper.parameter) || return
          path = resolve_string_value(value, source, string_constants, local_string_constants) || return
          mounted = route_scope_join(prefix, path)
          body = call_lambda(node)
          if wrapper.handlers.empty?
            if body
              walk(body, source, mounted, routes, string_constants, local_string_constants, depth + 1, include_callees, true, resources, resource_query_params, file, method_constraint)
            end
          else
            wrapper.handlers.each do |handler|
              next if method_constraint && method_constraint != handler.verb
              emit_method_route(node, body, source, handler.verb, mounted, routes, include_callees, resource_query_params, resources, HandlerKeys.new(string_constants, local_string_constants), handler)
            end
          end
          return
        end
        record_mount(node, source, prefix, file.mounts, method_constraint) if active
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk(child, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, active, resources, resource_query_params, file, method_constraint)
      end
    end

    private def emit_route(node : LibTreeSitter::TSNode,
                           source : String,
                           name : String,
                           prefix : String,
                           routes : Array(Route),
                           path_arg : String?,
                           include_callees : Bool,
                           body_type : String? = nil,
                           resource_query_params : Array(String) = [] of String,
                           keys : HandlerKeys = HandlerKeys.new)
      return if path_arg.nil? && call_has_value_arguments?(node)
      return unless call_has_lambda?(node) || ((args = call_arguments(node)) && argument_value(args, source, "body", 1))

      verb = HTTP_VERB_NAMES[name]
      full_path = route_scope_join(prefix, path_arg || "")
      line = Noir::TreeSitter.node_start_row(node)

      # A `post<Body>("/x")` typed-body verb names the request body in its
      # type argument; seed it so the json body param surfaces even when
      # the handler never calls `call.receive<T>()` explicitly.
      if body_type
        model_key = body_type if body_type.matches?(/\A\w+\z/)
        receive_type = BodyType.new(body_type, model_key)
      end
      has_body = !body_type.nil?
      query_params = (path_arg.nil? ? resource_query_params.dup : [] of String)
      header_params = [] of String
      form_params = [] of String
      cookie_params = [] of String
      callees = [] of Tuple(String, Int32)

      if body = handler_lambda(node)
        detected_type, reads_body = scan_handler_body(body, source, keys, query_params, header_params, form_params, cookie_params)
        receive_type = detected_type if detected_type
        has_body ||= reads_body
        # KotlinCalleeExtractor uses `(name, file_path, line)` so it can
        # mirror the Java/Python/Go shape, but Ktor's route extractor
        # doesn't carry the file path — drop the placeholder here and
        # let the analyzer attach the real path when it builds the
        # endpoint.
        if include_callees
          Noir::KotlinCalleeExtractor.callees_in_lambda(body, source, "").each do |entry|
            name, _path, line_no = entry
            callees << {name, line_no}
          end
        end
      end

      query_params.uniq!
      header_params.uniq!
      form_params.uniq!
      cookie_params.uniq!
      routes << Route.new(verb, full_path, line, receive_type, has_body, query_params, header_params, form_params, callees, start_byte(node), cookie_params)
    end

    private def emit_method_route(node : LibTreeSitter::TSNode,
                                  body : LibTreeSitter::TSNode?,
                                  source : String,
                                  verb : String,
                                  full_path : String,
                                  routes : Array(Route),
                                  include_callees : Bool,
                                  resource_query_params : Array(String),
                                  resources : ResourceScope?,
                                  keys : HandlerKeys,
                                  handler : Route? = nil)
      line = Noir::TreeSitter.node_start_row(node)
      query_params = resource_query_params.dup
      if body && query_params.empty? && (ht = call_type_argument_name(node, source) || handle_type_argument_name(body, source))
        if hr = resources.try(&.lookup(ht))
          query_params = hr.query_params.dup
        end
      end
      header_params = [] of String
      form_params = [] of String
      cookie_params = [] of String
      if body
        # Indexed handler wrappers invoke the caller's callback inside a
        # route handler. Preserve its conventional `call` argument rather
        # than treating it as an unrelated outer-handler parameter.
        scan_body = handler ? (lambda_statements(body) || body) : body
        receive_type, has_body = scan_handler_body(scan_body, source, keys, query_params, header_params, form_params, cookie_params)
      end
      if handler
        query_params.concat(handler.query_params)
        header_params.concat(handler.header_params)
        form_params.concat(handler.form_params)
        cookie_params.concat(handler.cookie_params)
        receive_type ||= handler.body_type
        has_body ||= handler.has_body?
      end

      callees = [] of Tuple(String, Int32)
      if body && include_callees
        Noir::KotlinCalleeExtractor.callees_in_lambda(body, source, "").each do |entry|
          name, _path, line_no = entry
          callees << {name, line_no}
        end
      end

      query_params.uniq!
      header_params.uniq!
      form_params.uniq!
      cookie_params.uniq!
      routes << Route.new(verb, full_path.empty? ? "/" : full_path, line, receive_type, !!has_body, query_params, header_params, form_params, callees, start_byte(node), cookie_params)
    end

    # ---- call shape helpers ------------------------------------------

    # Read the function name from a `call_expression`. Two shapes:
    #
    # 1. `foo("/x") { ... }` — outer call wraps an inner call_expression
    #    whose first child is a `simple_identifier`.
    # 2. `foo { ... }` — outer call has a `simple_identifier` directly.
    #
    # Keep the callable name separate from receiver validation: an
    # outbound client can use the same verb spelling as a route.
    private def call_callee(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      # Calls start at their callee, not at a potentially commented argument.
      first = Noir::TreeSitter.first_named_child(call) || return
      if Noir::TreeSitter.node_type?(first, "call_expression")
        first = Noir::TreeSitter.first_named_child(first) || return
      end
      first
    end

    private def call_name(call : LibTreeSitter::TSNode, source : String) : String
      callee = call_callee(call) || return ""
      callee_name(callee, source)
    end

    private def callee_name(callee : LibTreeSitter::TSNode, source : String) : String
      case Noir::TreeSitter.kotlin_node_type(callee)
      when "simple_identifier"     then Noir::TreeSitter.node_text(callee, source)
      when "navigation_expression" then last_navigation_segment(callee, source)
      else                              ""
      end
    end

    private def route_receiver?(callee : LibTreeSitter::TSNode?, source : String) : Bool
      return false unless callee
      return true if Noir::TreeSitter.node_type?(callee, "simple_identifier")
      return false unless Noir::TreeSitter.node_type?(callee, "navigation_expression")
      receiver = Noir::TreeSitter.first_named_child(callee) || return false
      Noir::TreeSitter.node_type?(receiver, "this_expression") && Noir::TreeSitter.node_text(receiver, source) == "this"
    end

    private def wrapper_path_argument(args : LibTreeSitter::TSNode, source : String, parameter : String) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_arg(args) do |arg|
        next unless Noir::TreeSitter.node_type?(arg, "value_argument")
        first = Noir::TreeSitter.first_named_arg(arg) || return
        return first if Noir::TreeSitter.named_arg_count(arg) == 1
        next unless Noir::TreeSitter.node_text(first, source) == parameter
        Noir::TreeSitter.each_named_arg(arg) { |value| return value if start_byte(value) != start_byte(first) }
      end
      nil
    end

    # Calls with a trailing lambda wrap the argument-bearing call once.
    # Calls such as staticResources("/assets", "public") keep it directly.
    private def call_arguments(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      first = Noir::TreeSitter.first_named_child(call) || return
      node = Noir::TreeSitter.node_type?(first, "call_expression") ? first : call
      suffix = direct_child(node, "call_suffix") || return
      direct_child(suffix, "value_arguments")
    end

    # Select the expression belonging to one parameter. Labels cannot be
    # resolved as constants, and a later literal cannot replace an unknown
    # argument. Positional indexes include preceding named arguments.
    private def argument_value(args : LibTreeSitter::TSNode, source : String, parameter : String, index : Int32) : LibTreeSitter::TSNode?
      position = -1
      Noir::TreeSitter.each_named_arg(args) do |arg|
        next unless Noir::TreeSitter.node_type?(arg, "value_argument")
        position += 1
        first = Noir::TreeSitter.first_named_arg(arg) || next
        if Noir::TreeSitter.named_arg_count(arg) > 1
          next unless Noir::TreeSitter.node_text(first, source) == parameter
          value = first
          Noir::TreeSitter.each_named_arg(arg) { |child| value = child }
          return value
        elsif position == index
          return first
        end
      end
      nil
    end

    private def call_string_argument(call : LibTreeSitter::TSNode,
                                     source : String,
                                     string_constants : Hash(String, String),
                                     local_string_constants : Hash(String, String)) : String?
      args = call_arguments(call) || return
      value = argument_value(args, source, "path", 0) || return
      resolve_string_value(value, source, string_constants, local_string_constants)
    end

    private def call_method_argument(call : LibTreeSitter::TSNode, source : String, path_known : Bool = false) : LibTreeSitter::TSNode?
      args = call_arguments(call) || return
      route = call_name(call, source) == "route"
      value = argument_value(args, source, "method", route ? 1 : 0)
      return value if value
      if route && !path_known && (first = argument_value(args, source, "method", 0)) && http_method_value(first, source)
        return first
      end
      nil
    end

    private def named_http_method(name : String) : String?
      HTTP_METHOD_NAMES[name]? || HTTP_METHOD_NAMES[name.capitalize]?
    end

    private def http_method_value(node : LibTreeSitter::TSNode, source : String, depth : Int32 = 0) : String?
      return if depth > JvmTsHelpers::KOTLIN_EXPRESSION_DEPTH
      case Noir::TreeSitter.kotlin_node_type(node)
      when "parenthesized_expression"
        if child = Noir::TreeSitter.first_named_arg(node)
          http_method_value(child, source, depth + 1)
        end
      when "simple_identifier"
        named_http_method(Noir::TreeSitter.node_text(node, source))
      when "navigation_expression"
        text = KotlinSourceMask.code_only(Noir::TreeSitter.node_text(node, source)).gsub(/\s+/, "")
        owner, _, name = text.rpartition('.')
        return unless verb = named_http_method(name)
        owner = owner.rchop(".Companion")
        return verb if owner == "HttpMethod" || owner == "io.ktor.http.HttpMethod"
        # An explicit alias is visible only in the file declaring it.
        root = node
        while parent = Noir::TreeSitter.parent(root)
          root = parent
        end
        imported = false
        TreeSitterKotlinParameterExtractor.each_import_from(root, source) do |path, wildcard, alias_name|
          next if wildcard
          next unless path.in?("io.ktor.http.HttpMethod", "io.ktor.http.HttpMethod.Companion")
          imported = true if owner == (alias_name || path.rpartition('.')[2])
        end
        verb if imported
      end
    end

    private def routing_install_call?(call : LibTreeSitter::TSNode, source : String) : Bool
      return false unless call_name(call, source) == "install"
      args = call_arguments(call) || return false
      value = argument_value(args, source, "plugin", 0) || return false
      case Noir::TreeSitter.kotlin_node_type(value)
      when "simple_identifier"
        Noir::TreeSitter.node_text(value, source).in?("Routing", "RoutingRoot")
      when "navigation_expression"
        text = KotlinSourceMask.code_only(Noir::TreeSitter.node_text(value, source)).gsub(/\s+/, "")
        last_navigation_segment(value, source).in?("Routing", "RoutingRoot") || text.ends_with?("Routing.Plugin")
      else
        false
      end
    end

    # Locate the lambda body (`statements` node) of a call_expression's
    # trailing lambda — `foo(...) { body }` or `foo { body }`.
    private def handler_lambda(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      lambda = call_lambda(call) || return
      lambda if direct_child(lambda, "statements")
    end

    private def call_lambda_body(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      if lambda = call_lambda(call)
        lambda_statements(lambda)
      end
    end

    private def call_lambda(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(call) do |child|
        next unless Noir::TreeSitter.node_type?(child, "call_suffix")
        Noir::TreeSitter.each_named_child(child) do |sub|
          case Noir::TreeSitter.kotlin_node_type(sub)
          when "annotated_lambda"
            Noir::TreeSitter.each_named_child(sub) do |lam|
              if Noir::TreeSitter.kotlin_node_type(lam) == "lambda_literal"
                return lam
              end
            end
          when "lambda_literal"
            return sub
          end
        end
      end
      nil
    end

    private def call_has_lambda?(call : LibTreeSitter::TSNode) : Bool
      Noir::TreeSitter.each_named_child(call) do |child|
        next unless Noir::TreeSitter.node_type?(child, "call_suffix")
        Noir::TreeSitter.each_named_child(child) do |sub|
          return true if Noir::TreeSitter.kotlin_node_type(sub) == "annotated_lambda"
          return true if Noir::TreeSitter.kotlin_node_type(sub) == "lambda_literal"
        end
      end
      false
    end

    private def call_has_value_arguments?(call : LibTreeSitter::TSNode) : Bool
      if call_node_has_value_arguments?(call)
        return true
      end

      first = Noir::TreeSitter.first_named_child(call)
      if first && Noir::TreeSitter.node_type?(first, "call_expression")
        return true if call_node_has_value_arguments?(first)
      end

      false
    end

    private def call_node_has_value_arguments?(call : LibTreeSitter::TSNode) : Bool
      Noir::TreeSitter.each_named_child(call) do |child|
        next unless Noir::TreeSitter.node_type?(child, "call_suffix")
        Noir::TreeSitter.each_named_child(child) do |sub|
          next unless Noir::TreeSitter.kotlin_node_type(sub) == "value_arguments"
          Noir::TreeSitter.each_named_child(sub) do |arg|
            return true if Noir::TreeSitter.node_type?(arg, "value_argument")
          end
        end
      end
      false
    end

    # A call made from routing code: `foo()` / `this.foo()` is placed at
    # `prefix`; `this@routing.foo()` reaches an outer route, so its prefix is
    # unknown (nil). Any other receiver (`svc.users()`) is not a route and is
    # not recorded, nor is a call outside routing code. The analyzer keeps
    # only the names that turn out to be `Route.` extension functions.
    private def record_mount(call : LibTreeSitter::TSNode, source : String, prefix : String, mounts : Array(Mount), method_constraint : String?)
      return unless callee = Noir::TreeSitter.first_named_child(call)
      case Noir::TreeSitter.kotlin_node_type(callee)
      when "simple_identifier"
        mounts << Mount.new(Noir::TreeSitter.node_text(callee, source), prefix, start_byte(call), method_constraint)
      when "navigation_expression"
        receiver = Noir::TreeSitter.first_named_child(callee)
        return unless receiver && Noir::TreeSitter.node_type?(receiver, "this_expression")
        name = last_navigation_segment(callee, source)
        return if name.empty?
        placed = Noir::TreeSitter.node_text(receiver, source) == "this" ? prefix : nil
        mounts << Mount.new(name, placed, start_byte(call), method_constraint)
      end
    end

    # `authenticate(..., optional = true)` and the `AuthenticationStrategy.Optional`
    # strategy let an anonymous call through.
    OPTIONAL_AUTHENTICATE = /\boptional\s*=\s*true\b|\bAuthenticationStrategy\.Optional\b/

    # The provider an `authenticate("jwt") { }` block names ("default" for
    # none); nil for an optional block (`OPTIONAL_AUTHENTICATE`).
    # The grammar may nest the arguments one call deeper than the lambda:
    # `(authenticate("jwt")) { ... }`.
    private def authenticate_realm(call : LibTreeSitter::TSNode, source : String) : String?
      realm = "default"
      calls = [call]
      if (inner = Noir::TreeSitter.first_named_child(call)) && Noir::TreeSitter.kotlin_node_type(inner) == "call_expression"
        calls << inner
      end
      calls.each do |node|
        Noir::TreeSitter.each_named_child(node) do |suffix|
          next unless Noir::TreeSitter.node_type?(suffix, "call_suffix")
          Noir::TreeSitter.each_named_child(suffix) do |args|
            next unless Noir::TreeSitter.node_type?(args, "value_arguments")
            text = Noir::TreeSitter.node_text(args, source)
            return if text.matches?(OPTIONAL_AUTHENTICATE)
            if name = text.match(/\A\(\s*"([^"]+)"/)
              realm = name[1]
            end
          end
        end
      end
      realm
    end

    private def start_byte(node : LibTreeSitter::TSNode) : Int32
      LibTreeSitter.ts_node_start_byte(node).to_i32
    end

    private def end_byte(node : LibTreeSitter::TSNode) : Int32
      LibTreeSitter.ts_node_end_byte(node).to_i32
    end

    private def function_name(func : LibTreeSitter::TSNode, source : String) : String?
      Noir::TreeSitter.each_named_child(func) do |child|
        return Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type?(child, "simple_identifier")
      end
      nil
    end

    private def route_extension_function?(func : LibTreeSitter::TSNode, source : String) : Bool
      receiver = nil
      Noir::TreeSitter.each_named_child(func) do |child|
        if Noir::TreeSitter.node_type?(child, "user_type")
          receiver = child
          break
        end
      end
      return false unless receiver

      last_type = ""
      Noir::TreeSitter.each_named_child(receiver) do |child|
        if Noir::TreeSitter.node_type?(child, "type_identifier")
          last_type = Noir::TreeSitter.node_text(child, source)
        end
      end
      last_type == "Route" || last_type == "Routing"
    end

    # The whole body, so an expression body (`fun Route.orders() = route("/orders") { }`)
    # is walked like a block one.
    private def function_body(func : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(func) do |child|
        return child if Noir::TreeSitter.node_type?(child, "function_body")
      end
      nil
    end

    private def lambda_statements(lambda_lit : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(lambda_lit) do |child|
        return child if Noir::TreeSitter.node_type?(child, "statements")
      end
      nil
    end

    private def decode_string_literal(node : LibTreeSitter::TSNode,
                                      source : String,
                                      constants : Hash(String, String)? = nil,
                                      local_constants : Hash(String, String)? = nil) : String
      # Walk the string's children. A plain string has one
      # `string_content` child; a Kotlin template string interleaves
      # `string_content` with `interpolated_identifier` ("$var",
      # short form) and `interpolated_expression` ("${expr}", long
      # form) nodes. Pre-fix, the interpolation children were dropped
      # entirely, so `"/api/$VERSION/items"` collapsed to
      # `/api//items` (and the optimizer normalized the double-
      # slash to `/api/items`) — the user's URL silently lost the
      # path segment, just like the Python f-string bug.
      #
      # Wrap the interpolated identifier/expression in `{…}` so the
      # placeholder is preserved and the downstream path-param
      # extractor picks it up — unless the literal already opened a
      # Ktor placeholder around it. `get("{$name...}")` names its own
      # path param through a variable, so the surrounding text supplies
      # the braces; wrapping unconditionally doubled them and produced
      # the URL `/{{name}...}` with the path param `{name`.
      buf = String.build do |io|
        in_placeholder = false
        Noir::TreeSitter.each_named_child(node) do |child|
          case Noir::TreeSitter.kotlin_node_type(child)
          when "string_content"
            text = Noir::TreeSitter.kotlin_string_content(child, node, source)
            io << text
            in_placeholder = trailing_placeholder_open?(in_placeholder, text)
          when "interpolated_identifier", "interpolated_expression"
            # node_text for these children is the identifier / inner
            # expression with the leading `$` (and `{…}` for the
            # expression form) already stripped by the grammar. A known
            # constant is its value, as in `CONST + "/x"`.
            ident = Noir::TreeSitter.node_text(child, source).strip
            if ident == "'$'"
              io << '$'
            elsif !in_placeholder && (value = local_constants.try(&.[ident]?) || constants.try(&.[ident]?))
              io << KotlinStringLiteral.render(value)
            else
              io << '{' unless in_placeholder
              io << ident
              io << '}' unless in_placeholder
            end
          end
        end
      end
      buf
    end

    # Whether a `{` opened by the literal's own text is still unclosed
    # after `text`. Ktor placeholders never nest, so the last delimiter
    # seen decides.
    private def trailing_placeholder_open?(open : Bool, text : String) : Bool
      text.each_char do |char|
        case char
        when '{' then open = true
        when '}' then open = false
        end
      end
      open
    end

    # ---- handler-body scan -------------------------------------------

    private record HandlerInputs, query : Array(String), header : Array(String), form : Array(String), cookie : Array(String) do
      def []?(kind : Symbol) : Array(String)?
        case kind
        when :query  then query
        when :header then header
        when :form   then form
        when :cookie then cookie
        end
      end
    end

    # Keep body evidence separate from the optional receive type. A value
    # record carries the four output arrays without allocating a sink hash.
    private def scan_handler_body(node : LibTreeSitter::TSNode,
                                  source : String,
                                  keys : HandlerKeys,
                                  query_params : Array(String),
                                  header_params : Array(String),
                                  form_params : Array(String),
                                  cookie_params : Array(String)) : Tuple(BodyType?, Bool)
      receive_type : BodyType? = nil
      has_body = false
      sinks = HandlerInputs.new(query_params, header_params, form_params, cookie_params)
      walk_handler(node, source, sinks, Bindings.new(keys), 0) do |type|
        has_body = true
        receive_type ||= type
      end
      {receive_type, has_body}
    end

    PARAMETER_READ_METHODS = Set{"get", "getOrFail", "getAll"}

    private def member_input_kind(receiver : Symbol?, name : String) : Symbol?
      case receiver
      when :call
        case name
        when "request"                       then :request
        when "parameters", "queryParameters" then :query
        end
      when :request
        case name
        when "queryParameters" then :query
        when "headers"         then :header
        when "cookies"         then :cookie
        end
      end
    end

    private def form_parameters_type?(type : BodyType?) : Bool
      key = type.try(&.model_key)
      key == "Parameters" || key == "io.ktor.http.Parameters"
    end

    private def input_kind(node : LibTreeSitter::TSNode, source : String, aliases : Bindings, depth : Int32 = 0) : Symbol?
      return if depth > JvmTsHelpers::KOTLIN_EXPRESSION_DEPTH
      case Noir::TreeSitter.kotlin_node_type(node)
      when "simple_identifier"
        name = Noir::TreeSitter.node_text(node, source)
        if value = aliases.lookup(name)
          return value.as?(Symbol)
        end
        return :call if name == "call"
        member_input_kind(aliases.receiver, name)
      when "this_expression"
        aliases.receiver if Noir::TreeSitter.node_text(node, source) == "this"
      when "parenthesized_expression"
        if child = Noir::TreeSitter.first_named_arg(node)
          input_kind(child, source, aliases, depth + 1)
        end
      when "navigation_expression"
        return unless receiver = Noir::TreeSitter.first_named_child(node)
        member_input_kind(input_kind(receiver, source, aliases, depth + 1), last_navigation_segment(node, source))
      when "call_expression"
        kind, name = input_call(node, source, aliases, depth + 1)
        return unless kind == :call && name.in?("receiveParameters", "receive", "receiveNullable")
        :form if name == "receiveParameters" || form_parameters_type?(call_receive_type_argument(node, source))
      end
    end

    private def input_call(node : LibTreeSitter::TSNode, source : String, aliases : Bindings, depth : Int32 = 0) : Tuple(Symbol?, String)
      return {nil, ""} if depth > JvmTsHelpers::KOTLIN_EXPRESSION_DEPTH
      callee = Noir::TreeSitter.first_named_child(node) || return {nil, ""}
      case Noir::TreeSitter.kotlin_node_type(callee)
      when "navigation_expression"
        receiver = Noir::TreeSitter.first_named_child(callee) || return {nil, ""}
        {input_kind(receiver, source, aliases, depth + 1), last_navigation_segment(callee, source)}
      when "simple_identifier"
        {aliases.receiver, Noir::TreeSitter.node_text(callee, source)}
      else
        {nil, ""}
      end
    end

    private def walk_handler(node : LibTreeSitter::TSNode,
                             source : String,
                             sinks : HandlerInputs,
                             aliases : Bindings,
                             depth : Int32,
                             &block : BodyType? ->)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      ty = Noir::TreeSitter.kotlin_node_type(node)
      case ty
      when "property_declaration", "assignment"
        scan_handler_binding(node, ty, source, aliases) do |value|
          origin = input_kind(value, source, aliases)
          # A recognized collection alias is a pure reference. A form can
          # originate in a receive call whose arguments still need a walk.
          walk_handler(value, source, sinks, aliases, depth + 1, &block) if !origin || origin == :form
          origin
        end
        return
      when "function_declaration"
        scope = local_function_scope(node, source, aliases) { |arg| input_kind(arg, source, aliases) }
        return unless scope
        aliases = scope
      when "class_declaration", "object_declaration"
        return unless local_declaration_referenced?(node, source)
        aliases = aliases.dup
        aliases.receiver = nil
      when "user_type", "type_arguments", "simple_identifier", "lambda_parameters"
        return
      when "string_literal"
        # Template expressions execute; literal text and short identifier
        # substitutions cannot contain further request-key reads.
        Noir::TreeSitter.each_named_child(node) do |child|
          if Noir::TreeSitter.node_type?(child, "interpolated_expression")
            walk_handler(child, source, sinks, aliases, depth + 1, &block)
          end
        end
        return
      when "for_statement"
        Noir::TreeSitter.each_named_arg(node) do |child|
          if Noir::TreeSitter.node_type?(child, "control_structure_body")
            scoped = aliases.dup
            each_scope_binding(node, source) { |name| scoped[name] = :shadowed }
            walk_handler(child, source, sinks, scoped, depth + 1, &block)
          else
            walk_handler(child, source, sinks, aliases, depth + 1, &block)
          end
        end
        return
      when "catch_block"
        aliases = aliases.dup
        each_scope_binding(node, source) { |name| aliases[name] = :shadowed }
      when "object_literal"
        aliases = aliases.dup
        aliases.receiver = nil
      when "statements", "control_structure_body"
        parent = Noir::TreeSitter.parent(node)
        parent_type = parent ? Noir::TreeSitter.kotlin_node_type(parent) : ""
        # The enclosing lambda, catch or loop already owns its scope.
        unless depth == 0 || parent_type.in?("lambda_literal", "catch_block", "control_structure_body", "for_statement")
          aliases = aliases.dup
        end
      when "lambda_literal"
        return if depth > 0 && unused_handler_lambda?(node, source)
        aliases = aliases.dup unless depth == 0
        bind_lambda_inputs(node, source, aliases, depth == 0)
      when "check_expression"
        # Kotlin lowers both key in values and key !in values to contains.
        left = right = nil
        Noir::TreeSitter.each_named_arg(node) do |child|
          left ||= child
          right = child
        end
        if left && right && (kind = input_kind(right, source, aliases)) && kind.in?(:query, :header, :form)
          if key = handler_key(left, source, aliases)
            sinks[kind]?.try(&.push(key))
            return
          end
        end
      when "call_expression"
        kind, method = input_call(node, source, aliases)
        if kind == :call
          case method
          when "receive", "receiveNullable"
            type = call_receive_type_argument(node, source)
            block.call(type) unless form_parameters_type?(type)
          when "receiveText", "receiveChannel", "receiveStream"
            block.call(BodyType.new(""))
          end
        else
          sink = if kind == :request && method == "header"
                   sinks.header
                 elsif kind && (destination = sinks[kind]?)
                   destination if PARAMETER_READ_METHODS.includes?(method) || (method == "contains" && kind != :cookie)
                 end
          if sink && (args = call_arguments(node)) && (key = request_key_argument(args, source, aliases))
            sink << key
            return if Noir::TreeSitter.named_arg_count(args) == 1
          end
        end
      when "indexing_expression"
        if (target = Noir::TreeSitter.first_named_child(node)) && (kind = input_kind(target, source, aliases)) && (sink = sinks[kind]?) && (name = indexing_string_key(node, source, aliases))
          sink << name
          return
        end
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk_handler(child, source, sinks, aliases, depth + 1, &block)
      end
    end

    private def bind_lambda_inputs(node : LibTreeSitter::TSNode, source : String, aliases : Bindings, root : Bool)
      params = Noir::TreeSitter.first_named_arg(node)
      if root
        if params && Noir::TreeSitter.node_type?(params, "lambda_parameters")
          each_parameter_name(params, source) { |name| aliases[name] = :shadowed }
        end
        return
      end
      kind, binding = lambda_input_binding(node, source, aliases)
      if params && Noir::TreeSitter.node_type?(params, "lambda_parameters")
        each_parameter_name(params, source) { |name| aliases[name] = :shadowed }
        if kind && Noir::TreeSitter.named_arg_count(params) == 1
          param = Noir::TreeSitter.first_named_arg(params)
          if param && Noir::TreeSitter.node_type?(param, "variable_declaration")
            name = Noir::TreeSitter.first_named_arg(param)
            if name && (text = Noir::TreeSitter.node_text(name, source)) != "_"
              aliases[text] = kind
            end
          end
        end
      elsif binding == :argument
        aliases["it"] = kind || :shadowed
      end
      aliases.receiver = kind if binding == :receiver
    end

    private def lambda_input_binding(node : LibTreeSitter::TSNode, source : String, aliases : Bindings) : Tuple(Symbol?, Symbol)
      parent = Noir::TreeSitter.parent(node)
      while parent && Noir::TreeSitter.kotlin_node_type(parent).in?("annotated_lambda", "call_suffix")
        parent = Noir::TreeSitter.parent(parent)
      end
      return {nil, :argument} unless parent && Noir::TreeSitter.kotlin_node_type(parent) == "call_expression"
      callee = call_callee(parent)
      name = callee ? callee_name(callee, source) : ""
      receiver = Noir::TreeSitter.first_named_child(callee) if callee && Noir::TreeSitter.node_type?(callee, "navigation_expression")
      if name.in?("let", "also", "takeIf", "takeUnless")
        return {receiver ? input_kind(receiver, source, aliases) : nil, :argument}
      end
      if name.in?("run", "apply", "runCatching")
        return receiver ? {input_kind(receiver, source, aliases), :receiver} : {nil, :capture}
      end
      if name == "with" && callee && Noir::TreeSitter.node_text(callee, source).in?("with", "kotlin.with") && (args = call_arguments(parent))
        value = argument_value(args, source, "receiver", 0)
        return {value ? input_kind(value, source, aliases) : nil, :receiver}
      end
      {nil, :argument}
    end

    private def request_key_argument(args : LibTreeSitter::TSNode, source : String, aliases : Bindings) : String?
      value = argument_value(args, source, "name", 0) || return
      handler_key(value, source, aliases)
    end

    # Keep the first identifier for the body fallback. Only a plain or
    # qualified class name is eligible for field expansion.
    private def call_receive_type_argument(call : LibTreeSitter::TSNode, source : String) : BodyType?
      return unless args = direct_type_arguments(call)
      Noir::TreeSitter.each_named_child(args) do |proj|
        next unless Noir::TreeSitter.kotlin_node_type(proj) == "type_projection"
        return unless name = type_leaf(proj, source)
        type_text = KotlinSourceMask.code_only(Noir::TreeSitter.node_text(proj, source)).gsub(/\s+/, "").rstrip('?')
        model_key = type_text if type_text.matches?(/\A\w+(?:\.\w+)*\z/)
        return BodyType.new(name, model_key)
      end
      nil
    end

    # Walk down a `type_projection` / `user_type` / `nullable_type`
    # chain to its `type_identifier` leaf. The depth bound here is
    # defence-in-depth — Kotlin types nesting beyond a few dozen
    # levels would already break the grammar, but the same recursion
    # discipline as the route walker keeps the surface uniform.
    private def type_leaf(node : LibTreeSitter::TSNode, source : String, depth : Int32 = 0) : String?
      return if depth > JvmTsHelpers::KOTLIN_EXPRESSION_DEPTH
      ty = Noir::TreeSitter.kotlin_node_type(node)
      return Noir::TreeSitter.node_text(node, source) if ty == "type_identifier"
      if ty == "user_type"
        name = nil
        Noir::TreeSitter.each_named_arg(node) do |child|
          name = Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type?(child, "type_identifier")
        end
        return name
      end
      Noir::TreeSitter.each_named_arg(node) do |child|
        if leaf = type_leaf(child, source, depth + 1)
          return leaf
        end
      end
      nil
    end

    private def indexing_string_key(idx : LibTreeSitter::TSNode, source : String, aliases : Bindings) : String?
      Noir::TreeSitter.each_named_child(idx) do |child|
        next unless Noir::TreeSitter.node_type?(child, "indexing_suffix")
        return unless Noir::TreeSitter.named_arg_count(child) == 1
        key = Noir::TreeSitter.first_named_arg(child) || return
        return handler_key(key, source, aliases)
      end
      nil
    end

    private def static_mount_path(call : LibTreeSitter::TSNode, source : String,
                                  string_constants : Hash(String, String),
                                  local_string_constants : Hash(String, String)) : String?
      args = call_arguments(call) || return
      value = argument_value(args, source, "remotePath", 0) || return
      resolve_string_value(value, source, string_constants, local_string_constants)
    end

    def route_scope_join(prefix : String, suffix : String) : String
      return "/" if prefix.empty? && suffix.empty?
      return suffix if prefix.empty?
      return prefix.rstrip('/') if suffix.empty?
      "#{prefix.rstrip('/')}/#{suffix.lstrip('/')}"
    end
  end
end
