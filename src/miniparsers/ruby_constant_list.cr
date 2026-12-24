require "./ruby_source_index"

module Noir::RubyConstantList
  extend self

  alias TS = TreeSitter
  alias AST = EntryPointSyntax
  alias Node = LibTreeSitter::TSNode

  # A dynamic extension leaves only a lower bound on the list's contents.
  record Result, values : Array(String), complete : Bool

  def resolve(receiver : String, files : Enumerable(String), & : String -> String?) : Result?
    receiver = receiver.lchop("::")
    const_path, _, name = receiver.rpartition('.')
    return if const_path.empty? || name.empty?
    base = "#{const_path.split("::").last.underscore}.rb"
    namespaced = "/#{const_path.underscore.gsub("::", "/")}.rb"
    found = [] of Array(String)
    files.each do |file|
      next unless File.basename(file) == base
      next if const_path.includes?("::") && !file.ends_with?(namespaced)
      content = yield(file) || next
      TS.parse_ruby(content) { |root| declarations(root, content, "", const_path, name, found) }
    end
    return unless found.size == 1

    values = found.first
    complete = true
    files.each do |file|
      next unless File.basename(file) == "plugin.rb" || file.includes?("/config/") || file.includes?("/initializers/")
      next if file.matches?(%r{/(?:spec|test)s?/})
      content = yield(file) || next
      next unless content.includes?(name)
      TS.parse_ruby(content) do |root|
        TS.walk(root) do |node|
          case TS.node_type(node)
          when "call"
            next unless AST.field_text(node, "method", content).in?("push", "append", "unshift", "concat")
            lhs = TS.field(node, "receiver") || next
            args = AST.arguments(node)
          when "binary"
            next unless AST.field_text(node, "operator", content) == "<<"
            lhs = TS.field(node, "left") || next
            rhs = TS.field(node, "right") || next
            args = [rhs]
          else
            next
          end
          next unless RubySourceIndex.receiver_name(lhs, content).lchop("::") == receiver
          args.each do |arg|
            if added = literal_items(arg, content)
              values.concat(added)
            else
              complete = false
            end
          end
        end
      end
    end
    Result.new(values.uniq!, complete)
  end

  private def declarations(node : Node, source : String, owner : String, target : String, name : String, found : Array(Array(String))) : Nil
    case TS.node_type(node)
    when "class", "module"
      local = AST.field_text(node, "name", source)
      owner = local.starts_with?("::") || owner.empty? ? local.lchop("::") : "#{owner}::#{local}"
    when "singleton_method"
      return unless owner == target && AST.field_text(node, "name", source) == name && AST.field_text(node, "object", source) == "self"
      value = TS.field(node, "body") || return
      if TS.node_type(value) == "body_statement"
        return unless TS.named_arg_count(value) == 1
        value = TS.first_named_arg(value) || return
      end
      if TS.node_type(value) == "operator_assignment" && AST.field_text(value, "operator", source) == "||="
        value = TS.field(value, "right") || return
      end
      if TS.node_type(value) == "call" && AST.field_text(value, "method", source) == "freeze"
        value = TS.field(value, "receiver") || return
      end
      return unless TS.node_type(value).in?("array", "string_array", "symbol_array")
      literal_items(value, source).try { |items| found << items }
      return
    end
    TS.each_named_child(node) { |child| declarations(child, source, owner, target, name, found) }
  end

  private def literal_items(node : Node, source : String) : Array(String)?
    if TS.node_type(node).in?("array", "string_array", "symbol_array")
      values = [] of String
      TS.each_named_arg(node) do |child|
        item = RubySourceIndex.literal(child, source) || return
        values << item
      end
      values unless values.empty?
    elsif item = RubySourceIndex.literal(node, source)
      [item]
    end
  end
end
