require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"
require "./ts_type_schema"

module Noir
  # A source-only description of request types and the modules they depend on.
  # AST nodes stay inside the parse block. References retain the declaring
  # module's local spelling until the caller resolves its imports.
  class TsDtoModule
    alias Node = LibTreeSitter::TSNode
    record Base, name : String, pick : Array(String)? = nil, omit : Array(String) = [] of String,
      factory : Bool = false, fallback : Shape? = nil, required : Bool? = nil
    # A wrapper must return its first argument's schema, or z.object of
    # that argument when the caller passed a raw shape.
    record Wrapper, name : String, raw_shape : Bool
    record Member, type : String?, required : Bool?, enum_name : String?, shadows : Set(String)? = nil
    record Shape, fields = [] of String, bases = [] of Base, wrappers = [] of Wrapper, members = {} of String => Member do
      def +(other : Shape) : Shape
        Shape.new(fields | other.fields, bases | other.bases, wrappers | other.wrappers, members.merge(other.members))
      end

      def with_required(required : Bool) : Shape
        Shape.new(fields, bases.map(&.copy_with(required: required)), wrappers,
          members.transform_values(&.copy_with(required: required)))
      end

      def select_keys(keys : Array(String), pick : Bool) : Shape
        filtered = bases.map do |base|
          if pick
            base.copy_with(pick: base.pick.try { |previous| previous & keys } || keys)
          else
            base.copy_with(omit: base.omit | keys)
          end
        end
        selected = pick ? fields & keys : fields - keys
        kept = {} of String => Member
        unless members.empty?
          selected_names = selected.to_set
          members.each do |name, member|
            kept[name] = member if selected_names.includes?(name)
          end
        end
        Shape.new(selected, filtered, wrappers, kept)
      end
    end

    record Binding, name : String, source : String? = nil
    getter declarations = {} of String => Shape
    getter imports = {} of String => Binding
    getter exports = {} of String => Binding
    getter generic_aliases = Set(String).new
    getter aliases = {} of String => String
    getter factories = {} of String => Shape
    getter wrappers = {} of String => Bool
    getter enums = {} of String => Array(ParamSchema::Scalar)
    getter key_sets = {} of String => Array(String)
    getter literal_keys = {} of String => String
    getter type_names = Set(String).new
    getter stars = [] of String

    def self.parse(source : String, path : String, literal_keys : Hash(String, String) = {} of String => String, *, type_names : Set(String) = Set(String).new, key_sets : Hash(String, Array(String)) = {} of String => Array(String)) : self
      table = new
      table.type_names.concat(type_names)
      table.key_sets.merge!(key_sets)
      typescript = File.extname(path).downcase.in?(".ts", ".cts", ".mts")
      TreeSitter.parse(source, typescript ? LibTreeSitter.tree_sitter_typescript : LibTreeSitter.tree_sitter_tsx) do |root|
        Reader.new(source, table, literal_keys).read(root)
      end
      table
    end

    private class Reader
      @literal_keys : Hash(String, String)
      @values = {} of String => Node
      @type_values = {} of String => Node
      @type_parameters = Set(String).new
      @local_values = Set(String).new
      @invalid_declarations = Set(String).new
      @raw_shapes = {} of Pointer(Void) => Shape
      @active_raw_shapes = Set(Pointer(Void)).new
      @mask_flags = {} of Pointer(Void) => Hash(String, Bool)
      @active_masks = Set(Pointer(Void)).new

      # These operations preserve the keys of the input object, including
      # pipe, whose right-hand schema describes the *output* of the first.
      INPUT_KEYS = %w[meta describe refine superRefine pipe transform default prefault catch optional nonoptional nullable partial required strict loose passthrough strip readonly brand catchall check overwrite]

      def initialize(@source : String, @table : TsDtoModule, literal_keys : Hash(String, String))
        @literal_keys = @table.literal_keys
        @literal_keys.merge!(literal_keys)
      end

      private def text(node : Node) : String
        TreeSitter.node_text(node, @source)
      end

      private def field_text(node : Node, key : String) : String?
        TreeSitter.field(node, key).try { |child| text(child) }
      end

      def read(root : Node) : Nil
        TreeSitter.each_named_arg(root) do |statement|
          read_import(statement) if TreeSitter.node_type(statement) == "import_statement"
        end
        index_type_names(root)
        read_literal_keys(root)
        TreeSitter.each_named_arg(root) do |statement|
          node = TreeSitter.field(statement, "declaration") || statement
          if TreeSitter.node_type(node) == "enum_declaration" && (name = field_text(node, "name"))
            enum_keys(node, name)
          end
        end
        TreeSitter.each_named_arg(root) do |statement|
          case TreeSitter.node_type(statement)
          when "import_statement"
            next
          when "export_statement"
            read_exports(statement)
            node = TreeSitter.field(statement, "declaration") || TreeSitter.field(statement, "value") || next
          else
            node = statement
          end
          exported = TreeSitter.node_type(statement) == "export_statement"
          name = field_text(node, "name")
          if !name && exported && child_token?(statement, "default") && TreeSitter.node_type(node) != "identifier"
            name = "#default"
          end
          if name && exported
            key = child_token?(statement, "default") ? "default" : name
            @table.exports[key] = Binding.new(name)
          end
          case TreeSitter.node_type(node)
          when "enum_declaration"
            next
          when "class_declaration", "abstract_class_declaration", "interface_declaration", "class"
            if name
              if shape = class_shape(node)
                unless @invalid_declarations.includes?(name)
                  previous = @table.declarations[name]?
                  @table.declarations[name] = previous ? previous + shape : shape
                end
              else
                @invalid_declarations << name
                @table.declarations.delete(name)
              end
            end
          when "type_alias_declaration"
            if name && (value = TreeSitter.field(node, "value"))
              @table.aliases[name] = text(value)
              with_type_parameters(node) { type_shape(value) }.try { |shape| @table.declarations[name] = shape }
            end
          when "function_declaration"
            if name
              with_type_parameters(node) do
                record_wrapper(name, node)
                record_class_factory(name, node)
              end
            end
          when "lexical_declaration", "variable_declaration"
            next unless child_token?(node, "const")
            TreeSitter.each_named_arg(node) do |decl|
              local = field_text(decl, "name") || next
              value = TreeSitter.field(decl, "value") || next
              @table.exports[local] = Binding.new(local) if exported
              if TreeSitter.node_type(value) == "arrow_function"
                with_type_parameters(value) do
                  record_wrapper(local, value)
                  record_class_factory(local, value)
                end
              end
            end
          else
            if name == "#default"
              expression(node).try { |shape| @table.declarations["#default"] = shape }
            end
          end
        end
        @values.each { |name, value| expression(value).try { |shape| @table.declarations[name] = shape } }
        @type_values.each do |name, value|
          next if @table.generic_aliases.includes?(name)
          type_keys(value, 0).try { |keys| @table.key_sets[name] = keys }
        end
      end

      private def index_type_names(root : Node) : Nil
        @table.type_names.concat(@table.imports.keys)
        TreeSitter.each_named_arg(root) do |statement|
          node = TreeSitter.field(statement, "declaration") || statement
          field_text(node, "name").try do |name|
            @table.type_names << name
            @local_values << name if TreeSitter.node_type(node).in?("class_declaration", "abstract_class_declaration", "function_declaration", "enum_declaration")
            if TreeSitter.node_type(node) == "type_alias_declaration" && (value = TreeSitter.field(node, "value"))
              @type_values[name] = value
              @table.generic_aliases << name if TreeSitter.field(node, "type_parameters")
            end
          end
          if TreeSitter.node_type(node).in?("lexical_declaration", "variable_declaration")
            TreeSitter.each_named_arg(node) do |decl|
              pattern = TreeSitter.field(decl, "name") || next
              names = binding_names(pattern)
              @table.type_names.concat(names)
              @local_values.concat(names)
            end
          end
        end
      end

      private def binding_names(pattern : Node) : Array(String)
        names = [] of String
        stack = [pattern]
        while node = stack.pop?
          case TreeSitter.node_type(node)
          when "identifier", "shorthand_property_identifier_pattern"
            names << text(node)
          when "assignment_pattern", "object_assignment_pattern"
            TreeSitter.field(node, "left").try { |left| stack << left }
          when "pair_pattern"
            TreeSitter.field(node, "value").try { |value| stack << value }
          when "object_pattern", "array_pattern", "rest_pattern"
            TreeSitter.each_named_arg(node) { |part| stack << part }
          end
        end
        names
      end

      private def read_literal_keys(root : Node) : Nil
        @literal_keys.reject! { |key, _| @local_values.includes?(key.partition('.').first) }
        constants = {} of String => Node
        TreeSitter.each_named_arg(root) do |statement|
          node = TreeSitter.field(statement, "declaration") || statement
          next unless TreeSitter.node_type(node) == "lexical_declaration" && child_token?(node, "const")
          TreeSitter.each_named_arg(node) do |decl|
            name = TreeSitter.field(decl, "name") || next
            value = TreeSitter.field(decl, "value") || next
            constants[text(name)] = value if TreeSitter.node_type(name) == "identifier"
          end
        end
        @values = constants
        constants.each do |name, value|
          literal_key(value, constants).try { |key| @literal_keys[name] = key }
        end
      end

      private def literal_key(node : Node, constants : Hash(String, Node), depth : Int32 = 0) : String?
        return if depth > 32
        node = TreeSitter.unwrap_expression(node)
        case TreeSitter.node_type(node)
        when "string" then TreeSitter.decode_string_literal(node, @source)
        when "number" then numeric_key(text(node))
        when "identifier"
          constants[text(node)]?.try { |value| literal_key(value, constants, depth + 1) }
        end
      end

      private def read_import(statement : Node)
        from = TreeSitter.field(statement, "source") || return
        source = TreeSitter.decode_string_literal(from, @source)
        TreeSitter.each_named_arg(statement) do |clause|
          next unless TreeSitter.node_type(clause) == "import_clause"
          TreeSitter.each_named_arg(clause) do |part|
            case TreeSitter.node_type(part)
            when "identifier"
              @table.imports[text(part)] = Binding.new("default", source)
            when "namespace_import"
              TreeSitter.first_named_arg(part).try { |local| @table.imports[text(local)] = Binding.new("*", source) }
            when "named_imports"
              bindings(part, source, @table.imports)
            end
          end
        end
      end

      private def read_exports(statement : Node)
        if value = TreeSitter.field(statement, "value")
          @table.exports["default"] = Binding.new(text(value)) if TreeSitter.node_type(value) == "identifier"
        end
        source = TreeSitter.field(statement, "source").try { |from| TreeSitter.decode_string_literal(from, @source) }
        TreeSitter.each_named_arg(statement) do |clause|
          if TreeSitter.node_type(clause) == "export_clause"
            bindings(clause, source, @table.exports)
            return
          end
        end
        @table.stars << source if source && text(statement).matches?(/\bexport\s+(?:type\s+)?\*\s+from\b/)
      end

      private def bindings(clause : Node, source : String?, into : Hash(String, Binding))
        TreeSitter.each_named_arg(clause) do |spec|
          name = field_text(spec, "name") || next
          into[field_text(spec, "alias") || name] = Binding.new(name, source)
        end
      end

      private def enum_keys(node : Node, name : String)
        body = TreeSitter.field(node, "body") || return
        values = [] of ParamSchema::Scalar
        known = {} of String => ParamSchema::Scalar
        complete = true
        next_number = 0_i64.as(Int64 | Float64?)
        TreeSitter.each_named_arg(body) do |member|
          key_node = TreeSitter.field(member, "name") || member
          key = property_name(key_node) || return
          value = TreeSitter.field(member, "value")
          resolved = if value
                       raw = text(value)
                       if TreeSitter.node_type(value) == "string"
                         TreeSitter.decode_string_literal(value, @source)
                       else
                         enum_number(raw) || known[raw.lchop("#{name}.")]?
                       end
                     else
                       next_number
                     end
          if resolved
            known[key] = resolved
            values << resolved
            literal = resolved.is_a?(String) ? resolved : numeric_key(resolved.to_s)
            @literal_keys["#{name}.#{key}"] = literal if literal
            next_number = case resolved
                          when Int64   then resolved < Int64::MAX ? resolved + 1 : nil
                          when Float64 then resolved + 1
                          end
          else
            complete = false
            next_number = nil
          end
        end
        @table.enums[name] = values.uniq if complete && values.present?
      end

      private def enum_number(raw : String) : Int64 | Float64?
        TsTypeSchema.numeric_literal(raw)
      end

      # Only a single local class followed by an unconditional return of
      # that class proves the shape. Factory arguments configure defaults,
      # they are not themselves DTOs.
      private def record_class_factory(name : String, fn : Node) : Nil
        return if child_token?(fn, "async")
        body = TreeSitter.field(fn, "body") || return
        return unless TreeSitter.node_type(body) == "statement_block"
        return unless TreeSitter.named_arg_count(body) == 2
        decl = TreeSitter.first_named_arg(body) || return
        return unless TreeSitter.node_type(decl) == "class_declaration"
        local = field_text(decl, "name") || return
        TreeSitter.each_named_arg(body) do |stmt|
          next unless TreeSitter.node_type(stmt) == "return_statement"
          result = TreeSitter.first_named_arg(stmt).try { |value| TreeSitter.unwrap_expression(value) } || return
          next unless TreeSitter.node_type(result) == "identifier" && text(result) == local
          shape = class_shape(decl) || return
          # A parameter can hide a module-level base of the same name.
          # Resolving that base would require evaluating the call arguments.
          unless shape.bases.empty?
            bound = Set{local}
            if params = TreeSitter.field(fn, "parameters")
              TreeSitter.each_named_arg(params) do |param|
                pattern = TreeSitter.field(param, "pattern") || next
                TreeSitter.walk(pattern) do |part|
                  bound << text(part) if TreeSitter.node_type(part).in?("identifier", "shorthand_property_identifier_pattern")
                end
              end
            elsif param = field_text(fn, "parameter")
              bound << param
            end
            return if shape.bases.any? { |base| bound.includes?(base.name.partition('.').first) }
          end
          @table.factories[name] = shape
        end
      end

      private def class_shape(node : Node) : Shape?
        with_type_parameters(node) { read_class_shape(node) }
      end

      private def with_type_parameters(node : Node, &)
        previous = @type_parameters
        @type_parameters = previous.dup
        if params = TreeSitter.field(node, "type_parameters")
          TreeSitter.each_named_arg(params) do |param|
            field_text(param, "name").try { |name| @type_parameters << name }
          end
        end
        begin
          yield
        ensure
          @type_parameters = previous
        end
      end

      private def read_class_shape(node : Node) : Shape?
        body = TreeSitter.field(node, "body") || return
        shape = member_shape(body) || return
        TreeSitter.each_named_arg(node) do |heritage|
          case TreeSitter.node_type(heritage)
          when "class_heritage"
            TreeSitter.each_named_arg(heritage) do |clause|
              next unless TreeSitter.node_type(clause) == "extends_clause"
              base = TreeSitter.field(clause, "value") || return
              parent = expression(base)
              # Keep recognized Nest mapped types intact. For other calls,
              # resolve the callee in the declaring module before deciding
              # between a class factory and a transparent schema wrapper.
              if TreeSitter.node_type(base) == "call_expression" && (!parent || !parent.wrappers.empty?)
                callee = TreeSitter.field(base, "function") || return
                parent = Shape.new(bases: [Base.new(text(callee), factory: true, fallback: parent)])
              end
              shape += parent || return
            end
          when "extends_type_clause"
            TreeSitter.each_named_arg(heritage) { |base| shape += expression(base) || return }
          end
        end
        shape
      end

      private def type_shape(node : Node, depth : Int32 = 0) : Shape?
        return if depth > 32
        case TreeSitter.node_type(node)
        when "object_type"
          member_shape(node)
        when "parenthesized_type", "array_type", "readonly_type"
          TreeSitter.first_named_arg(node).try { |child| type_shape(child, depth + 1) }
        when "union_type"
          parts = [] of Node
          TreeSitter.each_named_arg(node) { |part| parts << part unless nullish_type?(part) }
          return unless parts.size == 1
          type_shape(parts.first, depth + 1)
        when "intersection_type"
          shape = Shape.new
          TreeSitter.each_named_arg(node) { |part| shape += type_shape(part, depth + 1) || return }
          shape
        when "type_identifier", "nested_type_identifier", "generic_type"
          expression(node, depth + 1)
        end
      end

      private def nullish_type?(node : Node, depth : Int32 = 0) : Bool
        return false if depth > 32
        if TreeSitter.node_type(node) == "parenthesized_type"
          return TreeSitter.first_named_arg(node).try { |part| nullish_type?(part, depth + 1) } || false
        end
        text(node).in?("null", "undefined")
      end

      private def member_shape(body : Node) : Shape?
        shape = Shape.new
        TreeSitter.each_named_arg(body) do |member|
          case TreeSitter.node_type(member)
          when "ERROR", "index_signature"
            return # A dictionary can receive arbitrary keys.
          when "method_definition"
            constructor_fields(member, shape) if field_text(member, "name") == "constructor"
            next
          when "public_field_definition", "property_signature", "abstract_property_signature"
            # Data property.
          else
            next
          end
          next if private_or_static?(member)
          type = TreeSitter.field(member, "type").try { |ann| TreeSitter.first_named_arg(ann) }
          value = TreeSitter.field(member, "value")
          next if type && callable_type?(type)
          next if value && function_value?(value)
          key = TreeSitter.field(member, "name") || next
          next if TreeSitter.node_type(key) == "private_property_identifier"
          name = property_name(key) || return
          shape.fields << name
          validators = {} of String => String?
          TreeSitter.each_named_arg(member) do |child|
            if TreeSitter.node_type(child) == "decorator" && (entry = validator(child))
              validators[entry[0]] = entry[1]
            end
          end
          required = if child_token?(member, "?") || validators.has_key?("IsOptional")
                       false
                     elsif validators.has_key?("IsDefined")
                       true
                     end
          enum_name = validators["IsEnum"]?
          shape.members[name] = Member.new(type.try { |item| text(item) }, required, enum_name, @type_parameters.empty? ? nil : @type_parameters)
        end
        shape
      end

      private def validator(node : Node) : Tuple(String, String?)?
        call = TreeSitter.first_named_arg(node).try { |expr| TreeSitter.unwrap_expression(expr) } || return
        return unless TreeSitter.node_type(call) == "call_expression"
        callee = TreeSitter.field(call, "function") || return
        name = text(callee)
        binding = @table.imports[name]?
        if receiver = TreeSitter.field(callee, "object")
          binding = @table.imports[text(receiver)]? || return
          return unless binding.name == "*"
          name = field_text(callee, "property") || return
        elsif binding
          name = binding.name
        else
          return if @table.type_names.includes?(name)
        end
        return if binding && binding.source != "class-validator"
        return unless name.in?("IsOptional", "IsDefined", "IsEnum")
        args = TreeSitter.field(call, "arguments")
        value = args.try { |list| TreeSitter.first_named_arg(list) }
        {name, value.try { |arg| text(arg).gsub(/\s*\.\s*/, ".") }}
      end

      private def function_value?(node : Node) : Bool
        TreeSitter.node_type(TreeSitter.unwrap_expression(node)).in?("arrow_function", "function_expression", "generator_function")
      end

      private def callable_type?(node : Node, depth : Int32 = 0) : Bool
        return false if depth > 32
        case TreeSitter.node_type(node)
        when "function_type", "constructor_type"
          true
        when "parenthesized_type"
          TreeSitter.first_named_arg(node).try { |child| callable_type?(child, depth + 1) } || false
        when "object_type"
          TreeSitter.each_named_arg(node) do |child|
            return true if TreeSitter.node_type(child).in?("call_signature", "construct_signature")
          end
          false
        when "union_type"
          found = false
          TreeSitter.each_named_arg(node) do |part|
            next if text(part).in?("null", "undefined")
            return false unless callable_type?(part, depth + 1)
            found = true
          end
          found
        else
          false
        end
      end

      private def constructor_fields(method : Node, shape : Shape)
        params = TreeSitter.field(method, "parameters") || return
        TreeSitter.each_named_arg(params) do |param|
          next unless child_token?(param, "accessibility_modifier") || child_token?(param, "readonly")
          next if private_or_static?(param)
          pattern = TreeSitter.field(param, "pattern") || next
          next unless TreeSitter.node_type(pattern) == "identifier"
          name = text(pattern)
          type = TreeSitter.field(param, "type").try { |ann| TreeSitter.first_named_arg(ann) }
          next if type && callable_type?(type)
          value = TreeSitter.field(param, "value")
          next if value && function_value?(value)
          shape.fields << name
          required = TreeSitter.node_type(param) == "optional_parameter" ? false : nil
          shape.members[name] = Member.new(type.try { |item| text(item) }, required, nil, @type_parameters.empty? ? nil : @type_parameters)
        end
      end

      private def child_token?(node : Node, kind : String) : Bool
        LibTreeSitter.ts_node_child_count(node).times do |i|
          return true if TreeSitter.node_type(LibTreeSitter.ts_node_child(node, i)) == kind
        end
        false
      end

      private def private_or_static?(member : Node) : Bool
        LibTreeSitter.ts_node_child_count(member).times do |i|
          child = LibTreeSitter.ts_node_child(member, i)
          return true if TreeSitter.node_type(child) == "static"
          return true if TreeSitter.node_type(child) == "accessibility_modifier" && text(child) != "public"
        end
        false
      end

      private def property_name(key : Node) : String?
        case TreeSitter.node_type(key)
        when "property_identifier", "shorthand_property_identifier"
          text(key)
        when "number"
          numeric_key(text(key))
        when "string"
          TreeSitter.decode_string_literal(key, @source)
        when "computed_property_name"
          TreeSitter.first_named_arg(key).try do |expr|
            expr = TreeSitter.unwrap_expression(expr)
            TreeSitter.node_type(expr).in?("string", "number") ? property_name(expr) : @literal_keys[text(expr)]?
          end
        end
      end

      private def numeric_key(raw : String) : String?
        number = TsTypeSchema.numeric_literal(raw) || return
        return number.to_s if number.is_a?(Int64)
        return unless number.abs <= TsTypeSchema::MAX_SAFE_INTEGER
        return number.to_i64.to_s if number == number.trunc
        value = number.to_s
        value unless value.includes?('e') || value.includes?('E')
      end

      private def static_value(node : Node, depth : Int32 = 0) : Node?
        return if depth > 32
        node = TreeSitter.unwrap_expression(node)
        return node unless TreeSitter.node_type(node).in?("identifier", "shorthand_property_identifier")
        @values[text(node)]?.try { |value| static_value(value, depth + 1) }
      end

      private def static_object(node : Node) : Node?
        value = static_value(node) || return
        value if TreeSitter.node_type(value) == "object"
      end

      private def mask_flags(node : Node, depth : Int32 = 0) : Hash(String, Bool)?
        return if depth > 32
        obj = static_object(node) || return
        if cached = @mask_flags[obj.id]?
          return cached
        end
        return unless @active_masks.add?(obj.id)
        begin
          flags = {} of String => Bool
          TreeSitter.each_named_arg(obj) do |pair|
            if TreeSitter.node_type(pair) == "spread_element"
              source = TreeSitter.first_named_arg(pair) || return
              flags.merge!(mask_flags(source, depth + 1) || return)
            else
              key = TreeSitter.field(pair, "key") || pair
              name = property_name(key) || return
              value = TreeSitter.field(pair, "value") || pair
              value = static_value(value) || return
              kind = TreeSitter.node_type(value)
              return unless kind.in?("true", "false")
              flags[name] = kind == "true"
            end
          end
          @mask_flags[obj.id] = flags
        ensure
          @active_masks.delete(obj.id)
        end
      end

      private def raw_shape(node : Node, depth : Int32 = 0) : Shape?
        return if depth > 32
        node = TreeSitter.unwrap_expression(node)
        case TreeSitter.node_type(node)
        when "identifier"
          @values[text(node)]?.try { |value| raw_shape(value, depth + 1) }
        when "member_expression"
          return unless field_text(node, "property") == "shape"
          source = TreeSitter.field(node, "object") || return
          return unless object_schema?(source)
          expression(source, depth + 1)
        when "object"
          if cached = @raw_shapes[node.id]?
            return cached
          end
          return unless @active_raw_shapes.add?(node.id)
          begin
            shape = Shape.new
            TreeSitter.each_named_arg(node) do |pair|
              if TreeSitter.node_type(pair) == "spread_element"
                source = TreeSitter.first_named_arg(pair) || return
                spread = raw_shape(source, depth + 1) || return
                shape.fields.concat(spread.fields)
                shape.bases.concat(spread.bases)
                shape.wrappers.concat(spread.wrappers)
                shape.members.merge!(spread.members)
              else
                key = TreeSitter.field(pair, "key") || pair
                shape.fields << (property_name(key) || return)
              end
            end
            shape.fields.uniq!
            shape.bases.uniq!
            shape.wrappers.uniq!
            @raw_shapes[node.id] = shape
          ensure
            @active_raw_shapes.delete(node.id)
          end
        end
      end

      private def zod_namespace?(node : Node, depth : Int32 = 0) : Bool
        return false if depth > 32
        node = TreeSitter.unwrap_expression(node)
        case TreeSitter.node_type(node)
        when "identifier"
          name = text(node)
          if binding = @table.imports[name]?
            return binding.source.in?("zod", "zod/v3", "zod/v4", "zod/mini", "zod/v4/mini") && binding.name.in?("z", "*", "default")
          end
          if value = @values[name]?
            return zod_namespace?(value, depth + 1)
          end
          name == "z" && !@table.type_names.includes?(name)
        when "member_expression"
          receiver = TreeSitter.field(node, "object") || return false
          field_text(node, "property") == "z" && zod_namespace?(receiver, depth + 1)
        when "call_expression"
          callee = TreeSitter.field(node, "function") || return false
          return false unless text(callee) == "require"
          return false if @table.type_names.includes?("require")
          args = TreeSitter.field(node, "arguments") || return false
          value = TreeSitter.first_named_arg(args) || return false
          TreeSitter.node_type(value) == "string" && TreeSitter.decode_string_literal(value, @source).in?("zod", "zod/v3", "zod/v4", "zod/mini", "zod/v4/mini")
        else
          false
        end
      end

      private def object_schema?(node : Node, depth : Int32 = 0) : Bool
        return false if depth > 32
        node = TreeSitter.unwrap_expression(node)
        if TreeSitter.node_type(node) == "identifier"
          return @values[text(node)]?.try { |value| object_schema?(value, depth + 1) } || false
        end
        return false unless TreeSitter.node_type(node) == "call_expression"
        callee = TreeSitter.field(node, "function") || return false
        receiver = TreeSitter.field(callee, "object") || return false
        property = field_text(callee, "property") || return false
        return zod_namespace?(receiver) if property.in?("object", "strictObject", "looseObject")
        property.in?("extend", "safeExtend", "merge", "pick", "omit", "partial", "required", "strict", "loose", "passthrough", "strip", "readonly", "describe", "meta", "catchall") && object_schema?(receiver, depth + 1)
      end

      private def parameter_written?(body : Node, name : String) : Bool
        before = Fiber.current.noir_ts_walk_cutoffs
        written = false
        TreeSitter.walk(body) do |node|
          kind = TreeSitter.node_type(node)
          left = if kind.in?("assignment_expression", "augmented_assignment_expression")
                   TreeSitter.field(node, "left")
                 elsif kind == "update_expression"
                   TreeSitter.field(node, "argument")
                 end
          next unless left
          left = TreeSitter.unwrap_expression(left)
          if TreeSitter.node_type(left) == "identifier"
            written = true if text(left) == name
          elsif TreeSitter.node_type(left).in?("array_pattern", "object_pattern")
            TreeSitter.walk(left) do |part|
              written = true if TreeSitter.node_type(part).in?("identifier", "shorthand_property_identifier_pattern") && text(part) == name
            end
          end
        end
        written || Fiber.current.noir_ts_walk_cutoffs != before
      end

      # A local validator wrapper is transparent only when its sole result
      # is its schema parameter (possibly refined). Arbitrary calls can
      # replace the entire shape.
      private def record_wrapper(local : String, fn : Node) : Nil
        return if child_token?(fn, "async")
        name = if params = TreeSitter.field(fn, "parameters")
                 param = TreeSitter.first_named_arg(params) || return
                 field_text(param, "pattern")
               else
                 field_text(fn, "parameter")
               end
        return unless name
        body = TreeSitter.field(fn, "body") || return
        return if parameter_written?(body, name)
        result = body
        if TreeSitter.node_type(body) == "statement_block"
          found = nil.as(Node?)
          TreeSitter.each_named_arg(body) do |stmt|
            case TreeSitter.node_type(stmt)
            when "lexical_declaration" then next
            when "return_statement"
              return if found
              found = TreeSitter.first_named_arg(stmt)
            else return
            end
          end
          result = found || return
        end
        raw_shape = false
        loop do
          result = TreeSitter.unwrap_expression(result)
          break unless TreeSitter.node_type(result) == "call_expression"
          callee = TreeSitter.field(result, "function").try { |value| TreeSitter.unwrap_expression(value) } || return
          receiver = TreeSitter.field(callee, "object") || return
          property = field_text(callee, "property")
          if property == "object" && zod_namespace?(receiver)
            args = TreeSitter.field(result, "arguments") || return
            result = TreeSitter.first_named_arg(args).try { |value| TreeSitter.unwrap_expression(value) } || return
            raw_shape = true
            break
          end
          return unless INPUT_KEYS.includes?(property)
          result = receiver
        end
        @table.wrappers[local] = raw_shape if TreeSitter.node_type(result) == "identifier" && text(result) == name
      end

      private def expression(node : Node, depth : Int32 = 0) : Shape?
        return if depth > 32
        node = TreeSitter.unwrap_expression(node)
        case TreeSitter.node_type(node)
        when "object"
          raw_shape(node)
        when "class"
          class_shape(node)
        when "identifier", "type_identifier", "nested_type_identifier", "member_expression"
          name = TsTypeSchema.reference_name(node, @source) || return
          return if @type_parameters.includes?(name.partition('.').first)
          Shape.new(bases: [Base.new(name)])
        when "generic_type"
          generic_shape(node, depth + 1)
        when "call_expression"
          callee = TreeSitter.field(node, "function") || return
          args = [] of Node
          TreeSitter.field(node, "arguments").try { |list| TreeSitter.each_named_arg(list) { |arg| args << arg } }
          mapped = mapped_callee(callee)
          if !mapped && (receiver = TreeSitter.field(callee, "object"))
            property = field_text(callee, "property") || return
            return schema_method(receiver, property, args, depth + 1)
          end
          name = mapped || text(callee)
          arg = args.first? || return
          case mapped
          when "IntersectionType"
            shape = Shape.new
            args.each { |base| shape += expression(base, depth + 1) || return }
            shape
          when "PickType", "OmitType"
            array = args[1]?.try { |keys| TreeSitter.unwrap_expression(keys) } || return
            return unless TreeSitter.node_type(array) == "array"
            keys = [] of String
            TreeSitter.each_named_arg(array) do |key|
              return unless TreeSitter.node_type(key) == "string"
              keys << TreeSitter.decode_string_literal(key, @source)
            end
            expression(arg, depth + 1).try &.select_keys(keys, name == "PickType")
          when "PartialType", "RequiredType"
            expression(arg, depth + 1).try &.with_required(mapped == "RequiredType")
          when "createZodDto"
            expression(arg, depth + 1)
          else
            raw_shape = !static_object(arg).nil?
            shape = raw_shape ? raw_shape(arg) : expression(arg, depth + 1)
            shape.try { |input| input + Shape.new(wrappers: [Wrapper.new(name, raw_shape)]) }
          end
        end
      end

      private def mapped_callee(callee : Node) : String?
        name = text(callee)
        binding = @table.imports[name]?
        if TreeSitter.node_type(callee) == "member_expression"
          receiver = TreeSitter.field(callee, "object") || return
          binding = @table.imports[text(receiver)]? || return
          return unless binding.name == "*"
          name = field_text(callee, "property") || return
        elsif binding
          name = binding.name
        else
          return if @table.type_names.includes?(name)
          return name if name.in?("PartialType", "RequiredType", "PickType", "OmitType", "IntersectionType", "createZodDto")
          return
        end
        name if {"@nestjs/mapped-types", "@nestjs/swagger", "@nestjs/graphql", "nestjs-zod"}.includes?(binding.source)
      end

      private def generic_shape(node : Node, depth : Int32) : Shape?
        name = TreeSitter.field(node, "name") || return
        key = text(name)
        return if @type_parameters.includes?(key)
        unless @table.type_names.includes?(key)
          if key.in?("Partial", "Required")
            args = TreeSitter.field(node, "type_arguments") || return
            item = TreeSitter.first_named_arg(args) || return
            return type_shape(item, depth + 1).try &.with_required(key == "Required")
          end
          if key == "Record"
            args = TreeSitter.field(node, "type_arguments") || return
            parts = [] of Node
            TreeSitter.each_named_arg(args) { |part| parts << part }
            return unless parts.size == 2
            keys = type_keys(parts[0], depth + 1) || return
            members = keys.to_h { |field_key| {field_key, Member.new(text(parts[1]), nil, nil, @type_parameters.empty? ? nil : @type_parameters)} }
            return Shape.new(keys, members: members)
          end
          if key.in?("Pick", "Omit")
            args = TreeSitter.field(node, "type_arguments") || return
            parts = [] of Node
            TreeSitter.each_named_arg(args) { |part| parts << part }
            return unless parts.size == 2
            keys = type_keys(parts[1], depth + 1) || return
            return type_shape(parts[0], depth + 1).try &.select_keys(keys, key == "Pick")
          end
          if key.in?("Array", "ReadonlyArray", "Readonly", "NonNullable")
            args = TreeSitter.field(node, "type_arguments") || return
            item = TreeSitter.first_named_arg(args) || return
            return type_shape(item, depth + 1)
          end
        end
        expression(name, depth + 1)
      end

      private def type_keys(node : Node, depth : Int32) : Array(String)?
        return if depth > 32
        case TreeSitter.node_type(node)
        when "type_identifier"
          name = text(node)
          return if @type_parameters.includes?(name) || @table.generic_aliases.includes?(name)
          if keys = @table.key_sets[name]?
            return keys
          end
          value = @type_values[name]? || return
          keys = type_keys(value, depth + 1) || return
          @table.key_sets[name] = keys
        when "literal_type"
          key = TreeSitter.first_named_arg(node).try { |value| property_name(value) } || return
          [key]
        when "union_type"
          keys = [] of String
          TreeSitter.each_named_arg(node) { |part| keys.concat(type_keys(part, depth + 1) || return) }
          keys.uniq
        when "parenthesized_type"
          TreeSitter.first_named_arg(node).try { |part| type_keys(part, depth + 1) }
        when "predefined_type"
          [] of String if text(node) == "never"
        end
      end

      private def schema_method(receiver : Node, property : String, args : Array(Node), depth : Int32) : Shape?
        arg = args.first?
        case property
        when "union", "discriminatedUnion", "intersection"
          return unless zod_namespace?(receiver)
          if property == "intersection"
            return unless args.size == 2
            first = expression(args[0], depth + 1) || return
            other = expression(args[1], depth + 1) || return
            return first + other
          end
          tuple = (property == "discriminatedUnion" ? args[1]? : arg).try { |value| static_value(value) } || return
          return unless TreeSitter.node_type(tuple) == "array"
          shape = Shape.new
          TreeSitter.each_named_arg(tuple) { |item| shape += expression(item, depth + 1) || return }
          shape
        when "object", "strictObject", "looseObject"
          return unless zod_namespace?(receiver) && arg
          raw_shape(arg)
        when "array"
          # A DTO array still has the object fields carried by each item.
          if zod_namespace?(receiver) && arg
            expression(arg, depth + 1)
          elsif arg.nil?
            expression(receiver, depth + 1)
          end
        when "class"
          # zod-class declares class members in the object passed to Z.class.
          return unless text(receiver) == "Z" && arg
          raw_shape(arg)
        when "merge", "and", "or"
          other = arg.try { |value| expression(value, depth + 1) } || return
          base = expression(receiver, depth) || return
          base + other
        when "extend", "safeExtend"
          extra = arg.try { |obj| raw_shape(obj) } || return
          base = expression(receiver, depth) || return
          base + extra
        when "pick", "omit"
          flags = arg.try { |obj| mask_flags(obj) } || return
          keys = flags.select { |_, enabled| enabled }.keys
          expression(receiver, depth).try &.select_keys(keys, property == "pick")
        else
          expression(receiver, depth) if INPUT_KEYS.includes?(property)
        end
      end
    end
  end
end
