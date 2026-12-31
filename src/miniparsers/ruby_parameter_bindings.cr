require "./entry_point_syntax"

module Noir::RubyParameterBindings
  extend self
  alias TS = TreeSitter
  alias Node = LibTreeSitter::TSNode

  def names(parameters : Node?, source : String) : Array(String)
    names = [] of String
    collect(parameters, source, names) if parameters
    names.uniq!
  end

  private def collect(node : Node, source : String, names : Array(String))
    case TS.ruby_node_type(node)
    when "identifier"
      names << TS.node_text(node, source)
    when "block_parameters", "lambda_parameters", "method_parameters", "destructured_parameter"
      TS.each_named_child(node) { |child| collect(child, source, names) }
    when "optional_parameter", "keyword_parameter", "splat_parameter", "hash_splat_parameter", "block_parameter"
      # Only the binding name, never identifiers referenced by its default.
      name = TS.field(node, "name") || TS.first_named_arg(node)
      collect(name, source, names) if name
    end
  end
end
