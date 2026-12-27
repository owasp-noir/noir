# Part of Noir::TreeSitterGoRouteExtractor: shared string data flow.
module Noir::TreeSitterGoRouteExtractor
  # Index string assignments once, then wake only expressions depending on
  # a changed name. Rewalking every handler body for every forward reference
  # made generated constant tables quadratic in the size of the entire file.
  record StringAssignment, name : String, expression : LibTreeSitter::TSNode?, local : Bool, write : Bool = false

  private def collect_string_values(root : LibTreeSitter::TSNode, source : String, seed : Hash(String, String)? = nil,
                                    top_level_only : Bool = false) : Hash(String, String)
    values = seed ? seed.dup : Hash(String, String).new
    collect_environment_defaults(root, source, values) if source.includes?("Getenv")
    return values unless source.includes?('=')
    if top_level_only && !values.has_key?(UNREAD_WRAPPERS) && !Noir::TreeSitter.node_has_error?(root)
      # Locals cannot contribute package facts. Keep the full walk for
      # wrapper evidence and error recovery.
      assignments = [] of StringAssignment
      Noir::TreeSitter.each_named_child(root) do |decl|
        next unless Noir::TreeSitter.go_node_type(decl).in?("const_declaration", "var_declaration")
        assignments.concat(string_assignments(decl, source, top_level_only: true))
      end
    else
      assignments = string_assignments(root, source, top_level_only, values.has_key?(UNREAD_WRAPPERS))
    end
    resolve_string_assignments(assignments, source, values)
  end

  private def string_assignments(root, source, top_level_only = false, wrappers = false) : Array(StringAssignment)
    assignments = [] of StringAssignment
    previous = Hash(UInt32, LibTreeSitter::TSNode).new
    Noir::TreeSitter.walk(root) do |node|
      type = Noir::TreeSitter.go_node_type(node)
      next unless {"const_spec", "var_spec", "short_var_declaration", "assignment_statement"}.includes?(type)
      local = top_level_only && !package_level?(node)
      next if local && !wrappers
      names = [] of String
      case type
      when "const_spec", "var_spec"
        Noir::TreeSitter.each_named_child(node) do |child|
          names << Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type(child) == "identifier"
        end
        value = Noir::TreeSitter.field(node, "value")
        if type == "const_spec" && (parent = Noir::TreeSitter.parent(node))
          key = LibTreeSitter.ts_node_start_byte(parent)
          if value
            previous[key] = value
          else
            value = previous[key]?
          end
        end
      else
        left = Noir::TreeSitter.field(node, "left") || next
        Noir::TreeSitter.each_named_arg(left) do |name|
          names << (Noir::TreeSitter.node_type(name) == "identifier" ? Noir::TreeSitter.node_text(name, source) : "_")
        end
        operator = Noir::TreeSitter.field(node, "operator").try { |op| Noir::TreeSitter.node_text(op, source) }
        if operator && operator != "="
          names.each { |name| assignments << StringAssignment.new(name, nil, local) unless name == "_" }
          next
        end
        value = Noir::TreeSitter.field(node, "right")
      end
      next unless value && Noir::TreeSitter.named_arg_count(value) == names.size
      index = 0
      Noir::TreeSitter.each_named_arg(value) do |expr|
        name = names[index]
        assignments << StringAssignment.new(name, expr, local, type == "assignment_statement") unless name == "_"
        index += 1
      end
    end
    assignments
  end

  # Selector fields and function names have their own lookup keys. A bare
  # local named `Base` cannot invalidate `paths.Base` or a wrapper `Base()`.
  private def string_dependencies(node, source, names : Set(String))
    case Noir::TreeSitter.node_type(node)
    when "identifier", "selector_expression"
      names << Noir::TreeSitter.node_text(node, source)
    when "call_expression"
      if function = Noir::TreeSitter.field(node, "function")
        names << "#{call_basename(function, source)}()"
      end
      if args = Noir::TreeSitter.field(node, "arguments")
        Noir::TreeSitter.each_named_arg(args) { |arg| string_dependencies(arg, source, names) }
      end
    when "composite_literal"
      if Noir::GoBinding.node_field(node, "type", source) == "[]string" && (body = Noir::TreeSitter.field(node, "body"))
        Noir::TreeSitter.each_named_arg(body) do |element|
          Noir::TreeSitter.first_named_arg(element).try { |arg| string_dependencies(arg, source, names) }
        end
      end
    when "binary_expression", "parenthesized_expression"
      Noir::TreeSitter.each_named_child(node) { |child| string_dependencies(child, source, names) }
    end
  end

  private def resolve_string_assignments(assignments, source, values) : Hash(String, String)
    dependents = Hash(String, Array(Int32)).new
    assignments.each_with_index do |assignment, index|
      names = Set(String).new
      assignment.expression.try { |expr| string_dependencies(expr, source, names) }
      names.each { |name| (dependents[name] ||= [] of Int32) << index }
    end
    ambiguous = Set(String).new
    queue = (0...assignments.size).to_a
    queued = Array(Bool).new(assignments.size, true)
    head = 0
    # First settle forward references. Only then reject a write that still
    # cannot be read: an earlier copy keeps its own string, but the written
    # name cannot keep reporting its old value. Wake dependent writes too.
    settled = false
    loop do
      while head < queue.size
        index = queue[head]
        head += 1
        queued[index] = false
        assignment = assignments[index]
        name = assignment.name
        next if ambiguous.includes?(name) && !assignment.local
        changed = false
        expr = assignment.expression
        if !assignment.local && expr.nil?
          ambiguous << name
          values.delete(name)
          changed = true
        elsif expr
          if values.has_key?(UNREAD_WRAPPERS) && !values.has_key?("#{UNREAD_PREFIX}#{name}") && uses_unread_wrapper?(expr, source, values)
            values["#{UNREAD_PREFIX}#{name}"] = ""
            changed = true
          end
          unless assignment.local
            if value = string_expr_text(expr, source, values)
              if old_value = values[name]?
                if old_value != value
                  values.delete(name)
                  ambiguous << name
                  changed = true
                end
              else
                values[name] = value
                changed = true
              end
            elsif settled && assignment.write && values.has_key?(name)
              values.delete(name)
              ambiguous << name
              changed = true
            end
          end
        end
        next unless changed
        dependents[name]?.try &.each do |dependent|
          next if queued[dependent]
          queue << dependent
          queued[dependent] = true
        end
      end
      break if settled
      settled = true
      assignments.each_with_index do |binding, slot|
        next if binding.local
        next unless binding.write
        queue << slot
        queued[slot] = true
      end
    end
    values
  end
end
