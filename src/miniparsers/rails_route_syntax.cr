require "./ruby_source_index"

module Noir::RailsRouteSyntax
  extend self

  alias TS = TreeSitter
  alias AST = EntryPointSyntax
  alias Node = LibTreeSitter::TSNode
  alias Argument = RubySourceIndex::Argument

  # The mapper replays concerns and expands bounded static loops. Preserve
  # block boundaries and the declaration row across both operations.
  record Statement, text : String, line : Int32, directive : String = "", opens : Bool = false, closes : Bool = false do
    def with_text(new_text : String) : Statement
      Statement.new(new_text, line, directive, opens, closes)
    end

    def args(resolved : String) : String
      resolved.lchop(directive).strip
    end
  end

  def statements(source : String) : Array(Statement)
    result = [] of Statement
    TS.parse_ruby(source) { |root| visit(root, source, result) }
    result
  end

  private def visit(node : Node, source : String, result : Array(Statement)) : Nil
    kind = TS.node_type(node)
    line = TS.node_start_row(node) + 1
    case kind
    when "program", "body_statement", "block_body", "then", "do", "ERROR"
      TS.each_named_child(node) { |child| visit(child, source, result) }
    when "comment", "heredoc_body", "uninterpreted"
      return
    when "class", "module", "singleton_class"
      result << Statement.new("#{kind} #{AST.field_text(node, "name", source)}", line, kind, true)
      TS.field(node, "body").try { |body| visit(body, source, result) }
      close(node, result)
    when "method", "singleton_method"
      # A mapper method shadows a verb, but its implementation never draws
      # routes merely by being defined.
      name = AST.field_text(node, "name", source)
      result << Statement.new("def #{name}#{AST.field_text(node, "parameters", source)}", line, "def") if kind == "method"
    when "if", "unless", "while", "until", "for", "case", "begin"
      header = "#{kind} #{AST.field_text(node, "condition", source)}".strip
      result << Statement.new(header, line, "", true)
      TS.each_named_child(node) do |child|
        visit(child, source, result) if kind == "begin" || TS.node_type(child).in?("then", "do", "when", "else", "elsif")
      end
      close(node, result)
    when "when", "else", "elsif"
      result << Statement.new(kind, line)
      TS.each_named_child(node) do |child|
        visit(child, source, result) if kind == "else" || TS.node_type(child).in?("then", "else", "elsif")
      end
    when "if_modifier", "unless_modifier"
      body = TS.field(node, "body") || return
      start = result.size
      visit(body, source, result)
      if result.size > start
        statement = result[start]
        result[start] = statement.with_text("#{statement.text} #{kind.rchop("_modifier")} #{AST.field_text(node, "condition", source)}")
      end
    when "call"
      name = AST.field_text(node, "method", source)
      receiver = TS.field(node, "receiver").try { |child| RubySourceIndex.receiver_name(child, source) }.to_s
      head = receiver.empty? ? name : "#{receiver}.#{name}"
      args = AST.arguments(node).map { |arg| compact(arg, source) }
      signature = args.empty? ? head : "#{head} #{args.join(", ")}"
      block = TS.field(node, "block")
      directive = receiver.empty? ? name : ""
      if block
        parameters = AST.field_text(block, "parameters", source)
        header = "#{signature} do #{parameters}".rstrip
        result << Statement.new(header, line, directive, true)
        TS.field(block, "body").try { |body| visit(body, source, result) }
        close(block, result)
      else
        result << Statement.new(signature, line, directive)
      end
    when "identifier"
      name = TS.node_text(node, source)
      result << Statement.new(name, line, name)
    when "assignment", "operator_assignment", "binary"
      result << Statement.new(compact(node, source), line)
    end
  end

  private def close(node : Node, result : Array(Statement))
    result << Statement.new("end", TS.node_end_row(node) + 1, closes: true)
  end

  private def compact(node : Node, source : String) : String
    text = TS.node_text(node, source)
    return text unless text.includes?('\n')
    text.lines.map(&.strip).reject(&.starts_with?('#')).join(' ')
  end

  def config_values(source : String) : Hash(String, String?)
    values = Hash(String, String?).new
    TS.parse_ruby(source) do |root|
      TS.walk(root) do |node|
        kind = TS.node_type(node)
        next unless kind.in?("assignment", "operator_assignment", "binary")
        next if kind == "binary" && AST.field_text(node, "operator", source) != "<<"
        lhs = TS.field(node, "left") || next
        next unless AST.field_text(lhs, "receiver", source) == "config"
        key = AST.field_text(lhs, "method", source)
        right = TS.field(node, "right") || next
        parent = TS.parent(node)
        conditional = parent && TS.node_type(parent).in?("if_modifier", "unless_modifier")
        value = RubySourceIndex.literal(right, source) if kind == "assignment" && !conditional && TS.node_type(right) == "string"
        values[key] = values.has_key?(key) && values[key] != value ? nil : value
      end
    end
    values
  end

  def target(args : Array(Argument)) : Argument?
    first = args.first? || return
    first.kind == "pair" ? first.elements.first? : first
  end

  def destination(args : Array(Argument)) : Argument?
    first = args.first? || return
    return unless first.kind == "pair" && first.elements.size == 2
    return if first.elements.first.kind == "hash_key_symbol"
    first.elements.last
  end

  def arguments(text : String) : Array(Argument)
    RubySourceIndex.parse("route(#{text.rchop(" do")})").calls.first?.try(&.arguments) || [] of Argument
  end

  def options(text : String) : Hash(String, String)
    result = {} of String => String
    arguments(text).each { |arg| option(arg, result) }
    result
  end

  private def option(arg : Argument, result : Hash(String, String)) : Nil
    if arg.kind == "hash"
      arg.elements.each { |item| option(item, result) }
      return
    end
    return unless arg.kind == "pair" && arg.elements.size == 2
    key, value = arg.elements
    return unless key.kind.in?("simple_symbol", "hash_key_symbol")
    name = key.value || key.text.rchop(':')
    case value.kind
    when "hash"
      option(value, result) if name.in?("controllers", "path_names")
    when "array", "symbol_array", "string_array"
      result[name] = value.values.join(',')
    when "nil"
      result[name] = ""
    when "true", "false"
      result[name] = value.text
    else
      value.string_template.try { |literal| result[name] = literal }
    end
  end
end
