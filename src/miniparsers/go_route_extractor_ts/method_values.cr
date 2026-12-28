# Part of Noir::TreeSitterGoRouteExtractor: the verb or verbs a name in the
# method slot of a method-first call holds (`m := http.MethodPut` read by
# `r.Handle(m, "/config", h)`, `methods := []string{"GET", "POST"}` read by
# `r.Match(methods, "/webhook", h)`).
module Noir::TreeSitterGoRouteExtractor
  # One verb (`slice` false), or the verbs of a `[]string`.
  record MethodValue, verbs : Array(String), slice : Bool

  METHOD_VALUE_DEPTH = 8

  # Reads method-slot names for the calls of one file. `sources` is that
  # file followed by the other files of its package; `slot_calls` names the
  # method-first calls (`Handle`, `Match`). Package-level names are read
  # once each.
  class MethodValueReader
    getter source : String
    getter sources : Array(String)
    getter slot_calls : Array(String)
    getter package_values = Hash(String, MethodValue?).new

    def initialize(@source : String, package_sources : Array(String), @slot_calls : Array(String))
      @sources = [@source] + package_sources
    end

    def read(id : LibTreeSitter::TSNode) : MethodValue?
      TreeSitterGoRouteExtractor.method_value(id, @source, self)
    end
  end

  # The value the identifier `id` certainly holds where it is used. The name
  # is read at the declaration that reaches it: the nearest local `:=`,
  # `var` or `const` of an enclosing block, else the one package-level
  # `var` or `const` of that name in the package. That declaration must
  # give it a verb literal, an `http.MethodX` selector, a `[]string` of
  # those, or another name read the same way. Nil when anything could make
  # it hold another value: a parameter, a range variable, a value from a
  # call, an assignment or `&` anywhere in the declaration's scope, and, for
  # a slice, any use other than a method slot, a spread into `append`, a
  # `range` or `len`.
  def method_value(id : LibTreeSitter::TSNode, source : String, reader : MethodValueReader, depth : Int32 = 0) : MethodValue?
    return if depth > METHOD_VALUE_DEPTH || LexicalAST.node_type(id) != "identifier"
    name = LexicalAST.node_text(id, source)
    unless binding = lexical_binding(id, name, source)
      values = reader.package_values
      return values[name] if values.has_key?(name)
      values[name] = nil # a cycle back to this name stays unread
      return values[name] = package_method_value(name, reader, depth + 1)
    end
    return if binding.range
    declaration = binding.declaration
    return unless {"short_var_declaration", "var_spec", "const_spec"}.includes?(LexicalAST.node_type(declaration))
    value = binding.value || return
    resolved = method_value_expr(value, source, reader, depth + 1) || return
    scope = binding_scope(declaration) || return
    resolved if method_value_kept?(scope, declaration, name, source, resolved.slice, reader.slot_calls)
  end

  private def method_value_expr(value : LibTreeSitter::TSNode, source : String, reader : MethodValueReader, depth : Int32) : MethodValue?
    case LexicalAST.node_type(value)
    when "identifier"
      method_value(value, source, reader, depth)
    when "composite_literal"
      string_slice_verbs(value, source).try { |verbs| MethodValue.new(verbs, true) }
    else
      methods_slice_element(value, source).try { |verb| MethodValue.new([verb], false) }
    end
  end

  # The value of the one package-level declaration of `name` across the
  # package, kept only when no use in any of its files could change it.
  private def package_method_value(name : String, reader : MethodValueReader, depth : Int32) : MethodValue?
    found = nil
    declarations = 0
    reader.sources.each do |source|
      next unless source.includes?(name)
      LexicalAST.parse_go(source) do |root|
        LexicalAST.each_named_child(root) do |decl|
          next unless {"var_declaration", "const_declaration"}.includes?(LexicalAST.node_type(decl))
          binding = statement_binding(decl, name, source) || next
          declarations += 1
          found = binding.value.try { |value| method_value_expr(value, source, reader, depth) }
        end
      end
      return if declarations > 1
    end
    return unless declarations == 1 && (value = found)
    reader.sources.each do |source|
      next unless source.includes?(name)
      kept = false
      LexicalAST.parse_go(source) do |root|
        kept = method_value_kept?(root, nil, name, source, value.slice, reader.slot_calls)
      end
      return unless kept
    end
    value
  end

  # The block or statement header a declaration binds its names in.
  private def binding_scope(declaration : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
    scope = LexicalAST.parent(declaration)
    while scope && !{"block", "statement_list", "expression_case", "type_case", "default_case",
                     "communication_case", "if_statement", "expression_switch_statement",
                     "type_switch_statement", "for_statement", "for_clause"}.includes?(LexicalAST.node_type(scope))
      scope = LexicalAST.parent(scope)
    end
    scope = LexicalAST.parent(scope) if scope && LexicalAST.node_type(scope) == "for_clause"
    scope
  end

  # The request reader also needs to distinguish an unchanged local
  # slice from a list whose elements may have been replaced or escaped.
  def unchanged_range_source?(declaration, name, source, loop_body) : Bool
    return false unless LexicalAST.node_type(declaration).in?("short_var_declaration", "var_spec")
    scope = binding_scope(declaration) || return false
    method_value_kept?(scope, declaration, name, source, true, [] of String, LibTreeSitter.ts_node_end_byte(loop_body))
  end

  # Whether every occurrence of `name` under `scope` that may be the
  # variable `declaration` binds (a package-level one when nil) leaves its
  # value as declared. A nested declaration of the name shadows it and is
  # skipped, with the uses it reaches.
  private def method_value_kept?(scope : LibTreeSitter::TSNode, declaration : LibTreeSitter::TSNode?, name : String,
                                 source : String, slice : Bool, slot_calls : Array(String), before = nil) : Bool
    kept = true
    LexicalAST.walk(scope) do |node|
      next unless kept && LexicalAST.node_type(node) == "identifier" && LexicalAST.node_text(node, source) == name
      next if before && LibTreeSitter.ts_node_start_byte(node) >= before
      parent = LexicalAST.parent(node) || next
      write = false
      case LexicalAST.node_type(parent)
      when "parameter_declaration", "variadic_parameter_declaration"
        next
      when "var_spec", "const_spec"
        # A declared name; a package-level one is the declaration counted.
        next
      when "expression_list"
        holder = LexicalAST.parent(parent)
        if holder && LexicalAST.field(holder, "left").try(&.id) == parent.id
          case LexicalAST.node_type(holder)
          when "short_var_declaration"
            next if declaration && holder.id == declaration.id
            # `a, name := ...` in the declaration's own block assigns it.
            kept = false if declaration && binding_scope(holder).try(&.id) == scope.id
            next
          when "range_clause"
            next if range_declares?(holder, source)
            write = true
          else
            write = true
          end
        end
      end
      # A use (or write) that reaches another declaration of the name is
      # not this variable's.
      reference = declaring_binding(node, name, source)
      next if reference && (declaration.nil? || reference.declaration.id != declaration.id)
      kept = false if write || !method_value_read?(node, source, slice, slot_calls)
    end
    kept
  end

  # The declaration a use of `name` reaches, through the assignments that
  # `lexical_binding` stops at. Nil at package level, and when the chain of
  # assignments runs too long to follow.
  private def declaring_binding(node : LibTreeSitter::TSNode, name : String, source : String) : LexicalBinding?
    METHOD_VALUE_DEPTH.times do
      binding = lexical_binding(node, name, source) || return
      return binding unless LexicalAST.node_type(binding.declaration) == "assignment_statement"
      node = binding.declaration
    end
    nil
  end

  # `for k, v := range` declares its names; `for k, v = range` assigns them.
  private def range_declares?(clause : LibTreeSitter::TSNode, source : String) : Bool
    left = LexicalAST.field(clause, "left") || return false
    right = LexicalAST.field(clause, "right") || return false
    source.byte_slice(LibTreeSitter.ts_node_end_byte(left), LibTreeSitter.ts_node_start_byte(right) - LibTreeSitter.ts_node_end_byte(left)).includes?(":=")
  end

  # Whether this use of the variable only reads it. A string is read by
  # any use but an increment or taking its address; a slice only in a
  # method slot, spread into `append`, ranged over or passed to `len`.
  private def method_value_read?(id : LibTreeSitter::TSNode, source : String, slice : Bool, slot_calls : Array(String)) : Bool
    parent = LexicalAST.parent(id) || return false
    case LexicalAST.node_type(parent)
    when "inc_statement", "dec_statement"
      return false
    when "unary_expression"
      return false if LexicalAST.field(parent, "operator").try { |op| LexicalAST.node_text(op, source) } == "&"
    end
    return true unless slice
    return true if append_spread_arg?(id, source)
    if LexicalAST.node_type(parent) == "range_clause"
      return LexicalAST.field(parent, "right").try(&.id) == id.id
    end
    return false unless LexicalAST.node_type(parent) == "argument_list"
    call = LexicalAST.parent(parent) || return false
    function = LexicalAST.field(call, "function") || return false
    case LexicalAST.node_type(function)
    when "identifier"
      LexicalAST.node_text(function, source) == "len" && LexicalAST.named_arg_count(parent) == 1
    when "selector_expression"
      field = LexicalAST.field(function, "field")
      first = LexicalAST.first_named_arg(parent)
      !field.nil? && !first.nil? && first.id == id.id && slot_calls.includes?(LexicalAST.node_text(field, source))
    else
      false
    end
  end
end
