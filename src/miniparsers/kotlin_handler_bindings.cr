require "../ext/tree_sitter/tree_sitter"

module Noir
  # Shared Kotlin syntax for tracking request aliases in handler bodies.
  module KotlinHandlerBindings
    private def binding_name(node : LibTreeSitter::TSNode, ty : String, source : String) : String?
      if ty == "property_declaration"
        return property_name(node, source)
      end
      return unless target = Noir::TreeSitter.first_named_child(node)
      return unless Noir::TreeSitter.kotlin_node_type(target) == "directly_assignable_expression"
      # Only a direct assignment to a name can replace its binding.
      return unless LibTreeSitter.ts_node_named_child_count(target) == 1
      return unless ident = Noir::TreeSitter.first_named_child(target)
      return unless Noir::TreeSitter.kotlin_node_type(ident) == "simple_identifier"
      LibTreeSitter.ts_node_child_count(node).times do |i|
        if Noir::TreeSitter.kotlin_node_type(LibTreeSitter.ts_node_child(node, i.to_u32)) == "="
          return Noir::TreeSitter.node_text(ident, source)
        end
      end
      nil
    end

    private def property_name(node : LibTreeSitter::TSNode, source : String) : String?
      Noir::TreeSitter.each_named_child(node) do |child|
        next unless Noir::TreeSitter.kotlin_node_type(child) == "variable_declaration"
        Noir::TreeSitter.each_named_child(child) do |sub|
          return Noir::TreeSitter.node_text(sub, source) if Noir::TreeSitter.kotlin_node_type(sub) == "simple_identifier"
        end
      end
      nil
    end

    private def each_parameter_name(params : LibTreeSitter::TSNode, source : String, &block : String ->)
      Noir::TreeSitter.each_named_child(params) do |param|
        case Noir::TreeSitter.kotlin_node_type(param)
        when "multi_variable_declaration"
          each_parameter_name(param, source, &block)
        when "variable_declaration"
          if ident = Noir::TreeSitter.first_named_arg(param)
            block.call(Noir::TreeSitter.node_text(ident, source))
          end
        end
      end
    end

    # Loop variables bind only in the body; the iterable still sees the
    # enclosing scope. A catch parameter binds only in its catch block.
    private def each_scope_binding(node : LibTreeSitter::TSNode, source : String, &block : String ->)
      catch_scope = Noir::TreeSitter.kotlin_node_type(node) == "catch_block"
      Noir::TreeSitter.each_named_arg(node) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "simple_identifier"
          block.call(Noir::TreeSitter.node_text(child, source)) if catch_scope
        when "variable_declaration"
          if ident = Noir::TreeSitter.first_named_arg(child)
            block.call(Noir::TreeSitter.node_text(ident, source))
          end
        when "multi_variable_declaration"
          each_parameter_name(child, source, &block)
        end
      end
    end

    # A declaration alone does not execute its body. Retain referenced local
    # callables conservatively, including callable references and constructors.
    # Unknown operator dispatch and exhausted lookup budgets keep the previous
    # body scan instead of hiding a possible input.
    private def local_declaration_referenced?(decl : LibTreeSitter::TSNode, source : String, name : String? = nil) : Bool
      root = LibTreeSitter.ts_tree_root_node(decl.tree.as(LibTreeSitter::TSTree))
      recovered = LibTreeSitter.ts_node_has_error(root)
      Noir::TreeSitter.each_named_arg(decl) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "simple_identifier", "type_identifier"
          name ||= Noir::TreeSitter.node_text(child, source).strip('`')
        when "modifiers"
          text = Noir::TreeSitter.node_text(child, source)
          return true if text.includes?("operator") || text.includes?("infix")
        end
      end
      return true unless target = name
      return true if target.empty?

      scope = decl
      in_type = false
      while parent = Noir::TreeSitter.parent(scope)
        type = Noir::TreeSitter.kotlin_node_type(parent)
        break if type == "function_declaration"
        in_type ||= type.in?("class_body", "class_declaration", "object_declaration", "object_literal")
        scope = parent
        break if type == "lambda_literal" && !in_type
      end
      # Recovery can place an invocation outside a truncated lambda span.
      scope = root if recovered
      local_reference_in?(scope, decl, source, target)
    end

    private def local_reference_in?(scope : LibTreeSitter::TSNode, decl : LibTreeSitter::TSNode, source : String, name : String) : Bool
      scope_start = LibTreeSitter.ts_node_start_byte(scope).to_i
      finish = LibTreeSitter.ts_node_end_byte(scope).to_i
      return true if finish - scope_start > 64 * 1024
      # String#byte_index searches to the end of its receiver. Limit the
      # searched bytes too, so a small handler cannot scan the whole file.
      scoped_source = source.byte_slice(scope_start, finish - scope_start)
      offset = 0
      decl_start = LibTreeSitter.ts_node_start_byte(decl).to_i
      decl_end = LibTreeSitter.ts_node_end_byte(decl).to_i
      remaining = 1024
      # Search only name hits, then ask the tree whether each hit is an
      # identifier. Comments and literal text cannot activate a declaration.
      while relative = scoped_source.byte_index(name, offset)
        offset = relative + name.bytesize
        found = scope_start + relative
        next if decl_start <= found < decl_end
        remaining -= 1
        return true if remaining < 0
        node = LibTreeSitter.ts_node_named_descendant_for_byte_range(scope, found.to_u32, (scope_start + offset).to_u32)
        next if LibTreeSitter.ts_node_is_null(node)
        type = Noir::TreeSitter.kotlin_node_type(node)
        if type == "simple_identifier" || type == "type_identifier"
          return true if Noir::TreeSitter.node_text(node, source).strip('`') == name
        end
        return true if type == "ERROR" || LibTreeSitter.ts_node_has_error(node)
      end
      false
    end
  end
end
