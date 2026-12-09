require "json"
require "../ext/tree_sitter/tree_sitter"

module Noir::EntryPointSyntax
  extend self

  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode

  def field_text(node : Node, field : String, source : String) : String
    TS.field(node, field).try { |child| TS.node_text(child, source) }.to_s
  end

  def arguments(node : Node) : Array(Node)
    nodes = [] of Node
    TS.field(node, "arguments").try { |list| TS.each_named_arg(list) { |arg| nodes << arg } }
    nodes
  end

  def quoted(text : String) : String?
    return if text.size < 2
    if text.starts_with?('"') && text.ends_with?('"')
      JSON.parse(text).as_s?
    elsif text.starts_with?('\'') && text.ends_with?('\'') && !text[1...-1].includes?('\\')
      text[1...-1]
    end
  rescue JSON::ParseException
    nil
  end

  def schema_fields(text : String) : Array(String)
    JSON.parse(text)["properties"]?.try(&.as_h?).try(&.keys) || [] of String
  rescue JSON::ParseException
    [] of String
  end
end
