# Expand a `.mount(base, routes)` call that runs once per row of a literal table.
# A loop this cannot evaluate in full yields nothing: the ordinary pass stays.
module Analyzer::Rust::IteratedMounts
  private alias TS = Noir::TreeSitter
  private alias Node = LibTreeSitter::TSNode

  # A parsed file. Its nodes and bindings live as long as the parse block.
  private record MountSite, path : String, source : String, root : Node, regions : Array(Tuple(Int32, Int32)),
    bindings : Noir::RustBindings, maps : Noir::RustRocketBase?, imports : Hash(UInt32, Noir::RustUseImports::Imports),
    exposed : ExposedTree? = nil

  # The tree of the mounting file with its `vec!` tables readable as arrays,
  # parsed once for all its loops.
  private class ExposedTree
    property site : MountSite?
    # Start of an outermost loop => whether its text can skip a row.
    getter escapes = {} of UInt32 => Bool
  end

  # An argument with the file it was written in. `called` marks the path of
  # a collector function that the mount call invokes without arguments.
  private record MountValue, node : Node, site : MountSite, called : Bool = false do
    def parts
      {node, called, site.path, site.source, site.root, site.regions, site.bindings, site.maps, site.imports}
    end
  end
  private alias MountParts = Tuple(Node, Bool, String, String, Node, Array(Tuple(Int32, Int32)), Noir::RustBindings, Noir::RustRocketBase?, Hash(UInt32, Noir::RustUseImports::Imports))

  # Values of loop names by file, owning loop and name.
  private alias MountRow = Hash(Tuple(String, UInt32, String), MountValue)
  private record MountLoop, start : UInt32, table : Node, names : Array(String?), tuple : Bool

  MAX_ITERATED_MOUNTS = 256
  # Jumps can skip rows, and local items can shadow a loop name.
  LOOP_ESCAPE_RE = /(?<!')\b(?:return|break|continue|yield|const|static|use|mod|macro_rules)\b|\bfn\s+\w|\?/

  MACRO_CALL_RE  = /\b(\w+)\s*!\s*[(\[{]/
  MACRO_RULES_RE = /\bmacro_rules\s*!\s*(\w+)/
  @project_macros : Set(String)? = nil

  ITERATION_RE = /\bfor\b[^;{]*\bin\b|\bfold\s*\(/

  private def with_exposed_tree(site, &)
    return yield site unless site.source.includes?("mount") && site.source.matches?(ITERATION_RE)
    exposed = ExposedTree.new
    with_route_file(site.path, site.source, expose_route_vectors(site.source)) do |*file|
      exposed.site = MountSite.new(site.path, site.source, *file, exposed: exposed)
      yield site.copy_with(exposed: exposed)
    end
  end

  # With `bare`, a row whose base is unknown keeps the attribute paths, so
  # the rows that are known do not hide it.
  private def iterated_mounts(call, args, site, bare, &block : String, Array(Node), *MountParts ->) : Bool
    loops, mounted, unknown = mount_loops(call, site) || return(false), false, false
    expand_rows(loops, site, MountRow.new, 1) do |row|
      routes = iterated_routes(args[1], site, row) || next
      prefix = extract_mount_prefix(args[0], site, row)
      next unknown = true unless prefix
      mounted = true
      block.call(prefix, args, *routes.parts)
    end
    if bare && mounted && unknown
      expand_rows(loops, site, MountRow.new, 1) do |row|
        next if extract_mount_prefix(args[0], site, row)
        iterated_routes(args[1], site, row).try { |routes| block.call("/", args, *routes.parts) }
      end
    end
    mounted
  end

  # The loops whose names the arguments use, if nothing in them can skip a row.
  private def mount_loops(call, site) : Array(MountLoop)?
    owners = loop_owners(TS.field(call, "arguments") || return, site)
    return if owners.empty?
    loops, cursor = owners.values.map { |owner| mount_loop(owner, site) || return }, call
    until owners.empty?
      cursor = TS.parent(cursor) || return
      case TS.node_type(cursor)
      when "for_expression", "closure_expression"
        return unless owners.delete(start_of(cursor))
      when "if_expression", "match_expression", "while_expression", "loop_expression", "binary_expression", "function_item"
        return
      end
    end
    loops.sort_by!(&.start) unless row_escape?(cursor, site)
  end

  private def row_escape?(loop_node, site) : Bool
    escapes = site.exposed.try(&.escapes) || {} of UInt32 => Bool
    escapes.fetch(start_of(loop_node)) do |start|
      text = Noir::RustCodeView.byte_view(TS.node_text(loop_node, site.source))
      escapes[start] = text.matches?(LOOP_ESCAPE_RE) || text.scan(MACRO_CALL_RE).any? { |call| project_macros.includes?(call[1]) }
    end
  end

  # A macro of the project can hide a jump, wherever it is defined.
  private def project_macros : Set(String)
    @project_macros ||= accepted_rust_files.each_with_object(Set(String).new) do |file, names|
      source = read_file_content(file)
      source.scan(MACRO_RULES_RE) { |rule| names << rule[1] } if source.includes?("macro_rules")
    end
  end

  private def start_of(node) : UInt32
    LibTreeSitter.ts_node_start_byte(node)
  end

  private def loop_owners(node, site, owners = {} of UInt32 => Node, seen = Set(UInt32).new) : Hash(UInt32, Node)
    case TS.node_type(node)
    when "macro_invocation", "scoped_identifier"
    when "identifier"
      value = site.bindings.resolve(node)
      if TS.node_type(value) != "identifier"
        loop_owners(value, site, owners, seen) if seen.add?(start_of(value))
      elsif owner = loop_owner(value, site)
        owners[start_of(owner)] = owner
      end
    else
      TS.each_named_child(node) { |child| loop_owners(child, site, owners, seen) }
    end
    owners
  end

  # The nearest loop or closure that binds a name no `let` defines.
  private def loop_owner(identifier, site) : Node?
    return if site.bindings.lookup(identifier)
    owner = binder(name_of(identifier, site), identifier, site)
    owner if owner && TS.node_type(owner).in?("for_expression", "closure_expression")
  end

  # The `let`, loop, closure, match, condition or function that binds a name.
  private def binder(name, node, site) : Node?
    cursor = node
    while scope = site.bindings.lexical_parent(cursor)
      holders = [] of Node
      case TS.node_type(scope)
      when "function_item" then return scope
      when "block", "if_expression", "while_expression"
        {scope, TS.field(scope, "condition")}.each do |list|
          TS.each_named_child(list) { |item| holders << item if TS.node_type(item).in?("let_declaration", "let_condition") } if list && TS.node_type(cursor) != "else_clause"
        end
        holders.select! { |item| LibTreeSitter.ts_node_end_byte(item) <= start_of(node) && !RustEngine.inside_test_region?(item, site.regions) }
      when "for_expression" then holders << scope if TS.field(scope, "body") == cursor
      else                       holders << scope
      end
      holders.reverse_each do |holder|
        next unless Noir::RustBindings.pattern_binds?(TS.field(holder, "pattern") || TS.field(holder, "parameters"), site.source, name)
        return TS.node_type(holder) == "match_arm" ? TS.parent(holder).try { |arms| TS.parent(arms) } : holder
      end
      cursor = scope
    end
  end

  private def mount_loop(owner, site) : MountLoop?
    pattern, table = TS.field(owner, "pattern"), TS.field(owner, "value")
    if TS.node_type(owner) == "closure_expression"
      return unless (callee = closure_callee(owner)) && TS.field(callee, "field").try { |name| TS.node_text(name, site.source) } == "fold"
      pattern, table = closure_row(owner), TS.field(callee, "value")
    end
    return unless pattern && table
    pattern = TS.first_named_arg(pattern) || return if TS.node_type(pattern) == "reference_pattern"
    tuple = TS.node_type(pattern) == "tuple_pattern"
    # `_` is an anonymous token here, but it takes a position.
    items = tuple ? Array.new(LibTreeSitter.ts_node_child_count(pattern)) { |i| LibTreeSitter.ts_node_child(pattern, i) } : [pattern]
    names = items.reject { |item| TS.node_type(item).in?("(", ")", ",", "line_comment", "block_comment") }.map do |item|
      return unless TS.node_type(item).in?("_", "identifier")
      name_of(item, site) if TS.node_type(item) == "identifier"
    end
    MountLoop.new(start_of(owner), table, names, tuple)
  end

  private def closure_row(closure) : Node?
    row = TS.field(closure, "parameters") || return
    TS.each_named_arg(row) { |param| row = param }
    TS.field(row, "pattern") || row
  end

  private def closure_callee(closure) : Node?
    TS.parent(closure).try { |args| TS.parent(args) }.try { |call| TS.field(call, "function") }
  end

  # Leaving out the name of a `for` loop would invent a prefix.
  private def iterated_segment?(node, site) : Bool
    32.times do
      node = site.bindings.resolve(node)
      case TS.node_type(node)
      when "identifier"
        return loop_owner(node, site).try { |owner| TS.node_type(owner) } == "for_expression"
      when "reference_expression", "unary_expression"
        node = TS.first_named_arg(node) || return false
      when "call_expression"
        fn = TS.field(node, "function") || return false
        return false unless TS.field(fn, "field").try { |name| TS.node_text(name, site.source) }.in?("as_str", "as_ref", "clone", "to_string", "to_owned")
        node = TS.field(fn, "value") || return false
      else
        return false
      end
    end
    false
  end

  private def name_of(identifier, site) : String
    TS.node_text(identifier, site.source).lchop("r#")
  end

  private def expand_rows(loops, site, row, count, &block : MountRow ->) : Nil
    return block.call(row) unless current = loops.first?
    table_rows(current.table, site) do |items, origin|
      next if (total = count * items.size) > MAX_ITERATED_MOUNTS
      rows = items.compact_map do |item|
        cells = current.tuple ? tuple_cells(MountValue.new(item, origin), row) : [MountValue.new(item, origin)]
        next unless cells && cells.size == current.names.size
        bound = row.dup
        current.names.each_with_index { |name, index| bound[{site.path, current.start, name}] = cells[index] if name }
        bound
      end
      rows.each { |bound| expand_rows(loops[1..], site, bound, total, &block) } if rows.size == items.size
    end
  end

  private def tuple_cells(value, row, depth = 0, cells = [] of MountValue) : Array(MountValue)?
    tuple = iterated_value(value.node, value.site, row, depth) || return
    return unless TS.node_type(tuple.node) == "tuple_expression"
    TS.each_named_arg(tuple.node) { |cell| cells << MountValue.new(cell, tuple.site) }
    cells
  end

  # Follow a table expression to its literal array, in whichever file holds
  # it. Adaptors that can drop, reorder or change rows end the search.
  private def table_rows(node, site, depth = 0, &block : Array(Node), MountSite ->) : Nil
    return if depth > 16
    node = site.bindings.resolve(node)
    case TS.node_type(node)
    when "array_expression"
      return if TS.field(node, "length") || TS.node_has_error?(node)
      test_only, items = false, [] of Node
      TS.each_named_arg(node) do |item|
        attribute = TS.node_type(item) == "attribute_item"
        items << item unless attribute || test_only
        test_only = attribute && (test_only || Noir::RustCfg.test_only_attribute?(TS.node_text(item, site.source)))
      end
      block.call(items, site)
    when "reference_expression"
      # The first child of a mutable borrow is its specifier, not a table.
      TS.first_named_arg(node).try { |value| table_rows(value, site, depth + 1, &block) }
    when "call_expression"
      fn = TS.field(node, "function") || return
      return unless factory_args(node).empty?
      return table_item(fn, site, RustEngine::RustItemKind::Fn, depth, &block) unless field = TS.field(fn, "field")
      return unless TS.node_text(field, site.source).in?("iter", "into_iter", "cloned", "copied", "clone")
      TS.field(fn, "value").try { |value| table_rows(value, site, depth + 1, &block) }
    when "identifier", "scoped_identifier"
      table_item(node, site, RustEngine::RustItemKind::Table, depth, &block)
    when "macro_invocation"
      tokens = find_named_child(node, "token_tree") || return
      return unless TS.field(node, "macro").try { |name| TS.node_text(name, site.source) }.in?("vec", "std::vec")
      with_table_tree(site.path, site.source, site) do |origin|
        array = LibTreeSitter.ts_node_named_descendant_for_byte_range(origin.root, start_of(tokens), LibTreeSitter.ts_node_end_byte(tokens))
        table_rows(array, origin, depth + 1, &block) if TS.node_type(array) == "array_expression"
      end
    end
  end

  # A module-level table, or a function whose body is only the table expression.
  private def table_item(ref, site, kind, depth, &block : Array(Node), MountSite ->) : Nil
    return unless TS.node_type(ref).in?("identifier", "scoped_identifier")
    name = collector_path(ref, site.source)
    return if site.bindings.locally_bound?(ref) || rust_block_scoped?(ref, name.partition("::")[0], site.source)
    file, leaf = resolve_rust_item(name, site.path, kind) || return
    return if !accepted_rust_files.includes?(file) || (file == site.path && block_glob?(ref, site.source))
    start = (kind.fn? ? rust_imports(file).fns[leaf]?.try(&.start) : rust_imports(file).tables[leaf]?) || return
    with_table_tree(file, read_file_content(file), site) do |origin|
      item = nil.as(Node?)
      TS.each_named_child(origin.root) { |child| item = child if start_of(child) == start }
      next if item.nil? || find_named_child(item, "mutable_specifier")
      value = TS.field(item, kind.fn? ? "body" : "value") || next
      if params = TS.field(item, "parameters")
        next unless TS.named_arg_count(params) == 0 && TS.named_arg_count(value) == 1
        value = TS.first_named_arg(value) || next
      end
      table_rows(value, origin, depth + 1, &block)
    end
  end

  # A glob import in a function hides the items of its file.
  private def block_glob?(node, source) : Bool
    while node = TS.parent(node)
      next unless TS.node_type(node) == "block"
      TS.each_named_child(node) do |item|
        return true if TS.node_type(item) == "use_declaration" && TS.node_text(item, source).includes?('*')
      end
    end
    false
  end

  private def with_table_tree(path, source, site, &)
    if path == site.path && (open = site.exposed.try(&.site))
      return yield open
    end
    with_route_file(path, source, expose_route_vectors(source)) { |*file| yield MountSite.new(path, source, *file) }
  end

  # Substitute loop names and strip what keeps the value. nil is a local
  # name without a known value, never a module item in its place.
  private def iterated_value(node, site, row, depth = 0) : MountValue?
    return if depth > 32
    node = site.bindings.resolve(node)
    case TS.node_type(node)
    when "identifier"
      if owner = loop_owner(node, site)
        value = row[{site.path, start_of(owner), name_of(node, site)}]? || return
        return iterated_value(value.node, value.site, row, depth + 1)
      end
      # Keep a mutable vector: the collector checks how it is filled.
      return if site.bindings.locally_bound?(node) && !site.bindings.lookup(node)
    when "reference_expression", "unary_expression", "type_cast_expression"
      return if find_named_child(node, "mutable_specifier") || TS.node_text(node, site.source).starts_with?(/[-!]/)
      return iterated_value(TS.first_named_arg(node) || return, site, row, depth + 1)
    when "call_expression"
      clone_receiver(node, site.source).try { |receiver| return iterated_value(receiver, site, row, depth + 1) }
    when "field_expression"
      tuple = TS.field(node, "value") || return
      index = TS.field(node, "field").try { |field| TS.node_text(field, site.source).to_i? } || return
      cell = tuple_cells(MountValue.new(tuple, site), row, depth + 1).try(&.[index]?) || return
      return iterated_value(cell.node, cell.site, row, depth + 1)
    end
    MountValue.new(node, site)
  end

  # Arguments of a collector call can select a different list per row.
  private def iterated_routes(node, site, row) : MountValue?
    value = iterated_value(node, site, row) || return
    case TS.node_type(value.node)
    when "array_expression"
      return unless loop_owners(value.node, value.site).empty?
    when "call_expression"
      return value if value.site.maps.try(&.mapped_list(value.node))
      return unless factory_args(value.node).empty?
      callee = iterated_value(TS.field(value.node, "function") || return, value.site, row) || return
      return if callee.site.bindings.locally_bound?(callee.node) || !TS.node_type(callee.node).in?("identifier", "scoped_identifier")
      return MountValue.new(callee.node, callee.site, called: true)
    end
    value
  end
end
