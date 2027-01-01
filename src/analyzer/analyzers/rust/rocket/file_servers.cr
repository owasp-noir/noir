require "uri"

# A mounted FileServer has no Rust handler function: its URLs are the files
# of a directory. Read the directory only where the source pins it down.
module Analyzer::Rust::FileServers
  private alias TS = Noir::TreeSitter
  private alias Node = LibTreeSitter::TSNode

  record FileMount, root : String, index : Bool, dotfiles : Bool, single_file : Bool
  # What each block of one parsed file imports and declares, by its start.
  record FileScope, path : String, source : String, bindings : Noir::RustBindings,
    imports : Hash(UInt32, Noir::RustUseImports::Imports) = {} of UInt32 => Noir::RustUseImports::Imports,
    items : Hash(UInt32, Set(String)) = {} of UInt32 => Set(String),
    functions : Hash(UInt32, Set(String)) = {} of UInt32 => Set(String)

  # Names a glob import can supply, with the module that owns them.
  GLOB_OWNERS = {
    "FileServer" => "rocket::fs", "Options" => "rocket::fs", "relative" => "rocket::fs",
    "fs" => "rocket", "Path" => "std::path", "PathBuf" => "std::path",
  }
  NAMED_ITEMS  = %w[struct_item enum_item union_item type_item trait_item mod_item macro_definition]
  PATH_METHODS = %w[into to_owned to_string to_path_buf as_path as_str as_ref clone]
  PATH_TYPES   = %w[std::path::Path::new std::path::PathBuf::from String::from std::string::String::from]
  FILE_OPTIONS = %w[None Index DotFiles NormalizeDirs IndexFile Missing]
  MAX_DEPTH    = 16

  @file_mounts = [] of Tuple(String, FileMount)
  @static_files = {} of String => Array(String)
  @constant_paths = {} of Tuple(String, String) => String?
  @library_dirs = {} of String => Bool

  private def file_server(node, scope) : FileMount?
    return unless scope.source.includes?("FileServer")
    call = server_call(node, scope) || return
    fn = TS.field(call, "function") || return
    args = factory_args(call)
    options = case {lexical_path(TS.node_text(fn, scope.source), fn, scope), args.size}
              when {"rocket::fs::FileServer::from", 1} then %w[Index]
              when {"rocket::fs::FileServer::new", 2}  then file_options(args[1], scope)
              else                                          return
              end
    root = file_root(args[0], scope) || return
    # Every option set serves ordinary files of a directory. Anything more
    # needs options that could be read.
    options ||= [] of String
    single = static_files(root).any? { |file| Noir::PathScope.expand(file) == root }
    return if single && !options.includes?("IndexFile")
    FileMount.new(root, options.includes?("Index"), options.includes?("DotFiles"), single)
  end

  # The call that builds the value, below calls that keep its directory.
  private def server_call(node, scope) : Node?
    call = file_value(node, scope) || return
    MAX_DEPTH.times do
      return unless TS.node_type(call) == "call_expression"
      fn = TS.field(call, "function") || return
      method = TS.field(fn, "field") || return call
      return unless TS.node_text(method, scope.source).in?("rank", "clone", "into")
      call = file_value(TS.field(fn, "value") || return, scope) || return
    end
    nil
  end

  private def server_helper(node, scope) : String?
    call = server_call(node, scope) || return
    ref = collector_ref(call, scope.source) || return
    ref unless local_name?(TS.field(call, "function") || return, ref.partition("::")[0], scope)
  end

  # Helpers are looked up among the items of a module. A local, a nested
  # function or a block-level import of the same name hides those.
  private def local_name?(node, name, scope) : Bool
    return true if TS.node_type(node) == "identifier" && scope.bindings.locally_bound?(node)
    cursor = node
    while cursor = TS.parent(cursor)
      next unless TS.node_type(cursor) == "block"
      imports = block_imports(cursor, scope)
      return true if imports.names.has_key?(name) || imports.ambiguous.includes?(name) || !imports.globs.empty?
      return true if block_items(cursor, scope).includes?(name) || block_functions(cursor, scope).includes?(name)
    end
    false
  end

  private def block_imports(block, scope) : Noir::RustUseImports::Imports
    scope.imports[LibTreeSitter.ts_node_start_byte(block)] ||= Noir::RustUseImports.parse(block, scope.source)
  end

  private def block_items(block, scope) : Set(String)
    scope.items[LibTreeSitter.ts_node_start_byte(block)] ||= item_names(block, NAMED_ITEMS, scope.source)
  end

  private def block_functions(block, scope) : Set(String)
    scope.functions[LibTreeSitter.ts_node_start_byte(block)] ||= item_names(block, ["function_item"], scope.source)
  end

  private def item_names(block, types, source) : Set(String)
    names = Set(String).new
    TS.each_named_child(block) do |item|
      next unless TS.node_type(item).in?(types)
      TS.field(item, "name").try { |ident| names << TS.node_text(ident, source).lchop("r#") }
    end
    names
  end

  # A helper is a file server only when that is all it can return: a server
  # it builds, or the result of one other helper.
  private def returned_file_server(function, scope, routes)
    tail = factory_tail(function) || return
    return unless TS.node_type(tail).in?("call_expression", "identifier", "parenthesized_expression")
    code = Noir::RustCodeView.byte_view(TS.node_text(function, scope.source))
    return if code.matches?(/\b(?:return|cfg|cfg_attr)\b/)
    if file = file_server(tail, scope)
      routes.files << file
    elsif ref = server_helper(tail, scope)
      routes.returned << ref
    end
  end

  # Other calls in a helper are not followed: one of several servers it can
  # choose from, or one it builds and drops, is not mounted.
  private def mount_file_server(prefix, routes, collectors)
    MAX_DEPTH.times do
      routes.files.each { |file| @file_mounts << {prefix, file} }
      ref = routes.returned.first? || return
      routes = collectors[route_key(ref, routes)]? || return
    end
  end

  # Follow immutable locals. One of several cfg alternatives is not certain.
  private def file_value(node, scope) : Node?
    32.times do
      case TS.node_type(node)
      when "identifier"
        unless binding = scope.bindings.lookup(node)
          return scope.bindings.locally_bound?(node) ? nil : node
        end
        value = binding.value || return
        return if cfg_item?(TS.parent(value), scope.source)
        node = value
      when "parenthesized_expression"
        node = TS.first_named_arg(node) || return
      when "reference_expression"
        node = TS.field(node, "value") || return
      else
        return node
      end
    end
    nil
  end

  private def cfg_item?(item, source) : Bool
    return false unless item && (parent = TS.parent(item))
    conditional = false
    TS.each_named_arg(parent) do |child|
      return conditional if child == item
      attribute = TS.node_type(child) == "attribute_item"
      conditional = attribute && (conditional || TS.node_text(child, source).includes?("cfg"))
    end
    false
  end

  # Expand the first segment in the nearest scope that names it. A project
  # item of the same name hides the import and yields no path.
  private def lexical_path(text, node, scope) : String
    ref = Noir::RustCodeView.byte_view(text, comments_only: true).gsub(/\s+|r#/, "")
    return ref.lchop("::") if ref.starts_with?("::")
    head, _, rest = ref.partition("::")
    cursor = node
    while cursor = TS.parent(cursor)
      type = TS.node_type(cursor)
      next unless type.in?("block", "declaration_list", "source_file")
      imports = type == "source_file" ? rust_imports(scope.path, scope.source) : block_imports(cursor, scope)
      if target = imports.names[head]?
        return rest.empty? ? target : "#{target}::#{rest}"
      end
      return "" if imports.ambiguous.includes?(head) || block_items(cursor, scope).includes?(head)
      if (owner = GLOB_OWNERS[head]?) && imports.globs.includes?(owner)
        return "#{owner}::#{ref}"
      end
      parent = TS.parent(cursor)
      break if parent && TS.node_type(parent) == "mod_item" && !imports.globs.includes?("super")
    end
    ref
  end

  private def file_options(node, scope, depth = 0) : Array(String)?
    return if depth > MAX_DEPTH
    node = file_value(node, scope) || return
    case TS.node_type(node)
    when "binary_expression"
      operator = TS.field(node, "operator") || return
      return unless TS.node_text(operator, scope.source) == "|"
      left = file_options(TS.field(node, "left") || return, scope, depth + 1) || return
      right = file_options(TS.field(node, "right") || return, scope, depth + 1) || return
      left + right
    when "scoped_identifier"
      name = lexical_path(TS.node_text(node, scope.source), node, scope).lchop?("rocket::fs::Options::") || return
      [name] if FILE_OPTIONS.includes?(name)
    when "call_expression"
      fn = TS.field(node, "function") || return
      %w[Index] if lexical_path(TS.node_text(fn, scope.source), fn, scope) == "rocket::fs::Options::default"
    end
  end

  # A relative path depends on where the server is started. Accept it only
  # when a single candidate directory has scanned files.
  private def file_root(node, scope) : String?
    dir = file_path(node, scope) || return
    roots = Path.new(dir).absolute? ? [dir] : working_dirs(scope.path).map { |cwd| "#{cwd}/#{dir}" }
    roots = roots.map { |root| Noir::PathScope.normalize_root(root) }.uniq!
    roots.select! { |root| within_scan_base?(root) && !static_files(root).empty? }
    roots.first if roots.size == 1
  end

  # A library runs in the directory of whichever crate links it.
  private def working_dirs(path) : Array(String)
    own = manifest_dir(path) || return [] of String
    workspace = crate_scope_for(path)
    library = library_dir?(own)
    cargo_manifest_dirs.compact_map do |dir, is_workspace|
      next dir if dir == own || (library && Noir::PathScope.under_normalized_root?(dir, workspace))
      dir if is_workspace && Noir::PathScope.under_normalized_root?(own, dir)
    end
  end

  private def library_dir?(dir) : Bool
    @library_dirs.fetch(dir) do
      bins = File.join(dir, "src", "bin", "")
      manifest = get_files_by_basename("Cargo.toml").find { |file| File.dirname(Noir::PathScope.expand(file)) == dir }
      @library_dirs[dir] = !rust_rs_files.has_key?(File.join(dir, "src", "main.rs")) &&
                           rust_rs_files.each_key.none?(&.starts_with?(bins)) &&
                           !manifest.try { |file| read_file_content(file).matches?(/^\s*\[\[\s*bin\s*\]\]/m) }
    end
  end

  private def manifest_dir(path) : String?
    nearest_manifest_dir(File.dirname(Noir::PathScope.expand(path))).presence
  end

  private def file_path(node, scope, depth = 0) : String?
    return if depth > MAX_DEPTH
    node = file_value(node, scope) || return
    case TS.node_type(node)
    when "macro_invocation"
      name = TS.field(node, "macro") || return
      tree = find_named_child(node, "token_tree") || return
      macro_path(TS.node_text(name, scope.source), tree, scope, depth + 1)
    when "call_expression"
      fn = TS.field(node, "function") || return
      args = factory_args(node)
      if method = TS.field(fn, "field")
        base = file_path(TS.field(fn, "value") || return, scope, depth + 1) || return
        name = TS.node_text(method, scope.source)
        return base if args.empty? && name.in?(PATH_METHODS)
        return unless name == "join" && args.size == 1
        child = file_path(args[0], scope, depth + 1) || return
        Path.new(child).absolute? ? child : "#{base}/#{child}"
      elsif args.size == 1 && lexical_path(TS.node_text(fn, scope.source), fn, scope).in?(PATH_TYPES)
        file_path(args[0], scope, depth + 1)
      end
    when "string_literal", "raw_string_literal", "identifier", "scoped_identifier"
      resolve_rust_str(node, scope.source, scope.path) || constant_path(node, scope, depth + 1)
    end
  end

  # Macro arguments are bare tokens: a name before a token tree is a call.
  private def macro_path(name, tree, scope, depth) : String?
    return if depth > MAX_DEPTH
    parts = [] of String
    ref = ""
    TS.each_named_arg(tree) do |token|
      text = TS.node_text(token, scope.source)
      case TS.node_type(token)
      when "identifier"
        ref = ref.empty? ? text : "#{ref}::#{text}"
      when "token_tree"
        parts << (macro_path(ref, token, scope, depth + 1) || return)
        ref = ""
      when "string_literal", "raw_string_literal"
        parts << (Noir::RustStringLiteral.from_node(token, scope.source) || return)
      else
        return
      end
    end
    return unless ref.empty?
    case lexical_path(name, tree, scope).sub(/\A(?:std|core)::/, "")
    when "concat"
      parts.join
    when "env"
      manifest_dir(scope.path) if parts.first? == "CARGO_MANIFEST_DIR"
    when "rocket::fs::relative"
      manifest_dir(scope.path).try { |dir| "#{dir}/#{parts[0]}" } if parts.size == 1
    end
  end

  # The shared resolver skips constants with a macro value. Evaluate one in
  # its own file, where CARGO_MANIFEST_DIR names that file's crate.
  private def constant_path(node, scope, depth) : String?
    return unless TS.node_type(node).in?("identifier", "scoped_identifier")
    ref = TS.node_text(node, scope.source).gsub(/\s+|r#/, "").lchop("::")
    return if rust_block_scoped?(node, ref.partition("::")[0], scope.source)
    key = route_key(ref, Rocket::RouteList.new(scope.path, "", nil))
    cached = {key[0], "#{key[1]}\0#{key[2]}"}
    return @constant_paths[cached] if @constant_paths.has_key?(cached)
    @constant_paths[cached] = nil # a cycle has no value
    @constant_paths[cached] = constant_value(*key, depth)
  end

  private def constant_value(file, modules, name, depth) : String?
    modules.split("::", remove_empty: true).each_with_index do |segment, i|
      child = segment == "super" ? rust_parent_module(file) : rust_child_module(file, segment)
      if child.nil? && i == 0 && !rust_imports(file).mods.includes?(segment)
        child = rust_crate_roots[0]["#{crate_scope_for(file)}\0#{segment}"]?
      end
      file = child || return
    end
    source = read_file_content(file)
    TS.parse_rust(source) do |root|
      regions = RustEngine.collect_cfg_test_regions(source)
      values = [] of Node
      TS.each_named_child(root) do |item|
        next unless TS.node_type(item).in?("const_item", "static_item")
        next if RustEngine.inside_test_region?(item, regions)
        ident = TS.field(item, "name") || next
        next unless TS.node_text(ident, source).lchop("r#") == name
        return if find_named_child(item, "mutable_specifier")
        values << (TS.field(item, "value") || return)
      end
      return unless values.size == 1
      bindings = Noir::RustBindings.new(source, regions, immutable_only: true)
      return file_path(values[0], FileScope.new(file, source, bindings), depth)
    end
    nil
  end

  # Handlers keep a base whose unknown segments were dropped. Without a
  # handler there is nothing to report under a guessed base.
  private def exact_prefix?(node, scope) : Bool
    MAX_DEPTH.times do
      node = file_value(node, scope) || return false
      fn = TS.field(node, "function") || return true
      receiver = TS.field(fn, "value") || return true
      node = file_value(receiver, scope) || return false
      next unless TS.node_type(node) == "array_expression"
      TS.each_named_arg(node) do |part|
        return false unless file_value(part, scope) && mount_segment(part, scope.source, scope.path, scope.bindings)
      end
      return true
    end
    false
  end

  private def static_files(root) : Array(String)
    @static_files[root] ||= CodeLocator.instance.static_files_under(root).sort!
  end

  # An attribute route outranks a FileServer, so its endpoint stays.
  private def append_file_servers
    return if @file_mounts.empty?
    served = result.map { |endpoint| {endpoint.method, endpoint.url} }.to_set
    @file_mounts.each do |prefix, mount|
      # Rocket refuses to mount on a parameter and drops a query.
      next if prefix.matches?(/[?<]/)
      static_files(mount.root).each do |file|
        relative = mount.single_file ? "" : Noir::PathScope.relative_under(file, mount.root)
        next unless served_path?(relative, mount.dotfiles)
        urls = [Noir::URLPath.join(prefix, URI.encode_path(relative), :rooted_mount)]
        if mount.index && File.basename(relative) == "index.html"
          urls << "#{urls[0].rchop("index.html").rstrip('/')}/"
        end
        urls.each do |url|
          next unless served.add?({"GET", url})
          result << Endpoint.new(url, "GET", Details.new(PathInfo.new(file)))
        end
      end
    end
  end

  # Segments::to_path_buf rejects these names before any file is opened.
  private def served_path?(relative, dotfiles) : Bool
    relative.split('/').none? do |segment|
      segment.starts_with?('*') || segment.ends_with?(':') || segment.ends_with?('<') || segment.ends_with?('>') ||
        (!dotfiles && segment.starts_with?('.'))
    end
  end
end
