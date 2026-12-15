require "./entry_point_syntax"

module Noir::BullmqExtractor
  extend self
  alias AST = Noir::EntryPointSyntax
  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode

  record Worker, queue : String, resolved : Bool, line : Int32, params : Array(String)

  def extract(source : String, path : String) : Array(Worker)
    workers = [] of Worker
    TS.parse_js_family(source, path) do |root|
      names = constructors(root, source)
      next if names.empty?
      handlers = {} of String => Node
      TS.each_named_child(root) do |item|
        declaration = TS.node_type(item) == "export_statement" ? TS.field(item, "declaration") : item
        next unless declaration
        case TS.node_type(declaration)
        when "function_declaration"
          handlers[AST.field_text(declaration, "name", source)] = declaration
        when "lexical_declaration", "variable_declaration"
          TS.each_named_child(declaration) do |variable|
            next unless TS.node_type(variable) == "variable_declarator"
            value = TS.field(variable, "value") || next
            next unless TS.node_type(value).in?("arrow_function", "function_expression")
            handlers[AST.field_text(variable, "name", source)] = value
          end
        end
      end
      TS.walk(root) do |node|
        next unless TS.node_type(node) == "new_expression" && names.includes?(AST.field_text(node, "constructor", source))
        args = AST.arguments(node)
        next unless (queue_node = args[0]?) && (processor = args[1]?)
        written = TS.node_text(queue_node, source)
        literal = AST.quoted(written)
        handler = handlers[TS.node_text(processor, source)]? || processor
        workers << Worker.new(literal || written, !literal.nil?, TS.node_start_row(node) + 1, payload_fields(handler, source))
      end
    end
    workers
  end

  private def constructors(root : Node, source : String) : Set(String)
    names = Set(String).new
    TS.each_named_child(root) do |item|
      text = TS.node_text(item, source)
      if TS.node_type(item) == "import_statement"
        next unless AST.quoted(AST.field_text(item, "source", source)) == "bullmq"
        if found = text.match(/\{[^}]*\bWorker\b(?:\s+as\s+(\w+))?/)
          names << (found[1]? || "Worker")
        elsif found = text.match(/\*\s+as\s+(\w+)/)
          names << "#{found[1]}.Worker"
        end
      elsif TS.node_type(item).in?("lexical_declaration", "variable_declaration")
        TS.each_named_child(item) do |decl|
          value = AST.field_text(decl, "value", source)
          next unless value.matches?(/\Arequire\(\s*["']bullmq["']\s*\)\z/)
          name = AST.field_text(decl, "name", source)
          if match = name.match(/\{[^}]*\bWorker\b(?:\s*:\s*(\w+))?/)
            names << (match[1]? || "Worker")
          elsif name.matches?(/\A\w+\z/)
            names << "#{name}.Worker"
          end
        end
      end
    end
    names
  end

  private def payload_fields(handler : Node, source : String) : Array(String)
    fields = [] of String
    parameters = TS.field(handler, "parameters")
    parameter = TS.field(handler, "parameter") || parameters.try { |list| TS.first_named_arg(list) }
    return fields unless parameter && (body = TS.field(handler, "body"))
    pattern = TS.field(parameter, "pattern") || parameter
    return fields unless TS.node_type(pattern) == "identifier"
    data = "#{TS.node_text(pattern, source)}.data"
    TS.walk(body) do |node|
      case TS.node_type(node)
      when "member_expression"
        next unless data_access?(node, data, source)
        fields << AST.field_text(node, "property", source)
      when "subscript_expression"
        next unless data_access?(node, data, source)
        AST.quoted(AST.field_text(node, "index", source)).try { |key| fields << key }
      when "variable_declarator"
        next unless clean(AST.field_text(node, "value", source)) == data
        next unless (object = TS.field(node, "name")) && TS.node_type(object) == "object_pattern"
        TS.each_named_arg(object) do |property|
          case TS.node_type(property)
          when "shorthand_property_identifier_pattern" then fields << TS.node_text(property, source)
          when "pair_pattern"
            key = AST.field_text(property, "key", source)
            fields << (AST.quoted(key) || key)
          end
        end
      end
    end
    fields.reject(&.empty?).uniq!
  end

  private def data_access?(node : Node, data : String, source : String) : Bool
    clean(AST.field_text(node, "object", source)) == data
  end

  private def clean(text : String) : String
    text.gsub(/\s+/, "").gsub("?.", ".")
  end
end
