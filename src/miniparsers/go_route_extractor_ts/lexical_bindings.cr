# Part of Noir::TreeSitterGoRouteExtractor: a name read at the declaration
# that reaches it, instead of any same-named binding in the package.
module Noir::TreeSitterGoRouteExtractor
  # Seeded by an analyzer whose string map holds package-level bindings
  # only (chi and static mounts). An identifier is then read from the declaration in scope at
  # its use: `base := cfg.Load().BasePath + "/v1"` keeps its literal tail
  # for `r.Route(base, ...)`, and `base := "/lita"` in another function no
  # longer stands in for it. Package constants and variables, other
  # packages' exports and range variables still come from the map.
  LEXICAL_BINDINGS = "\u{FDD0}lexical"
  # Marks a name whose value a `range` over a literal []string bound.
  RANGE_BOUND = "\u{FDD0}range:"

  alias LexicalAST = Noir::TreeSitter

  # The declaration of a name in scope at a use. `value` is nil when it has
  # no single expression to read: a parameter, `var x T`, a compound
  # assignment, a multi-value call. `range` marks a range variable.
  record LexicalBinding, declaration : LibTreeSitter::TSNode, value : LibTreeSitter::TSNode?, range : Bool = false

  private def lexical_string(node : LibTreeSitter::TSNode, name : String, source : String,
                             values : Hash(String, String), depth : Int32, partial : Bool) : String?
    binding = lexical_binding(node, name, source)
    unless binding
      return values[name]? || (partial ? package_tail(node, name, source, values, depth) : nil)
    end
    # A range variable reads only the value its loop bound; a package
    # binding of the same name is not it.
    return (values.has_key?(RANGE_BOUND + name) ? values[name]? : nil) if binding.range
    value = binding.value || return
    return if reassigned?(binding.declaration, node, name, source)
    string_expr_text(value, source, values, depth + 1, partial)
  end

  # The value a local `name := v` gave `name` at `use`, when nothing may
  # assign it again before the use. Nil for a parameter, a range or
  # multi-value binding, a plain `=` assignment, or a package-level name.
  def local_initializer(use : LibTreeSitter::TSNode, name : String, source : String) : LibTreeSitter::TSNode?
    binding = lexical_binding(use, name, source) || return
    return if binding.range || LexicalAST.node_type(binding.declaration) != "short_var_declaration"
    value = binding.value || return
    value unless reassigned?(binding.declaration, use, name, source)
  end

  # Nearest declaration first: earlier statements of each enclosing block
  # (a `{}` block or a `case`/`default` clause, which holds its statements
  # itself), then an `if`/`switch`/`for` header, then the function's
  # parameters. Nil at package level.
  private def lexical_binding(node : LibTreeSitter::TSNode, name : String, source : String) : LexicalBinding?
    child = node
    while parent = LexicalAST.parent(child)
      case LexicalAST.node_type(parent)
      when "block", "statement_list", "expression_case", "type_case", "default_case", "communication_case"
        found = nil
        LexicalAST.each_named_child(parent) do |statement|
          break if LibTreeSitter.ts_node_start_byte(statement) >= LibTreeSitter.ts_node_start_byte(child)
          statement_binding(statement, name, source).try { |binding| found = binding }
        end
        return found if found
      when "if_statement", "expression_switch_statement", "type_switch_statement"
        header = LexicalAST.field(parent, "initializer")
        if header && header.id != child.id && (binding = statement_binding(header, name, source))
          return binding
        end
        alias_list = LexicalAST.field(parent, "alias") if LexicalAST.node_type(parent) == "type_switch_statement"
        return LexicalBinding.new(parent, nil) if alias_list && lexical_index(alias_list, name, source)
      when "for_statement"
        if LexicalAST.field(parent, "body").try(&.id) == child.id
          LexicalAST.each_named_child(parent) do |clause|
            case LexicalAST.node_type(clause)
            when "for_clause"
              header = LexicalAST.field(clause, "initializer")
              binding = header.try { |h| statement_binding(h, name, source) }
              return binding if binding
            when "range_clause"
              left = LexicalAST.field(clause, "left")
              return LexicalBinding.new(clause, nil, range: true) if left && lexical_index(left, name, source)
            end
          end
        end
      when "function_declaration", "method_declaration", "func_literal"
        {"parameters", "receiver", "result"}.each do |key|
          next unless list = LexicalAST.field(parent, key)
          LexicalAST.each_named_child(list) do |param|
            LexicalAST.each_named_child(param) do |id|
              return LexicalBinding.new(param, nil) if LexicalAST.node_type(id) == "identifier" && LexicalAST.node_text(id, source) == name
            end
          end
        end
      end
      child = parent
    end
    nil
  end

  # `name := v`, `a, name = x, v`, `var name = v`, `const name = v`, and
  # `case name := <-ch:`, which has no string to read.
  private def statement_binding(statement : LibTreeSitter::TSNode, name : String, source : String) : LexicalBinding?
    case LexicalAST.node_type(statement)
    when "type_declaration"
      LexicalAST.each_named_child(statement) do |spec|
        return LexicalBinding.new(spec, nil) if Noir::GoBinding.node_field(spec, "name", source) == name
      end
    when "receive_statement"
      left = LexicalAST.field(statement, "left") || return
      LexicalBinding.new(statement, nil) if lexical_index(left, name, source)
    when "short_var_declaration", "assignment_statement"
      left = LexicalAST.field(statement, "left") || return
      index = lexical_index(left, name, source) || return
      operator = LexicalAST.field(statement, "operator").try { |op| LexicalAST.node_text(op, source) }
      return LexicalBinding.new(statement, nil) if operator && operator != "="
      LexicalBinding.new(statement, lexical_value(LexicalAST.field(statement, "right"), index, LexicalAST.named_arg_count(left)))
    when "var_declaration", "const_declaration", "var_spec_list"
      found = nil
      previous = nil
      LexicalAST.each_named_child(statement) do |spec|
        case LexicalAST.node_type(spec)
        when "var_spec", "const_spec"
          names = [] of String
          LexicalAST.each_named_child(spec) do |id|
            names << LexicalAST.node_text(id, source) if LexicalAST.node_type(id) == "identifier"
          end
          value = LexicalAST.field(spec, "value")
          if LexicalAST.node_type(spec) == "const_spec"
            value ||= previous
            previous = value
          end
          if index = names.index(name)
            found = LexicalBinding.new(spec, lexical_value(value, index, names.size))
          end
        when "var_spec_list"
          statement_binding(spec, name, source).try { |binding| found = binding }
        end
      end
      found
    end
  end

  private def lexical_index(list : LibTreeSitter::TSNode, name : String, source : String) : Int32?
    index = 0
    LexicalAST.each_named_arg(list) do |id|
      return index if LexicalAST.node_type(id) == "identifier" && LexicalAST.node_text(id, source) == name
      index += 1
    end
    nil
  end

  # The `index`th value, only when each name has its own.
  private def lexical_value(list : LibTreeSitter::TSNode?, index : Int32, names : Int32) : LibTreeSitter::TSNode?
    return unless list && LexicalAST.named_arg_count(list) == names
    position = 0
    LexicalAST.each_named_arg(list) do |expr|
      return expr if position == index
      position += 1
    end
    nil
  end

  # Whether `name` may hold another value at `use` than `declaration` gave
  # it: assigned again in a nested block or closure before the use, or
  # anywhere in a loop around the use.
  private def reassigned?(declaration : LibTreeSitter::TSNode, use : LibTreeSitter::TSNode, name : String, source : String) : Bool
    scope = LexicalAST.parent(declaration)
    while scope && !{"block", "statement_list", "expression_case", "type_case", "default_case",
                     "communication_case", "if_statement", "expression_switch_statement",
                     "type_switch_statement", "for_statement"}.includes?(LexicalAST.node_type(scope))
      scope = LexicalAST.parent(scope)
    end
    return false unless scope
    from = LibTreeSitter.ts_node_end_byte(declaration)
    upto = LibTreeSitter.ts_node_start_byte(use)
    up = LexicalAST.parent(use)
    while up && up.id != scope.id
      upto = Math.max(upto, LibTreeSitter.ts_node_end_byte(up)) if LexicalAST.node_type(up) == "for_statement"
      up = LexicalAST.parent(up)
    end
    found = false
    LexicalAST.walk(scope) do |node|
      start = LibTreeSitter.ts_node_start_byte(node)
      next if found || start < from || start >= upto
      next unless LexicalAST.node_type(node) == "assignment_statement"
      # `x = x + "/v2"` reads the earlier `x` in its own right side.
      next if start <= LibTreeSitter.ts_node_start_byte(use) && LibTreeSitter.ts_node_end_byte(node) >= LibTreeSitter.ts_node_end_byte(use)
      left = LexicalAST.field(node, "left")
      found = true if left && lexical_index(left, name, source)
    end
    found
  end

  # The literal tail of a package-level name of this file whose value has
  # a runtime base (`var pkgBase = cfg.Load().BasePath + "/pkg"`). A value
  # that reads in full but is missing from the map was dropped as
  # ambiguous, and stays unread.
  private def package_tail(node : LibTreeSitter::TSNode, name : String, source : String,
                           values : Hash(String, String), depth : Int32) : String?
    LexicalAST.each_named_child(tree_root(node)) do |decl|
      next unless {"var_declaration", "const_declaration"}.includes?(LexicalAST.node_type(decl))
      binding = statement_binding(decl, name, source) || next
      value = binding.value || return
      return if string_expr_text(value, source, values, depth + 1)
      return string_expr_text(value, source, values, depth + 1, partial: true)
    end
    nil
  end

  # Whether `node` binds a package-level name (not one inside a function).
  private def package_level?(node : LibTreeSitter::TSNode) : Bool
    return false unless {"var_spec", "const_spec"}.includes?(LexicalAST.node_type(node))
    up = LexicalAST.parent(node)
    while up
      return false if {"block", "func_literal"}.includes?(LexicalAST.node_type(up))
      up = LexicalAST.parent(up)
    end
    true
  end

  # The prefix of the `.Mount(<expr>, ...)` call whose `Mount` sits on
  # `row`, read like a `Route` prefix: in full, else as an unread prefix
  # with its literal tail.
  def chi_mount_prefix(source : String, row : Int32, values : Hash(String, String)) : String?
    prefix = nil
    parse_path_source(source) do |root|
      LexicalAST.walk(root) do |call|
        next if prefix
        next unless LexicalAST.node_type(call) == "call_expression"
        function = LexicalAST.field(call, "function") || next
        field = LexicalAST.field(function, "field") || next
        next unless LexicalAST.node_start_row(field) == row && LexicalAST.node_text(field, source) == "Mount"
        arg = LexicalAST.field(call, "arguments").try { |args| LexicalAST.first_named_arg(args) } || next
        prefix = path_expr_text(arg, source, values) || unread_group_prefix(arg, source, values)
      end
    end
    prefix
  end
end
