require "../ext/tree_sitter/tree_sitter"

module Noir
  # Shared Kotlin syntax for tracking request aliases in handler bodies.
  module KotlinHandlerBindings
    private def binding_name(node : LibTreeSitter::TSNode, ty : String, source : String) : String?
      if ty == "property_declaration"
        return property_name(node, source)
      end
      return unless target = Noir::TreeSitter.first_named_child(node)
      return unless Noir::TreeSitter.node_type(target) == "directly_assignable_expression"
      # Only a direct assignment to a name can replace its binding.
      return unless LibTreeSitter.ts_node_named_child_count(target) == 1
      return unless ident = Noir::TreeSitter.first_named_child(target)
      return unless Noir::TreeSitter.node_type(ident) == "simple_identifier"
      LibTreeSitter.ts_node_child_count(node).times do |i|
        if Noir::TreeSitter.node_type(LibTreeSitter.ts_node_child(node, i.to_u32)) == "="
          return Noir::TreeSitter.node_text(ident, source)
        end
      end
      nil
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

    private def each_parameter_name(params : LibTreeSitter::TSNode, source : String, &block : String ->)
      Noir::TreeSitter.each_named_child(params) do |param|
        case Noir::TreeSitter.node_type(param)
        when "multi_variable_declaration"
          each_parameter_name(param, source, &block)
        when "variable_declaration"
          if ident = Noir::TreeSitter.first_named_arg(param)
            block.call(Noir::TreeSitter.node_text(ident, source))
          end
        end
      end
    end
  end
end
