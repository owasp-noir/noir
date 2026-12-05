# Part of Noir::TreeSitterGoRouteExtractor: sub-apps mounted under a
# prefix (Fiber `app.Use("/john", micro)`, `app.Mount("/mnt", micro)`),
# followed by binding instead of by variable name.
module Noir
  module TreeSitterGoRouteExtractor
    # The full prefix of each mounted sub-app, and of each group built on
    # one, for one file: by the start byte of the declaration that binds it,
    # and for the package's package-level variables by name.
    record MountedApps, locals : Hash(UInt32, String), package_vars : Hash(String, String) do
      def empty? : Bool
        locals.empty? && package_vars.empty?
      end
    end

    # An edge of the mount graph: the parent binding (nil when it was not
    # read), the path segment it adds and whether it is a mount.
    alias MountEdge = {String?, String, Bool}

    # The sub-apps one package (`sources`: path -> content) mounts with
    # `<parent>.<mount>(prefix, ..., <app>)`, resolved over the whole
    # package. A binding is keyed `path:start_byte` (`Noir::GoBinding.local`),
    # a package-level variable `pkg:name`, a factory `call:name` and a
    # function parameter `param:function:index` (read from every call site).
    # An app is a `<import>.New(...)` declaration; it is mounted when the
    # `<app>` argument is one, a package-level one or a call of a function
    # that returns one (`*fiber.App`). Each prefix is the parent's prefix
    # plus the segment, so the order of the mount calls does not matter.
    # A binding with two different prefixes, an unread parent or segment, or
    # a cycle is left out, and its routes keep the name map's prefix.
    def sub_app_mounts(sources : Hash(String, String), import_path : String,
                       mount_methods : Array(String), group_method : String = "Group") : Hash(String, MountedApps)
      result = Hash(String, MountedApps).new
      files = sources.select { |_, source| source.includes?(import_path) }
      return result unless files.any? { |_, source| mount_methods.any? { |m| source.includes?(".#{m}(") } }
      builders = Set(String).new
      files.each_value do |source|
        source.scan(/^func\s+(\w+)\s*\(([^)]*)\)/m) { |m| builders << m[1] if m[2].matches?(/\.(?:App|Router)\b/) }
      end
      edges = Hash(String, Array(MountEdge)).new
      apps = Set(String).new
      nodes = [] of {String, UInt32}
      mounts = [] of {String, MountEdge}
      files.each do |path, source|
        Noir::TreeSitter.parse_go(source) do |root|
          aliases = app_import_aliases(root, source, import_path)
          values = collect_string_values(root, source)
          Noir::TreeSitter.walk(root) do |node|
            case Noir::TreeSitter.node_type(node)
            when "short_var_declaration", "var_spec"
              if key = app_binding(node, path, source, aliases, group_method, values, apps, edges)
                nodes << {path, LibTreeSitter.ts_node_start_byte(node)}
                add_mount_edge(edges, "pkg:#{key}", {"#{path}:#{LibTreeSitter.ts_node_start_byte(node)}", "", false}) if package_level?(node)
              end
            when "call_expression"
              mount_call(node, path, source, mount_methods, builders, values, edges, mounts)
            when "function_declaration"
              app_factory(node, path, source, aliases, edges)
            end
          end
        end
      end
      # A mounted `<app>` is a sub-app, directly or through one alias.
      mounts.each do |child, edge|
        if child.starts_with?("pkg:") || child.starts_with?("call:")
          child = edges[child]?.try { |list| list[0][0] if list.size == 1 }
        end
        add_mount_edge(edges, child, edge) if child && apps.includes?(child)
      end

      memo = Hash(String, {String, Bool}?).new
      locals = Hash(String, Hash(UInt32, String)).new
      nodes.each do |path, byte|
        next unless (found = resolve_mount("#{path}:#{byte}", edges, apps, memo, Set(String).new)) && found[1]
        (locals[path] ||= Hash(UInt32, String).new)[byte] = found[0]
      end
      package_vars = Hash(String, String).new
      edges.each_key do |key|
        next unless key.starts_with?("pkg:") && (found = resolve_mount(key, edges, apps, memo, Set(String).new)) && found[1]
        package_vars[key.lchop("pkg:")] = found[0]
      end
      return result if locals.empty? && package_vars.empty?
      files.each_key { |path| result[path] = MountedApps.new(locals[path]? || Hash(UInt32, String).new, package_vars) }
      result
    end

    private def add_mount_edge(edges : Hash(String, Array(MountEdge)), key : String, edge : MountEdge)
      (edges[key] ||= [] of MountEdge) << edge
    end

    # `{full prefix, under a mount}` of a binding, nil when it is not
    # certain: every edge must give the same prefix.
    private def resolve_mount(key : String, edges : Hash(String, Array(MountEdge)), apps : Set(String),
                              memo : Hash(String, {String, Bool}?), visiting : Set(String)) : {String, Bool}?
      return memo[key] if memo.has_key?(key)
      return unless visiting.add?(key)
      list = edges[key]? || [] of MountEdge
      found = list.map do |parent, segment, mount|
        up = parent.try { |p| resolve_mount(p, edges, apps, memo, visiting) }
        {segment.empty? ? up[0] : group_join(up[0], segment), up[1] || mount} if up
      end
      result = if list.empty?
                 {"", false} if apps.includes?(key)
               elsif (all = found.compact).size == found.size && all.map(&.[0]).uniq!.size == 1
                 {all[0][0], all.any?(&.[1])}
               end
      visiting.delete(key)
      memo[key] = result
    end

    # `name := <import>.New(...)` (an app) or `name := <parent>.Group("/p")`
    # (a group on `parent`): the bound name, nil for anything else.
    private def app_binding(node, path, source, aliases, group_method, values, apps, edges) : String?
      names = [] of String
      if Noir::TreeSitter.node_type(node) == "var_spec"
        list = Noir::TreeSitter.field(node, "value")
        Noir::TreeSitter.each_named_child(node) { |c| names << Noir::TreeSitter.node_text(c, source) if Noir::TreeSitter.node_type(c) == "identifier" }
      else
        list = Noir::TreeSitter.field(node, "right")
        Noir::TreeSitter.field(node, "left").try { |left| Noir::TreeSitter.each_named_arg(left) { |c| names << Noir::TreeSitter.node_text(c, source) } }
      end
      return unless names.size == 1 && list && Noir::TreeSitter.named_arg_count(list) == 1
      value = Noir::TreeSitter.first_named_arg(list) || return
      return unless Noir::TreeSitter.node_type(value) == "call_expression"
      function = Noir::TreeSitter.field(value, "function") || return
      return unless Noir::TreeSitter.node_type(function) == "selector_expression"
      operand = Noir::TreeSitter.field(function, "operand") || return
      return unless Noir::TreeSitter.node_type(operand) == "identifier"
      method = Noir::GoBinding.node_field(function, "field", source)
      key = "#{path}:#{LibTreeSitter.ts_node_start_byte(node)}"
      if method == "New" && aliases.includes?(Noir::TreeSitter.node_text(operand, source))
        apps << key
      elsif method == group_method && (args = Noir::TreeSitter.field(value, "arguments")) &&
            (first = Noir::TreeSitter.first_named_arg(args)) && (segment = mount_segment(first, source, values))
        add_mount_edge(edges, key, {mount_ref(operand, node, path, source), segment, false})
      else
        return
      end
      names[0]
    end

    # `<parent>.<mount>(prefix, ..., <app>)`, recorded for its `<app>`, and
    # a call of a function that takes a router, an edge to its parameter.
    private def mount_call(node, path, source, mount_methods, builders, values, edges, mounts)
      function = Noir::TreeSitter.field(node, "function") || return
      args = Noir::TreeSitter.field(node, "arguments") || return
      if Noir::TreeSitter.node_type(function) == "identifier"
        name = Noir::TreeSitter.node_text(function, source)
        return unless builders.includes?(name)
        index = 0
        Noir::TreeSitter.each_named_arg(args) do |arg|
          add_mount_edge(edges, "param:#{name}:#{index}", {mount_ref(arg, node, path, source), "", false})
          index += 1
        end
        return
      end
      return unless Noir::TreeSitter.node_type(function) == "selector_expression"
      return unless mount_methods.includes?(Noir::GoBinding.node_field(function, "field", source))
      operand = Noir::TreeSitter.field(function, "operand") || return
      list = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_arg(args) { |arg| list << arg }
      return unless list.size >= 2 && (child = mount_ref(list.last, node, path, source))
      segment = mount_segment(list.first, source, values)
      parent = mount_ref(operand, node, path, source) if segment && Noir::TreeSitter.node_type(operand) == "identifier"
      mounts << {child, {parent, segment || "", true}}
    end

    # `func NewBilling() *fiber.App` whose every `return` hands back the
    # same local app.
    private def app_factory(node, path, source, aliases, edges)
      result = Noir::GoBinding.node_field(node, "result", source)
      return unless aliases.any? { |name| result == "*#{name}.App" }
      body = Noir::TreeSitter.field(node, "body") || return
      returned = Set(String?).new
      each_return_value(body) do |expr|
        returned << (Noir::TreeSitter.node_type(expr) == "identifier" ? mount_ref(expr, expr, path, source) : nil)
      end
      key = returned.first if returned.size == 1
      return if key.nil? || key.starts_with?("param:")
      add_mount_edge(edges, "call:#{Noir::GoBinding.node_field(node, "name", source)}", {key, "", false})
    end

    # A literal or constant prefix; a `[]string{...}` prefix mounts a
    # sub-app under its first element only.
    private def mount_segment(arg, source, values) : String?
      if Noir::TreeSitter.node_type(arg) == "composite_literal"
        arg = Noir::TreeSitter.field(arg, "body").try { |body| Noir::TreeSitter.first_named_arg(body) } || return
        arg = Noir::TreeSitter.first_named_arg(arg) || return if Noir::TreeSitter.node_type(arg) == "literal_element"
      end
      segment = path_expr_text(arg, source, values) || return
      segment if segment.starts_with?('/') && !segment.includes?(UNREAD_PREFIX) && !segment.includes?(HEURISTIC_PREFIX)
    end

    # The graph key `expr` names at `at` (see `sub_app_mounts`).
    private def mount_ref(expr, at, path, source) : String?
      case Noir::TreeSitter.node_type(expr)
      when "identifier"
        name = Noir::TreeSitter.node_text(expr, source)
        if local = Noir::GoBinding.local(name, at, source)
          local.parameter ? parameter_ref(local.declaration, name, source) : "#{path}:#{LibTreeSitter.ts_node_start_byte(local.declaration)}"
        elsif !function_declares?(name, at, source)
          "pkg:#{name}"
        end
      when "call_expression"
        function = Noir::TreeSitter.field(expr, "function")
        "call:#{Noir::TreeSitter.node_text(function, source)}" if function && Noir::TreeSitter.node_type(function) == "identifier"
      end
    end

    # `param:function:index` for a parameter of a top-level function.
    private def parameter_ref(declaration, name, source) : String?
      list = Noir::TreeSitter.parent(declaration) || return
      function = Noir::TreeSitter.parent(list) || return
      return unless Noir::TreeSitter.node_type(function) == "function_declaration" &&
                    Noir::TreeSitter.field(function, "parameters").try { |p| LibTreeSitter.ts_node_start_byte(p) } == LibTreeSitter.ts_node_start_byte(list)
      index = 0
      Noir::TreeSitter.each_named_arg(list) do |param|
        Noir::TreeSitter.each_named_child(param) do |id|
          next unless Noir::TreeSitter.node_type(id) == "identifier"
          return "param:#{Noir::GoBinding.node_field(function, "name", source)}:#{index}" if LibTreeSitter.ts_node_start_byte(param) == LibTreeSitter.ts_node_start_byte(declaration) && Noir::TreeSitter.node_text(id, source) == name
          index += 1
        end
      end
    end

    # Whether the top-level function around `at` declares `name` in a form
    # `Noir::GoBinding.local` does not read (`for _, name := range`, an
    # `if name := ...;` header), so the name is not the package's.
    private def function_declares?(name : String, at : LibTreeSitter::TSNode, source : String) : Bool
      node = at
      while (up = Noir::TreeSitter.parent(node)) && Noir::TreeSitter.node_type(up) != "source_file"
        node = up
      end
      Noir::TreeSitter.node_text(node, source).matches?(/\b#{Regex.escape(name)}\b[\w \t,]*:=|\bvar\s+#{Regex.escape(name)}\b/)
    end

    # Names the file imports `import_path` (or a `/vN` of it) under.
    private def app_import_aliases(root, source, import_path) : Set(String)
      aliases = Set(String).new
      Noir::TreeSitter.walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "import_spec"
        next unless unquote_like(Noir::GoBinding.node_field(node, "path", source)).matches?(/\A#{Regex.escape(import_path)}(?:\/v\d+)?\z/)
        name = Noir::GoBinding.node_field(node, "name", source)
        aliases << (name.empty? ? import_path.split('/').last : name) unless {"_", "."}.includes?(name)
      end
      aliases
    end
  end
end
