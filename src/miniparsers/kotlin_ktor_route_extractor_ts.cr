require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"
require "./kotlin_callee_extractor"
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
    RESOURCE_IMPORT_ALIAS_RE = /(?m)^[ \t]*import[ \t]+([A-Za-z_][A-Za-z0-9_.]*)[ \t]+as[ \t]+([A-Za-z_][A-Za-z0-9_]*)[ \t]*$/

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

      def with_path(path : String) : Route
        Route.new(@verb, path, @line, @body_type, @has_body, @query_params, @header_params, @form_params, @callees, @byte, @cookie_params)
      end
    end

    # A call of a function by name from routing code, with the prefix in
    # force at the call: `route("/{year}") { userRoutes() }`. `prefix` is
    # nil when the call cannot be placed (a receiver other than `this`, or
    # outside any routing scope). `line` is 0-based.
    record Mount, name : String, prefix : String?, byte : Int32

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
      getter imported_types : Hash(String, String)
      getter own_path : String
      getter ctor_params : Array(ResourceParam)

      def initialize(@simple_name, @lexical_name, @package_name, @qualified_name, @imported_types, @own_path, @ctor_params)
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
                            local_constants : Hash(String, String)? = nil) : FileRoutes
      file = FileRoutes.new
      routes = file.routes
      local_string_constants = local_constants || extract_string_constants(source)

      resources = Hash(String, ResolvedResource).new
      resource_paths.each do |k, v|
        case v
        in ResolvedResource
          resources[k] = v
        in String
          resources[k] = ResolvedResource.new(v, [] of String)
        end
      end

      if resources.empty? && Noir::KotlinSourcePatterns.ktor_resource_annotation?(source)
        local_raws = extract_resource_classes(source)
        local_resources = compose_resources(local_raws)
        local_resources.each do |k, v|
          resources[k] ||= v
        end
      end

      Noir::TreeSitter.parse_kotlin(source) do |root|
        imported_resources = resources_for_imports(root, source, resources)
        walk(root, source, "", routes, string_constants, local_string_constants, 0, include_callees, false, imported_resources, [] of String, file)
      end
      file
    end

    # A route module can import one resource type from among several modules
    # that declare the same simple name. Add only unambiguous imported aliases
    # to the per-file lookup table; the shared project index stays unchanged.
    private def resources_for_imports(root : LibTreeSitter::TSNode,
                                      source : String,
                                      resources : Hash(String, ResolvedResource)) : Hash(String, ResolvedResource)
      aliases = Hash(String, ResolvedResource).new
      ambiguous = Set(String).new
      package_name = TreeSitterKotlinParameterExtractor.extract_package_name_from(root, source)
      resolved = Hash(String, ResolvedResource).new
      resources.each do |key, resource|
        if resource.qualified_name.empty?
          resolved[key] = resource
          next
        end
        next unless key == resource.qualified_name
        resolved[key] = resource
        next if package_name.empty?
        prefix = "#{package_name}."
        next unless key.starts_with?(prefix)
        add_resource_import_alias(aliases, ambiguous, key[prefix.size..], resource)
      end

      aliases_by_path = Hash(String, String).new
      Noir::KotlinSourceMask.visible(source).scan(RESOURCE_IMPORT_ALIAS_RE) do |match|
        aliases_by_path[match[1]] = match[2]
      end
      TreeSitterKotlinParameterExtractor.extract_imports_from(root, source).each do |import|
        if import.wildcard?
          prefix = "#{import.path}."
          resources.each do |key, resource|
            next unless key == resource.qualified_name && key.starts_with?(prefix)
            suffix = key[prefix.size..]
            add_resource_import_alias(aliases, ambiguous, suffix, resource)
            add_resource_import_alias(aliases, ambiguous, suffix.split('.').last, resource)
          end
        else
          resource = resources[import.path]?
          next unless resource
          name = aliases_by_path[import.path]? || import.path.split('.').last
          add_resource_import_alias(aliases, ambiguous, name, resource)
        end
      end

      aliases.each do |name, resource|
        if existing = resolved[name]?
          next if existing == resource
          resolved.delete(name)
        else
          resolved[name] = resource
        end
      end
      resolved
    end

    private def add_resource_import_alias(aliases : Hash(String, ResolvedResource),
                                          ambiguous : Set(String),
                                          name : String,
                                          resource : ResolvedResource)
      return if ambiguous.includes?(name)
      if existing = aliases[name]?
        unless existing == resource
          aliases.delete(name)
          ambiguous << name
        end
      else
        aliases[name] = resource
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
        package_name = TreeSitterKotlinParameterExtractor.extract_package_name_from(root, source)
        imported_types = Hash(String, String).new
        ambiguous_imports = Set(String).new
        TreeSitterKotlinParameterExtractor.extract_imports_from(root, source).each do |import|
          next if import.wildcard?
          name = import.path.split('.').last
          next if ambiguous_imports.includes?(name)
          if existing = imported_types[name]?
            unless existing == import.path
              imported_types.delete(name)
              ambiguous_imports << name
            end
          else
            imported_types[name] = import.path
          end
        end
        collect_resource_classes(root, source, "", package_name, imported_types, result, 0)
      end
      result
    end

    # Resolve each raw resource to its full URL path and query parameters.
    # The parent is the first primary-constructor property whose type is
    # itself a resource (`root: Root` → `/api`); the child path joins onto it.
    # Results include fully-qualified keys, plus unqualified aliases only
    # when those names identify one resource across the configured base.
    def compose_resources(raws : Array(RawResource)) : Hash(String, ResolvedResource)
      by_simple = Hash(String, RawResource).new
      ambiguous_simple = Set(String).new
      by_qualified = Hash(String, RawResource).new
      ambiguous_qualified = Set(String).new
      raws.each do |resource|
        unless ambiguous_simple.includes?(resource.simple_name)
          if by_simple.has_key?(resource.simple_name)
            by_simple.delete(resource.simple_name)
            ambiguous_simple << resource.simple_name
          else
            by_simple[resource.simple_name] = resource
          end
        end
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
        resolved = compose_resource(r, by_simple, ambiguous_simple, by_qualified, ambiguous_qualified, Set(String).new, 0)
        next if resolved.path.empty?
        [r.qualified_name, r.lexical_name, r.simple_name].uniq.each do |key|
          next if ambiguous_keys.includes?(key)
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
                                 by_simple : Hash(String, RawResource),
                                 ambiguous_simple : Set(String),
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

      r.ctor_params.each do |param|
        next if param.type_name == r.simple_name
        lexical_parent = r.lexical_name.rpartition('.')[0]
        qualified_candidates = [] of String
        if imported_type = r.imported_types[param.type_name]?
          qualified_candidates << imported_type
        end
        qualified_candidates << "#{r.package_name}.#{lexical_parent}.#{param.type_name}" unless lexical_parent.empty? || r.package_name.empty?
        qualified_candidates << "#{r.package_name}.#{param.type_name}" unless r.package_name.empty?
        parent = qualified_candidates.compact_map { |key| by_qualified[key]? }.first? || by_simple[param.type_name]?
        ambiguous_parent = qualified_candidates.any? { |key| ambiguous_qualified.includes?(key) }
        if parent
          parent_resolved = compose_resource(parent, by_simple, ambiguous_simple, by_qualified, ambiguous_qualified, visiting, depth + 1)
          parent_param_name = param.name
          break
        elsif ambiguous_parent || ambiguous_simple.includes?(param.type_name)
          # Keep the child path when the parent type name identifies more
          # than one resource, and do not report the parent as a query input.
          parent_param_name = param.name
          break
        end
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
                                         imported_types : Hash(String, String),
                                         sink : Array(RawResource),
                                         depth : Int32)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      ty = Noir::TreeSitter.node_type(node)

      if ty == "class_declaration" || ty == "object_declaration"
        add_resource_class(node, source, lexical_prefix, package_name, imported_types, sink, depth, nil)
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
        cty = Noir::TreeSitter.node_type(child)
        if cty == "class_declaration" || cty == "object_declaration"
          add_resource_class(child, source, lexical_prefix, package_name, imported_types, sink, depth + 1, pending)
          pending = nil
        elsif dp = detached_resource_path(child, source)
          pending = dp
        elsif cty == "multiline_comment" || cty == "line_comment"
          # transparent — keep the carried path
        else
          pending = nil
          collect_resource_classes(child, source, lexical_prefix, package_name, imported_types, sink, depth + 1)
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
                                   imported_types : Hash(String, String),
                                   sink : Array(RawResource),
                                   depth : Int32,
                                   fallback_path : String?)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      name = resource_class_name(node, source)
      return if name.empty?
      lexical = lexical_prefix.empty? ? name : "#{lexical_prefix}.#{name}"
      if own = (resource_annotation_path(node, source) || fallback_path)
        qualified = package_name.empty? ? lexical : "#{package_name}.#{lexical}"
        sink << RawResource.new(name, lexical, package_name, qualified, imported_types, own, ctor_params(node, source))
      end
      if body = resource_class_body(node)
        collect_resource_classes(body, source, lexical, package_name, imported_types, sink, depth + 1)
      end
    end

    # Recognise a `@Resource("/path")` that tree-sitter-kotlin mis-parsed
    # as a standalone `(prefix_expression (annotation (user_type Resource))
    # (parenthesized_expression (string_literal …)))` node — the
    # annotation detached from the class that follows. Returns the path,
    # or nil for any other node.
    private def detached_resource_path(node : LibTreeSitter::TSNode, source : String) : String?
      return unless Noir::TreeSitter.node_type(node) == "prefix_expression"
      ann : LibTreeSitter::TSNode? = nil
      paren : LibTreeSitter::TSNode? = nil
      Noir::TreeSitter.each_named_child(node) do |c|
        case Noir::TreeSitter.node_type(c)
        when "annotation"               then ann = c
        when "parenthesized_expression" then paren = c
        end
      end
      a = ann
      p = paren
      return unless a && p

      is_resource = false
      Noir::TreeSitter.each_named_child(a) do |c|
        if Noir::TreeSitter.node_type(c) == "user_type"
          is_resource = simple_type_name(Noir::TreeSitter.node_text(c, source)) == "Resource"
        end
      end
      return unless is_resource

      result : String? = nil
      Noir::TreeSitter.each_named_child(p) do |c|
        result = decode_string_literal(c, source) if Noir::TreeSitter.node_type(c) == "string_literal"
      end
      result
    end

    private def resource_class_name(decl : LibTreeSitter::TSNode, source : String) : String
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        child = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        return Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type(child) == "type_identifier"
      end
      ""
    end

    private def resource_class_body(decl : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        child = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        return child if Noir::TreeSitter.node_type(child) == "class_body"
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
        next unless Noir::TreeSitter.node_type(mods) == "modifiers"
        Noir::TreeSitter.each_named_child(mods) do |ann|
          next unless Noir::TreeSitter.node_type(ann) == "annotation"
          Noir::TreeSitter.each_named_child(ann) do |sub|
            next unless Noir::TreeSitter.node_type(sub) == "constructor_invocation"
            ann_name = ""
            args : LibTreeSitter::TSNode? = nil
            Noir::TreeSitter.each_named_child(sub) do |c|
              case Noir::TreeSitter.node_type(c)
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
        next unless Noir::TreeSitter.node_type(arg) == "value_argument"
        Noir::TreeSitter.each_named_child(arg) do |child|
          return decode_string_literal(child, source) if Noir::TreeSitter.node_type(child) == "string_literal"
        end
      end
      nil
    end

    private def ctor_params(decl : LibTreeSitter::TSNode, source : String) : Array(ResourceParam)
      result = [] of ResourceParam
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        pc = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        next unless Noir::TreeSitter.node_type(pc) == "primary_constructor"
        Noir::TreeSitter.each_named_child(pc) do |param|
          next unless Noir::TreeSitter.node_type(param) == "class_parameter"
          name = ""
          type_name = ""
          Noir::TreeSitter.each_named_child(param) do |c|
            ty = Noir::TreeSitter.node_type(c)
            if ty == "simple_identifier" && name.empty?
              name = Noir::TreeSitter.node_text(c, source)
            elsif ty == "user_type" || ty == "nullable_type" || ty == "type_identifier"
              if type_name.empty? && (leaf = type_leaf(c, source))
                type_name = leaf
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
        ta = direct_type_arguments(first) if first && Noir::TreeSitter.node_type(first) == "call_expression"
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
        ty = Noir::TreeSitter.node_type(child)
        return child if ty == "type_arguments"
        if ty == "call_suffix"
          Noir::TreeSitter.each_named_child(child) do |sub|
            return sub if Noir::TreeSitter.node_type(sub) == "type_arguments"
          end
        end
      end
      nil
    end

    private def collect_type_identifiers(node : LibTreeSitter::TSNode, source : String, parts : Array(String), depth : Int32)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      parts << Noir::TreeSitter.node_text(node, source) if Noir::TreeSitter.node_type(node) == "type_identifier"
      Noir::TreeSitter.each_named_child(node) do |child|
        collect_type_identifiers(child, source, parts, depth + 1)
      end
    end

    private def resolve_resource(type_name : String, resources : Hash(String, ResolvedResource)) : ResolvedResource?
      resources[type_name]? || resources[type_name.split('.').last]?
    end

    private def handle_type_argument_name(node : LibTreeSitter::TSNode, source : String, depth : Int32 = 0) : String?
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      if Noir::TreeSitter.node_type(node) == "call_expression" && call_name(node, source) == "handle"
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
                                    resource_query_params : Array(String) = [] of String)
      line = Noir::TreeSitter.node_start_row(node)
      receive_type : BodyType? = nil
      has_body = false
      query_params = resource_query_params.dup
      header_params = [] of String
      form_params = [] of String
      cookie_params = [] of String
      callees = [] of Tuple(String, Int32)

      if body = call_lambda_body(node)
        receive_type = scan_handler_body(body, source, query_params, header_params, form_params, cookie_params)
        has_body = !!receive_type || handler_reads_body?(body, source)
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
                     resources : Hash(String, ResolvedResource),
                     resource_query_params : Array(String),
                     file : FileRoutes)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      ty = Noir::TreeSitter.node_type(node)

      if ty == "function_declaration" && route_extension_function?(node, source)
        if name = function_name(node, source)
          file.functions << RouteFunction.new(name, start_byte(node), end_byte(node))
        end
        if body = function_body(node)
          walk(body, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, true, resources, resource_query_params, file)
        end
        return
      end

      if ty == "call_expression"
        name = call_name(node, source)
        case
        when DOC_DSL_NAMES.includes?(name)
          # Documentation, not routing (see `DOC_DSL_NAMES`). Walk everything
          # except the call suffix — that is where the trailing lambda lives,
          # and where a documented `query("name")` would otherwise be read as
          # a QUERY route. The receiver stays on the walk, so the route the
          # block documents is still emitted.
          Noir::TreeSitter.each_named_child(node) do |child|
            next if Noir::TreeSitter.node_type(child) == "call_suffix"
            walk(child, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, active, resources, resource_query_params, file)
          end
          return
        when active && HTTP_VERB_NAMES.has_key?(name)
          type_name = call_type_argument_name(node, source)
          path_arg = call_string_argument(node, source, string_constants, local_string_constants)
          if type_name && path_arg.nil?
            # Type-safe RESOURCE routing: `get<Articles.New> { ... }` —
            # a `<Type>` argument and NO string path. Resolve the type to
            # its @Resource-composed path; if it can't be resolved, skip
            # rather than emit the bare routing prefix (a misleading "/").
            if rp = resolve_resource(type_name, resources)
              emit_resource_route(node, source, HTTP_VERB_NAMES[name], route_scope_join(prefix, rp.path), routes, include_callees, rp.query_params)
            end
            return
          end
          # `post<Body>("/path") { req -> }` (kopapi/typed-body DSL) and the
          # plain `post("/path") { }` form both land here — the `<Type>`,
          # when present alongside a path, names the request body, not a
          # resource. Pass it through as the body type so the param surfaces.
          emit_route(node, source, name, prefix, routes, string_constants, local_string_constants, include_callees, type_name, resource_query_params)
          return
        when active && name == "route"
          path_arg = call_string_argument(node, source, string_constants, local_string_constants)
          # Skip `route(unknownArg) { … }` overloads whose sole value
          # argument is neither a string path nor an HTTP method — but let
          # the path-less method form `route(HttpMethod.Get) { handle { } }`
          # (which inherits the enclosing prefix) flow through to the
          # method-route handling below.
          return if path_arg.nil? && call_has_value_arguments?(node) && call_http_method_argument(node, source).nil?
          new_prefix = path_arg ? route_scope_join(prefix, path_arg) : prefix
          if body = call_lambda_body(node)
            if method = call_http_method_argument(node, source)
              emit_method_route(node, body, source, method, new_prefix, routes, include_callees, resource_query_params, resources) if has_handle_call?(body, source)
            end
            walk(body, source, new_prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, true, resources, resource_query_params, file)
          end
          return
        when active && name == "resource"
          # `resource<Login> { ... }` is the typed analogue of
          # `route("/path") { ... }`: it pushes the @Resource-composed
          # path of its `<Type>` as the prefix for the nested verb
          # handlers (`post { }`, `method(...) { handle<T> { } }`). When
          # the type resolves, descend with the composed prefix; otherwise
          # fall through to a best-effort walk at the current prefix rather
          # than dropping the whole sub-tree.
          type_name = call_type_argument_name(node, source)
          if type_name && (rp = resolve_resource(type_name, resources))
            if body = call_lambda_body(node)
              walk(body, source, route_scope_join(prefix, rp.path), routes, string_constants, local_string_constants, depth + 1, include_callees, true, resources, rp.query_params, file)
            end
            return
          end
        when active && name == "method"
          # Path-less verb selector `method(HttpMethod.Get) { handle { } }`
          # that binds the enclosing prefix (typically inside a
          # `resource<T> { }` / `route("/x") { }` block). Without an
          # HttpMethod argument it isn't a route selector — fall through.
          if (method = call_http_method_argument(node, source)) && (body = call_lambda_body(node))
            emit_method_route(node, body, source, method, prefix, routes, include_callees, resource_query_params, resources) if has_handle_call?(body, source)
            walk(body, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, true, resources, resource_query_params, file)
            return
          end
        when active && (name == "staticResources" || name == "staticFiles")
          # `staticResources("/assets", "files")` / `staticFiles("/r", dir)`
          # mount a static directory at a URL prefix — surface that prefix
          # as a GET route (the served files aren't enumerable from
          # source). The remote path is the first string argument.
          if path = static_mount_path(node, source)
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
            walk(body, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, routing_install_call?(node, source), resources, resource_query_params, file)
          end
          return
        when name == "routing" || routing_install_call?(node, source) || (active && PASSTHROUGH_NAMES.includes?(name))
          if active && name == "authenticate" && (realm = authenticate_realm(node, source))
            file.auth_blocks << AuthBlock.new("Ktor authenticate(\"#{realm}\") block", start_byte(node), end_byte(node))
          end
          if body = call_lambda_body(node)
            walk(body, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, true, resources, resource_query_params, file)
          end
          return
        end
        record_mount(node, source, prefix, file.mounts) if active
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk(child, source, prefix, routes, string_constants, local_string_constants, depth + 1, include_callees, active, resources, resource_query_params, file)
      end
    end

    private def emit_route(node : LibTreeSitter::TSNode,
                           source : String,
                           name : String,
                           prefix : String,
                           routes : Array(Route),
                           string_constants : Hash(String, String),
                           local_string_constants : Hash(String, String),
                           include_callees : Bool,
                           body_type : String? = nil,
                           resource_query_params : Array(String) = [] of String)
      path_arg = call_string_argument(node, source, string_constants, local_string_constants)
      return if path_arg.nil? && call_has_value_arguments?(node) && body_type.nil?
      return unless path_arg || call_has_lambda?(node)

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

      if body = call_lambda_body(node)
        scan_handler_body(body, source, query_params, header_params, form_params, cookie_params).tap do |rt|
          receive_type = rt unless rt.nil?
        end
        has_body = has_body || !!receive_type || handler_reads_body?(body, source)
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
                                  body : LibTreeSitter::TSNode,
                                  source : String,
                                  verb : String,
                                  full_path : String,
                                  routes : Array(Route),
                                  include_callees : Bool,
                                  resource_query_params : Array(String) = [] of String,
                                  resources : Hash(String, ResolvedResource) = Hash(String, ResolvedResource).new)
      line = Noir::TreeSitter.node_start_row(node)
      query_params = resource_query_params.dup
      if query_params.empty? && (ht = handle_type_argument_name(body, source))
        if hr = resolve_resource(ht, resources)
          query_params = hr.query_params.dup
        end
      end
      header_params = [] of String
      form_params = [] of String
      cookie_params = [] of String
      receive_type = scan_handler_body(body, source, query_params, header_params, form_params, cookie_params)
      has_body = !!receive_type || handler_reads_body?(body, source)

      callees = [] of Tuple(String, Int32)
      if include_callees
        Noir::KotlinCalleeExtractor.callees_in_lambda(body, source, "").each do |entry|
          name, _path, line_no = entry
          callees << {name, line_no}
        end
      end

      query_params.uniq!
      header_params.uniq!
      form_params.uniq!
      cookie_params.uniq!
      routes << Route.new(verb, full_path, line, receive_type, has_body, query_params, header_params, form_params, callees, start_byte(node), cookie_params)
    end

    # ---- call shape helpers ------------------------------------------

    # Read the function name from a `call_expression`. Two shapes:
    #
    # 1. `foo("/x") { ... }` — outer call wraps an inner call_expression
    #    whose first child is a `simple_identifier`.
    # 2. `foo { ... }` — outer call has a `simple_identifier` directly.
    #
    # Anything else (member calls like `call.respond(...)`) returns "".
    private def call_name(call : LibTreeSitter::TSNode, source : String) : String
      first = Noir::TreeSitter.first_named_child(call)
      return "" unless first

      case Noir::TreeSitter.node_type(first)
      when "simple_identifier"
        Noir::TreeSitter.node_text(first, source)
      when "call_expression"
        inner = Noir::TreeSitter.first_named_child(first)
        return "" unless inner
        if Noir::TreeSitter.node_type(inner) == "simple_identifier"
          Noir::TreeSitter.node_text(inner, source)
        else
          ""
        end
      when "navigation_expression"
        last_navigation_segment(first, source)
      else
        ""
      end
    end

    # Pull the first `string_literal` argument, if any, from the inner
    # call. Used for `get("/x")` and `route("/api")`.
    private def call_string_argument(call : LibTreeSitter::TSNode,
                                     source : String,
                                     string_constants : Hash(String, String),
                                     local_string_constants : Hash(String, String)) : String?
      first = Noir::TreeSitter.first_named_child(call)
      return unless first
      return unless Noir::TreeSitter.node_type(first) == "call_expression"

      args = nil
      Noir::TreeSitter.each_named_child(first) do |child|
        next unless Noir::TreeSitter.node_type(child) == "call_suffix"
        Noir::TreeSitter.each_named_child(child) do |sub|
          args = sub if Noir::TreeSitter.node_type(sub) == "value_arguments"
        end
      end
      return unless args

      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless Noir::TreeSitter.node_type(arg) == "value_argument"
        Noir::TreeSitter.each_named_child(arg) do |child|
          if value = resolve_string_value(child, source, string_constants, local_string_constants)
            return value
          end
        end
      end
      nil
    end

    private def call_http_method_argument(call : LibTreeSitter::TSNode, source : String) : String?
      first = Noir::TreeSitter.first_named_child(call)
      return unless first
      return unless Noir::TreeSitter.node_type(first) == "call_expression"

      args = nil
      Noir::TreeSitter.each_named_child(first) do |child|
        next unless Noir::TreeSitter.node_type(child) == "call_suffix"
        Noir::TreeSitter.each_named_child(child) do |sub|
          args = sub if Noir::TreeSitter.node_type(sub) == "value_arguments"
        end
      end
      return unless args

      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless Noir::TreeSitter.node_type(arg) == "value_argument"
        Noir::TreeSitter.each_named_child(arg) do |child|
          if verb = http_method_value(child, source)
            return verb
          end
        end
      end
      nil
    end

    private def http_method_value(node : LibTreeSitter::TSNode, source : String) : String?
      candidate =
        case Noir::TreeSitter.node_type(node)
        when "simple_identifier"
          Noir::TreeSitter.node_text(node, source)
        when "navigation_expression"
          last_navigation_segment(node, source)
        else
          ""
        end

      return if candidate.empty?
      upcased = candidate.upcase
      HTTP_VERB_NAMES.has_value?(upcased) ? upcased : nil
    end

    private def routing_install_call?(call : LibTreeSitter::TSNode, source : String) : Bool
      return false unless call_name(call, source) == "install"

      first = Noir::TreeSitter.first_named_child(call)
      return false unless first
      return false unless Noir::TreeSitter.node_type(first) == "call_expression"

      args = nil
      Noir::TreeSitter.each_named_child(first) do |child|
        next unless Noir::TreeSitter.node_type(child) == "call_suffix"
        Noir::TreeSitter.each_named_child(child) do |sub|
          args = sub if Noir::TreeSitter.node_type(sub) == "value_arguments"
        end
      end
      return false unless args

      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless Noir::TreeSitter.node_type(arg) == "value_argument"
        Noir::TreeSitter.each_named_child(arg) do |child|
          case Noir::TreeSitter.node_type(child)
          when "simple_identifier"
            name = Noir::TreeSitter.node_text(child, source)
            return true if name == "Routing" || name == "RoutingRoot"
          when "navigation_expression"
            text = Noir::TreeSitter.node_text(child, source)
            name = last_navigation_segment(child, source)
            return true if name == "Routing" || name == "RoutingRoot" || text.ends_with?("Routing.Plugin")
          end
        end
      end
      false
    end

    # Locate the lambda body (`statements` node) of a call_expression's
    # trailing lambda — `foo(...) { body }` or `foo { body }`.
    private def call_lambda_body(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(call) do |child|
        next unless Noir::TreeSitter.node_type(child) == "call_suffix"
        Noir::TreeSitter.each_named_child(child) do |sub|
          case Noir::TreeSitter.node_type(sub)
          when "annotated_lambda"
            Noir::TreeSitter.each_named_child(sub) do |lam|
              if Noir::TreeSitter.node_type(lam) == "lambda_literal"
                return lambda_statements(lam)
              end
            end
          when "lambda_literal"
            return lambda_statements(sub)
          end
        end
      end
      nil
    end

    private def call_has_lambda?(call : LibTreeSitter::TSNode) : Bool
      Noir::TreeSitter.each_named_child(call) do |child|
        next unless Noir::TreeSitter.node_type(child) == "call_suffix"
        Noir::TreeSitter.each_named_child(child) do |sub|
          return true if Noir::TreeSitter.node_type(sub) == "annotated_lambda"
          return true if Noir::TreeSitter.node_type(sub) == "lambda_literal"
        end
      end
      false
    end

    private def call_has_value_arguments?(call : LibTreeSitter::TSNode) : Bool
      if call_node_has_value_arguments?(call)
        return true
      end

      first = Noir::TreeSitter.first_named_child(call)
      if first && Noir::TreeSitter.node_type(first) == "call_expression"
        return true if call_node_has_value_arguments?(first)
      end

      false
    end

    private def call_node_has_value_arguments?(call : LibTreeSitter::TSNode) : Bool
      Noir::TreeSitter.each_named_child(call) do |child|
        next unless Noir::TreeSitter.node_type(child) == "call_suffix"
        Noir::TreeSitter.each_named_child(child) do |sub|
          next unless Noir::TreeSitter.node_type(sub) == "value_arguments"
          Noir::TreeSitter.each_named_child(sub) do |arg|
            return true if Noir::TreeSitter.node_type(arg) == "value_argument"
          end
        end
      end
      false
    end

    private def has_handle_call?(node : LibTreeSitter::TSNode, source : String, depth : Int32 = 0) : Bool
      return false if depth > Noir::TreeSitter::MAX_AST_DEPTH
      if Noir::TreeSitter.node_type(node) == "call_expression" && call_name(node, source) == "handle"
        return true
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        return true if has_handle_call?(child, source, depth + 1)
      end
      false
    end

    # A call made from routing code: `foo()` / `this.foo()` is placed at
    # `prefix`; `this@routing.foo()` reaches an outer route, so its prefix is
    # unknown (nil). Any other receiver (`svc.users()`) is not a route and is
    # not recorded, nor is a call outside routing code. The analyzer keeps
    # only the names that turn out to be `Route.` extension functions.
    private def record_mount(call : LibTreeSitter::TSNode, source : String, prefix : String, mounts : Array(Mount))
      return unless callee = Noir::TreeSitter.first_named_child(call)
      case Noir::TreeSitter.node_type(callee)
      when "simple_identifier"
        mounts << Mount.new(Noir::TreeSitter.node_text(callee, source), prefix, start_byte(call))
      when "navigation_expression"
        receiver = Noir::TreeSitter.first_named_child(callee)
        return unless receiver && Noir::TreeSitter.node_type(receiver) == "this_expression"
        name = last_navigation_segment(callee, source)
        return if name.empty?
        placed = Noir::TreeSitter.node_text(receiver, source) == "this" ? prefix : nil
        mounts << Mount.new(name, placed, start_byte(call))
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
      if (inner = Noir::TreeSitter.first_named_child(call)) && Noir::TreeSitter.node_type(inner) == "call_expression"
        calls << inner
      end
      calls.each do |node|
        Noir::TreeSitter.each_named_child(node) do |suffix|
          next unless Noir::TreeSitter.node_type(suffix) == "call_suffix"
          Noir::TreeSitter.each_named_child(suffix) do |args|
            next unless Noir::TreeSitter.node_type(args) == "value_arguments"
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
        return Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type(child) == "simple_identifier"
      end
      nil
    end

    private def route_extension_function?(func : LibTreeSitter::TSNode, source : String) : Bool
      receiver = nil
      Noir::TreeSitter.each_named_child(func) do |child|
        if Noir::TreeSitter.node_type(child) == "user_type"
          receiver = child
          break
        end
      end
      return false unless receiver

      last_type = ""
      Noir::TreeSitter.each_named_child(receiver) do |child|
        if Noir::TreeSitter.node_type(child) == "type_identifier"
          last_type = Noir::TreeSitter.node_text(child, source)
        end
      end
      last_type == "Route" || last_type == "Routing"
    end

    # The whole body, so an expression body (`fun Route.orders() = route("/orders") { }`)
    # is walked like a block one.
    private def function_body(func : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(func) do |child|
        return child if Noir::TreeSitter.node_type(child) == "function_body"
      end
      nil
    end

    private def lambda_statements(lambda_lit : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(lambda_lit) do |child|
        return child if Noir::TreeSitter.node_type(child) == "statements"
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
          case Noir::TreeSitter.node_type(child)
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
            if !in_placeholder && (value = local_constants.try(&.[ident]?) || constants.try(&.[ident]?))
              io << value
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

    # Recurse through the lambda body collecting body params. We
    # short-circuit on nested verb DSL calls — those are routes in
    # their own right and `walk` will hit them as separate nodes (we
    # never invoke `scan_handler_body` from `walk`'s recursion path,
    # only when emitting a route).
    private def scan_handler_body(node : LibTreeSitter::TSNode,
                                  source : String,
                                  query_params : Array(String),
                                  header_params : Array(String),
                                  form_params : Array(String),
                                  cookie_params : Array(String)) : BodyType?
      receive_type : BodyType? = nil
      sinks = {:query => query_params, :header => header_params, :form => form_params, :cookie => cookie_params}
      walk_handler(node, source, sinks, Hash(String, Symbol).new, 0) do |type|
        receive_type ||= type
      end
      receive_type
    end

    # `get`/`getOrFail`/`getAll` read one name off a `Parameters`/`Headers`
    # value, like `[name]` does.
    PARAMETER_READ_METHODS = Set{"get", "getOrFail", "getAll"}

    # The request input a receiver reads: `call.parameters`, Ktor 3's
    # `call.queryParameters`, `call.request.headers` / `.cookies`, or a local
    # `val` holding one of them (or the `receiveParameters()` form).
    private def input_kind(receiver : LibTreeSitter::TSNode, source : String, aliases : Hash(String, Symbol)) : Symbol?
      if Noir::TreeSitter.node_type(receiver) == "call_expression"
        return :form if call_receives_parameters?(receiver, source)
        return
      end

      chain = navigation_chain(receiver, source)
      case chain
      when ["call", "parameters"], ["call", "queryParameters"], ["call", "request", "queryParameters"]
        :query
      when ["call", "request", "headers"]
        :header
      when ["call", "request", "cookies"]
        :cookie
      else
        aliases[chain.first]? if chain.size == 1
      end
    end

    private def walk_handler(node : LibTreeSitter::TSNode,
                             source : String,
                             sinks : Hash(Symbol, Array(String)),
                             aliases : Hash(String, Symbol),
                             depth : Int32,
                             &block : BodyType ->)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      ty = Noir::TreeSitter.node_type(node)

      # A nested block can shadow a request alias, but must not alter its
      # enclosing block's bindings. Copy only at lexical scope boundaries.
      aliases = aliases.dup if ty == "statements"

      binding : Tuple(String, Symbol?)? = nil
      case ty
      when "property_declaration"
        if name = property_name(node, source)
          kind : Symbol? = nil
          Noir::TreeSitter.each_named_child(node) do |child|
            if Noir::TreeSitter.node_type(child).in?("navigation_expression", "simple_identifier", "call_expression")
              kind = input_kind(child, source, aliases)
            end
          end
          binding = {name, kind}
        end
      when "call_expression"
        if call_is_call_receive?(node, source)
          if type_arg = call_receive_type_argument(node, source)
            block.call(type_arg)
          end
          return
        elsif call_reads_request_body?(node, source)
          block.call(BodyType.new(""))
          return
        elsif name = call_string_parameter(node, source)
          first = Noir::TreeSitter.first_named_child(node)
          if first
            chain = navigation_chain(first, source)
            if chain == ["call", "request", "header"]
              sinks[:header] << name
            elsif PARAMETER_READ_METHODS.includes?(chain.last?) && (target = Noir::TreeSitter.first_named_child(first))
              if kind = input_kind(target, source, aliases)
                sinks[kind] << name
              end
            end
          end
        end
      when "indexing_expression"
        if (target = Noir::TreeSitter.first_named_child(node)) && (kind = input_kind(target, source, aliases)) && (name = indexing_string_key(node, source))
          sinks[kind] << name
        end
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk_handler(child, source, sinks, aliases, depth + 1, &block)
      end

      # The initializer sees the previous binding: `val headers =
      # headers["X-Read"]` reads the outer collection before shadowing it.
      if pending = binding
        name, kind = pending
        if kind
          aliases[name] = kind
        else
          aliases.delete(name)
        end
      end
    end

    private def call_is_call_receive?(call : LibTreeSitter::TSNode, source : String) : Bool
      first = Noir::TreeSitter.first_named_child(call)
      return false unless first
      return false unless Noir::TreeSitter.node_type(first) == "navigation_expression"
      chain = navigation_chain(first, source)
      return false unless chain == ["call", "receive"] || chain == ["call", "receiveNullable"]
      # `call.receive<Parameters>()` reads a form body, like
      # `call.receiveParameters()`; it is not a typed JSON body.
      !call_receives_parameters?(call, source)
    end

    # True for `call.receiveParameters()` and its long form
    # `call.receive<Parameters>()`. Both read a form-encoded body.
    private def call_receives_parameters?(call : LibTreeSitter::TSNode, source : String) : Bool
      first = Noir::TreeSitter.first_named_child(call)
      return false unless first
      return false unless Noir::TreeSitter.node_type(first) == "navigation_expression"
      chain = navigation_chain(first, source)
      return true if chain == ["call", "receiveParameters"]
      return false unless chain == ["call", "receive"] || chain == ["call", "receiveNullable"]
      call_receive_type_argument(call, source).try(&.name) == "Parameters"
    end

    private def call_reads_request_body?(call : LibTreeSitter::TSNode, source : String) : Bool
      first = Noir::TreeSitter.first_named_child(call)
      return false unless first
      return false unless Noir::TreeSitter.node_type(first) == "navigation_expression"
      chain = navigation_chain(first, source)
      chain == ["call", "receiveText"] || chain == ["call", "receiveChannel"] || chain == ["call", "receiveStream"]
    end

    private def handler_reads_body?(node : LibTreeSitter::TSNode, source : String) : Bool
      body_reader?(node, source, 0)
    end

    private def body_reader?(node : LibTreeSitter::TSNode, source : String, depth : Int32) : Bool
      return false if depth > Noir::TreeSitter::MAX_AST_DEPTH
      if Noir::TreeSitter.node_type(node) == "call_expression"
        if call_is_call_receive?(node, source) || call_reads_request_body?(node, source)
          return true
        end
      end
      Noir::TreeSitter.each_named_child(node) do |child|
        return true if body_reader?(child, source, depth + 1)
      end
      false
    end

    private def property_name(node : LibTreeSitter::TSNode, source : String) : String?
      Noir::TreeSitter.each_named_child(node) do |child|
        next unless Noir::TreeSitter.node_type(child) == "variable_declaration"
        Noir::TreeSitter.each_named_child(child) do |sub|
          return Noir::TreeSitter.node_text(sub, source) if Noir::TreeSitter.node_type(sub) == "simple_identifier"
        end
      end
      nil
    end

    private def call_string_parameter(call : LibTreeSitter::TSNode, source : String) : String?
      first = Noir::TreeSitter.first_named_child(call)
      return unless first
      return unless Noir::TreeSitter.node_type(first) == "navigation_expression"
      first_string_argument(call, source)
    end

    # Keep the first identifier for the body fallback. Only a plain or
    # qualified class name is eligible for field expansion.
    private def call_receive_type_argument(call : LibTreeSitter::TSNode, source : String) : BodyType?
      return unless args = direct_type_arguments(call)
      Noir::TreeSitter.each_named_child(args) do |proj|
        next unless Noir::TreeSitter.node_type(proj) == "type_projection"
        return unless name = type_leaf(proj, source)
        type_text = Noir::TreeSitter.node_text(proj, source).gsub(/\s+/, "").rstrip('?')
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
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      ty = Noir::TreeSitter.node_type(node)
      return Noir::TreeSitter.node_text(node, source) if ty == "type_identifier"

      Noir::TreeSitter.each_named_child(node) do |child|
        if leaf = type_leaf(child, source, depth + 1)
          return leaf
        end
      end
      nil
    end

    # Collapse `a.b.c` (a chain of `navigation_expression` /
    # `simple_identifier` / `navigation_suffix` nodes) into the
    # `["a", "b", "c"]` identifier list. Returns an empty array when
    # the expression has any non-identifier components.
    private def navigation_chain(node : LibTreeSitter::TSNode, source : String) : Array(String)
      chain = [] of String
      collect_chain(node, source, chain)
      chain
    end

    private def collect_chain(node : LibTreeSitter::TSNode, source : String, chain : Array(String))
      ty = Noir::TreeSitter.node_type(node)
      case ty
      when "simple_identifier"
        chain << Noir::TreeSitter.node_text(node, source)
      when "navigation_expression"
        Noir::TreeSitter.each_named_child(node) do |child|
          case Noir::TreeSitter.node_type(child)
          when "navigation_expression", "simple_identifier"
            collect_chain(child, source, chain)
          when "navigation_suffix"
            Noir::TreeSitter.each_named_child(child) do |sub|
              collect_chain(sub, source, chain) if Noir::TreeSitter.node_type(sub) == "simple_identifier"
            end
          else
            chain << "" # poison the chain — caller's `==` compare fails
          end
        end
      else
        chain << ""
      end
    end

    # `["x"]` → `"x"`. Anything else (interpolated string, identifier
    # key) returns nil so the caller skips emitting a param.
    private def indexing_string_key(idx : LibTreeSitter::TSNode, source : String) : String?
      Noir::TreeSitter.each_named_child(idx) do |child|
        next unless Noir::TreeSitter.node_type(child) == "indexing_suffix"
        Noir::TreeSitter.each_named_child(child) do |sub|
          if Noir::TreeSitter.node_type(sub) == "string_literal"
            return decode_string_literal(sub, source)
          end
        end
      end
      nil
    end

    private def first_string_argument(call : LibTreeSitter::TSNode, source : String) : String?
      Noir::TreeSitter.each_named_child(call) do |child|
        next unless Noir::TreeSitter.node_type(child) == "call_suffix"
        Noir::TreeSitter.each_named_child(child) do |sub|
          next unless Noir::TreeSitter.node_type(sub) == "value_arguments"
          Noir::TreeSitter.each_named_child(sub) do |arg|
            next unless Noir::TreeSitter.node_type(arg) == "value_argument"
            Noir::TreeSitter.each_named_child(arg) do |value|
              return decode_string_literal(value, source) if Noir::TreeSitter.node_type(value) == "string_literal"
            end
          end
        end
      end
      nil
    end

    # First string argument of a static-content call, whether or not it
    # carries a trailing config lambda. `staticResources("/r", "dir")`
    # keeps the args on the call's own `call_suffix`; the braced form
    # `staticResources("/", "dir") { ... }` parses the args onto an inner
    # `call_expression` instead, so check both.
    private def static_mount_path(call : LibTreeSitter::TSNode, source : String) : String?
      if value = first_string_argument(call, source)
        return value
      end
      first = Noir::TreeSitter.first_named_child(call)
      if first && Noir::TreeSitter.node_type(first) == "call_expression"
        return first_string_argument(first, source)
      end
      nil
    end

    def route_scope_join(prefix : String, suffix : String) : String
      return "/" if prefix.empty? && suffix.empty?
      return suffix if prefix.empty?
      return prefix.rstrip('/') if suffix.empty?
      "#{prefix.rstrip('/')}/#{suffix.lstrip('/')}"
    end
  end
end
