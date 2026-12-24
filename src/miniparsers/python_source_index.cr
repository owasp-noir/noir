require "./entry_point_syntax"
require "./python_route_extractor_ts"
require "./extraction_result_cache"

module Noir
  # Each record owns its source text. Rows are zero-based like the decorator
  # and factory extractors. A call's parent indexes the closest enclosing call.
  class PythonSourceIndex
    alias TS = TreeSitter
    alias AST = EntryPointSyntax
    alias Node = LibTreeSitter::TSNode

    record Argument, text : String, keyword : String?, value : String, kind : String,
      literal : String?, strings : Array(String)?, reference : String?, elements : Array(String)?
    record Call, callee : String, receiver : String, name : String, args : Array(Argument),
      row : Int32, end_row : Int32, start_byte : Int32, end_byte : Int32, parent : Int32?,
      binding : String?, scope : Int32?, definition_row : Int32?, column : Int32, container : String? do
      def keyword(name : String) : String?
        args.find(&.keyword.==(name)).try(&.value)
      end

      def argument(position : Int32, keyword : String) : Argument?
        args.find(&.keyword.==(keyword)) || args[position]?.try { |arg| arg if arg.keyword.nil? }
      end

      def methods(keyword : String = "methods") : Array(String)
        arg = args.find(&.keyword.==(keyword)) || return [] of String
        if value = arg.literal
          return [value.upcase]
        end
        arg.strings.try(&.map(&.upcase).uniq!) || [] of String
      end

      def arguments : String
        args.join(", ", &.text)
      end
    end

    record Field, name : String, type : String, default : String, scope : Int32?, row : Int32
    record Pair, key : String, value : String, scope : Int32?, row : Int32
    record Parameter, name : String, type : String, default : String
    record Read, receiver : String, key : String, scope : Int32?, row : Int32
    record Attribute, receiver : String, name : String, scope : Int32?, row : Int32, invoked : Bool
    record Declaration, name : String, row : Int32, end_row : Int32, scope : Int32?,
      bases : Array(String), params : Array(Parameter), body : String, body_row : Int32, return_type : String
    record Assignment, name : String, row : Int32, scope : Int32?, kind : String, value : String, targets : Array(String), receiver : String, literal : String?, strings : Array(String)?
    record Import, name : String, target : String, row : Int32, scope : Int32?

    getter decorators = {} of Int32 => Array(String)
    getter fields = [] of Field
    getter pairs = [] of Pair
    getter? main_guard = false
    getter indices = [] of Read
    getter reads = [] of Read
    getter attributes = [] of Attribute
    getter class_rows = {} of Int32 => Declaration
    getter methods_by_scope = {} of Int32 => Array(Declaration)
    getter function_rows = {} of Int32 => Declaration
    getter calls = [] of Call
    getter classes = [] of Declaration
    getter functions = [] of Declaration
    getter assignments = [] of Assignment
    getter imports = [] of Import

    @@cache = Hash(UInt64, PythonSourceIndex).new
    @@mutex = Mutex.new

    ExtractionResultCache.register_clearer do
      @@mutex.synchronize { @@cache.clear }
    end

    def self.parse(source : String) : PythonSourceIndex
      key = ExtractionResultCache.source_fingerprint(source)
      ExtractionResultCache.fetch(@@cache, key, @@mutex) { new(source) }
    end

    def self.string_mapping(source : String, name : String) : Array(Tuple(String, String))
      pairs = [] of Tuple(String, String)
      TS.parse_python(source) do |root|
        TS.walk(root) do |node|
          next unless TS.node_type(node) == "assignment" && AST.field_text(node, "left", source) == name
          value = TS.field(node, "right") || next
          next unless TS.node_type(value) == "dictionary"
          TS.each_named_arg(value) do |pair|
            key = TS.field(pair, "key") || next
            item = TS.field(pair, "value") || next
            left = TreeSitterPythonRouteExtractor.string_literal(key, source) || next
            right = TreeSitterPythonRouteExtractor.string_literal(item, source) || next
            pairs << {left, right}
          end
        end
      end
      pairs
    end

    def initialize(source : String)
      TS.parse_python(source) { |root| visit(root, source, nil, nil, false) }
    end

    private def visit(node : Node, source : String, scope : Int32?, parent : Int32?, decorator : Bool, container : String? = nil) : Nil
      kind = TS.node_type(node)
      case kind
      when "class_definition", "function_definition"
        decl = declaration(node, source, scope)
        if kind == "class_definition"
          @classes << decl
          @class_rows[decl.row] = decl
        else
          @functions << decl
          (@methods_by_scope[scope] ||= [] of Declaration) << decl if scope
          @function_rows[decl.row] = decl
        end
        scope = decl.row
      when "decorator"
        decorator = true
        if (parent_def = TS.parent(node)) && (definition = TS.field(parent_def, "definition")) && (expr = TS.first_named_arg(node))
          ref = TS.field(expr, "function") || expr
          (@decorators[TS.node_start_row(definition)] ||= [] of String) << TS.node_text(ref, source)
        end
      when "import_from_statement", "import_statement"
        collect_imports(node, source, scope)
        return
      when "if_statement"
        if condition = TS.field(node, "condition")
          condition = TS.unwrap_expression(condition)
          if TS.node_type(condition) == "comparison_operator" && AST.field_text(condition, "operators", source) == "=="
            parts = [] of Node
            TS.each_named_arg(condition) { |part| parts << part }
            if parts.size == 2 && TS.node_text(parts.first, source) == "__name__" &&
               TreeSitterPythonRouteExtractor.string_literal(parts.last, source) == "__main__"
              @main_guard = true
            end
          end
        end
      when "attribute"
        if object = TS.field(node, "object")
          invoked = TS.parent(node).try { |outer| TS.node_type(outer) == "call" && TS.field(outer, "function").try(&.id) == node.id }
          @attributes << Attribute.new(receiver_text(object, source), AST.field_text(node, "attribute", source), scope, TS.node_start_row(node), !!invoked)
        end
      when "comparison_operator"
        if AST.field_text(node, "operators", source).in?("in", "not in")
          parts = [] of Node
          TS.each_named_arg(node) { |part| parts << part }
          if parts.size == 2 && (key = TreeSitterPythonRouteExtractor.string_literal(parts.first, source))
            @reads << Read.new(receiver_text(parts.last, source), key, scope, TS.node_start_row(node))
          end
        end
      when "subscript"
        if (object = TS.field(node, "value")) && (key = TS.field(node, "subscript"))
          if literal = TreeSitterPythonRouteExtractor.string_literal(key, source)
            @reads << Read.new(receiver_text(object, source), literal, scope, TS.node_start_row(node))
          elsif TS.node_type(key) == "integer"
            @indices << Read.new(receiver_text(object, source), TS.node_text(key, source), scope, TS.node_start_row(node))
          end
        end
      when "pair"
        if key_node = TS.field(node, "key")
          if literal = TreeSitterPythonRouteExtractor.string_literal(key_node, source)
            @pairs << Pair.new(literal, AST.field_text(node, "value", source), scope, TS.node_start_row(node))
          end
        end
      when "assignment"
        lhs = AST.field_text(node, "left", source)
        if type = TS.field(node, "type")
          @fields << Field.new(lhs, TS.node_text(type, source), AST.field_text(node, "right", source), scope, TS.node_start_row(node))
        end
        if right = TS.field(node, "right")
          value = TS.unwrap_expression(right)
          container = lhs if TS.node_type(value).in?("list", "tuple", "set")
          targets = [] of String
          if (left = TS.field(node, "left")) && TS.node_type(left).in?("pattern_list", "tuple_pattern", "list_pattern")
            TS.each_named_arg(left) { |item| targets << TS.node_text(item, source) }
          end
          strings = nil.as(Array(String)?)
          if TS.node_type(value).in?("list", "tuple", "set")
            literals = [] of String
            TS.each_named_arg(value) do |item|
              TreeSitterPythonRouteExtractor.string_literal(item, source).try { |text| literals << text }
            end
            strings = literals
          end
          @assignments << Assignment.new(lhs, TS.node_start_row(node), scope, TS.node_type(value), TS.node_text(value, source),
            targets, receiver_text(value, source), TreeSitterPythonRouteExtractor.string_literal(value, source), strings)
        end
      when "call"
        if function = TS.field(node, "function")
          callee = TS.node_text(function, source)
          receiver = TS.field(function, "object").try { |object| receiver_text(object, source) }.to_s
          name = TS.field(function, "attribute").try { |part| TS.node_text(part, source) } || callee
          args = AST.arguments(node).map do |arg|
            kw = TS.node_type(arg) == "keyword_argument"
            key = AST.field_text(arg, "name", source) if kw
            expr = TS.unwrap_expression(kw ? TS.field(arg, "value") || arg : arg)
            elements = nil.as(Array(String)?)
            strings = case TS.node_type(expr)
                      when "list", "tuple", "set"
                        items = [] of String
                        values = [] of String
                        TS.each_named_arg(expr) do |element|
                          items << TS.node_text(element, source)
                          TreeSitterPythonRouteExtractor.string_literal(element, source).try { |value| values << value }
                        end
                        elements = items
                        values
                      end
            reference = case TS.node_type(expr)
                        when "identifier", "attribute" then TS.node_text(expr, source)
                        when "call"                    then AST.field_text(expr, "function", source)
                        end
            Argument.new(TS.node_text(arg, source), key, TS.node_text(expr, source), TS.node_type(expr),
              TreeSitterPythonRouteExtractor.string_literal(expr, source), strings, reference, elements)
          end
          call = Call.new(callee, receiver, name, args, TS.node_start_row(node), TS.node_end_row(node),
            LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i,
            parent, binding(node, source), scope, definition_row(node, decorator), LibTreeSitter.ts_node_start_point(node).column.to_i, container)
          if name.in?("get", "getlist", "getall", "getone", "pop", "__getitem__") && (literal = call.argument(0, "key").try(&.literal))
            @reads << Read.new(receiver, literal, scope, call.row)
          end
          parent = @calls.size
          @calls << call
        end
      end
      TS.each_named_child(node) { |child| visit(child, source, scope, parent, decorator, container) }
    end

    # Optional request maps often have a fallback, e.g. (request.params or {}).
    private def receiver_text(node : Node, source : String) : String
      expr = TS.unwrap_expression(node)
      if TS.node_type(expr) == "await"
        expr = TS.first_named_arg(expr) || expr
      end
      if TS.node_type(expr) == "boolean_operator" && AST.field_text(expr, "operator", source) == "or" &&
         AST.field_text(expr, "right", source) == "{}"
        expr = TS.field(expr, "left") || expr
      end
      TS.node_text(expr, source)
    end

    private def definition_row(node : Node, decorator : Bool) : Int32?
      return unless decorator
      parent = TS.parent(node) || return
      return unless TS.node_type(parent) == "decorator"
      decorated = TS.parent(parent) || return
      TS.field(decorated, "definition").try { |definition| TS.node_start_row(definition) }
    end

    private def binding(node : Node, source : String) : String?
      parent = TS.parent(node)
      while parent && TS.node_type(parent) == "parenthesized_expression"
        node = parent
        parent = TS.parent(node)
      end
      return unless parent && TS.node_type(parent) == "assignment" && TS.field(parent, "right").try(&.id) == node.id
      AST.field_text(parent, "left", source)
    end

    private def declaration(node : Node, source : String, scope : Int32?) : Declaration
      bases = [] of String
      parameters = [] of Parameter
      if supers = TS.field(node, "superclasses")
        TS.each_named_arg(supers) { |base| bases << TS.node_text(base, source) }
      end
      if params = TS.field(node, "parameters")
        TS.each_named_arg(params) do |param|
          name = case TS.node_type(param)
                 when "identifier", "list_splat_pattern", "dictionary_splat_pattern" then param
                 when "typed_parameter"                                              then TS.first_named_arg(param)
                 else                                                                     TS.field(param, "name")
                 end
          next unless name
          parameters << Parameter.new(TS.node_text(name, source), AST.field_text(param, "type", source), AST.field_text(param, "value", source))
        end
      end
      body = TS.field(node, "body") || node
      Declaration.new(AST.field_text(node, "name", source), TS.node_start_row(node), TS.node_end_row(node),
        scope, bases, parameters, TS.node_text(body, source), TS.node_start_row(body), AST.field_text(node, "return_type", source))
    end

    private def collect_imports(node : Node, source : String, scope : Int32?)
      mod = TS.field(node, "module_name")
      prefix = mod.try { |part| TS.node_text(part, source) }
      TS.each_named_arg(node) do |item|
        next if mod.try(&.id) == item.id
        next unless TS.node_type(item).in?("aliased_import", "dotted_name")
        target = TS.node_text(TS.field(item, "name") || item, source)
        name = TS.field(item, "alias").try { |part| TS.node_text(part, source) } || target
        @imports << Import.new(name, prefix ? "#{prefix}.#{target}" : target, TS.node_start_row(item), scope)
      end
    end
  end
end
