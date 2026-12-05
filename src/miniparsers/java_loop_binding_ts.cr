require "../ext/tree_sitter/tree_sitter"

module Noir
  # The values a Java loop variable takes when its loop iterates a literal
  # table: `for (T r : ITER)` or `ITER.forEach(r -> ...)` (also through
  # `.stream()`), where ITER is `List.of` / `Set.of` / `Stream.of` /
  # `Arrays.asList(...)`, `new T[]{...}`, or a name whose declaration in
  # scope is initialised with one and never reassigned. Names are looked up
  # through the scopes around their use (lambda and method parameters,
  # locals, fields of the enclosing class), so a parameter that shadows a
  # field is the parameter, whose value is unknown. A loop whose body can
  # skip an element (a branch, jump or conditional expression anywhere in
  # it) and a table the scope may mutate (any call on it other than
  # `forEach` / `stream`, being passed to a call, or assignment) are not read.
  module JavaLoopBinding
    extend self

    alias TS = Noir::TreeSitter
    alias Node = LibTreeSitter::TSNode

    VALUE_RE  = /\A([A-Za-z_$][\w$]*)(?:\s*\.\s*([A-Za-z_$][\w$]*)\s*(?:\(\s*\))?)?\z/
    FACTORIES = {"List.of", "Set.of", "Stream.of", "Arrays.asList",
                 "java.util.List.of", "java.util.Set.of", "java.util.stream.Stream.of", "java.util.Arrays.asList"}
    TYPE_BODIES = {"class_body", "interface_body", "enum_body"}
    BRANCHES    = {"if_statement", "switch_expression", "switch_statement", "continue_statement",
                   "break_statement", "return_statement", "throw_statement", "yield_statement",
                   "ternary_expression"}
    READ_ONLY_CALLS = {"forEach", "stream"}

    # Source text of what `expression` (`name`, `name.component()` or
    # `name.component`) evaluates to for each element of the table the loop
    # binding `name` iterates, used at byte `position` of `source`. A
    # component reads the matching constructor argument of a record declared
    # once in `root` that does not mention it in its body. nil unless every
    # element is known.
    def element_values(root : Node, source : String, position : Int32, expression : String) : Array(String)?
      return unless value = expression.strip.match(VALUE_RE)
      name, component = value[1], value[2]?
      return unless binder = binding(node_at(root, position), name, position, source)
      iterable = case TS.node_type(binder)
                 when "enhanced_for_statement" then TS.field(binder, "value")
                 when "lambda_expression"      then for_each_receiver(binder, source)
                 end
      return unless iterable && (body = TS.field(binder, "body"))
      return if assigned?(body, name, source) || branches?(body)
      return unless elements = table_elements(iterable, source, true)
      return if elements.empty?
      return elements.map { |element| TS.node_text(element, source) } unless component
      elements.map { |element| record_argument(root, source, element, component) || return }
    end

    # The node declaring `name` as seen from `node`: a lambda, for-each,
    # method or constructor that binds it, or the `variable_declarator` of a
    # local declared before `position` or a field of the innermost class.
    # nil past the innermost class body (an inherited or outer field).
    private def binding(node : Node?, name : String, position : Int32, source : String) : Node?
      while node
        case type = TS.node_type(node)
        when "lambda_expression", "method_declaration", "constructor_declaration"
          params = TS.field(node, "parameters")
          return node if params && parameter_names(params, source).includes?(name)
        when "enhanced_for_statement"
          return node if TS.field(node, "name").try { |id| TS.node_text(id, source) } == name
        when "catch_clause"
          TS.each_named_child(node) do |param|
            return node if TS.node_type(param) == "catch_formal_parameter" && TS.field(param, "name").try { |id| TS.node_text(id, source) } == name
          end
        end
        TS.each_named_child(node) do |child|
          next unless {"local_variable_declaration", "field_declaration", "constant_declaration"}.includes?(TS.node_type(child))
          next unless TYPE_BODIES.includes?(type) || LibTreeSitter.ts_node_end_byte(child) <= position
          TS.each_named_child(child) do |declarator|
            next unless TS.node_type(declarator) == "variable_declarator"
            return declarator if TS.field(declarator, "name").try { |id| TS.node_text(id, source) } == name
          end
        end
        return if TYPE_BODIES.includes?(type)
        node = TS.parent(node)
      end
    end

    private def parameter_names(params : Node, source : String) : Array(String)
      return [TS.node_text(params, source)] if TS.node_type(params) == "identifier"
      names = [] of String
      TS.each_named_child(params) do |param|
        TS.node_text(param, source)[/([A-Za-z_$][\w$]*)\s*(?:\[\s*\]\s*)*\z/, 1]?.try { |id| names << id }
      end
      names
    end

    # ITER of `ITER.forEach(lambda)`, when `lambda` is its only argument.
    private def for_each_receiver(lambda : Node, source : String) : Node?
      return unless (args = TS.parent(lambda)) && TS.node_type(args) == "argument_list" && TS.named_arg_count(args) == 1
      return unless (call = TS.parent(args)) && TS.node_type(call) == "method_invocation"
      return unless TS.field(call, "name").try { |id| TS.node_text(id, source) } == "forEach"
      TS.field(call, "object")
    end

    # Element nodes of a literal table, or of the one declaration a name
    # refers to when `follow` and nothing assigns that name again.
    private def table_elements(node : Node, source : String, follow : Bool) : Array(Node)?
      node = TS.unwrap_expression(node)
      case TS.node_type(node)
      when "method_invocation"
        name = TS.field(node, "name").try { |id| TS.node_text(id, source) }
        return unless (object = TS.field(node, "object")) && (args = TS.field(node, "arguments"))
        return table_elements(object, source, follow) if name == "stream" && TS.named_arg_count(args) == 0
        return unless FACTORIES.includes?("#{TS.node_text(object, source).gsub(/\s+/, "")}.#{name}")
        children(args)
      when "array_creation_expression"
        TS.field(node, "value").try { |init| children(init) }
      when "array_initializer"
        children(node) unless follow
      when "identifier"
        return unless follow
        name = TS.node_text(node, source)
        decl = binding(node, name, LibTreeSitter.ts_node_start_byte(node).to_i, source)
        return unless decl && TS.node_type(decl) == "variable_declarator" && (value = TS.field(decl, "value"))
        return unless scope = TS.parent(decl).try { |declaration| TS.parent(declaration) }
        return if assigned?(scope, name, source) || escapes?(scope, name, source)
        table_elements(value, source, false)
      end
    end

    private def children(node : Node) : Array(Node)
      nodes = [] of Node
      TS.each_named_arg(node) { |child| nodes << child }
      nodes
    end

    # Whether `scope` assigns `name`, `this.name` or an element of it.
    private def assigned?(scope : Node, name : String, source : String) : Bool
      target = /\A(?:this\s*\.\s*)?#{Regex.escape(name)}\s*(?:\[[\s\S]*)?\z/
      found = false
      TS.walk(scope) do |node|
        next if found || TS.node_type(node) != "assignment_expression"
        found = TS.field(node, "left").try { |left| TS.node_text(left, source).matches?(target) } || false
      end
      found
    end

    # Whether `body` holds a branch or jump that may skip the rest of an
    # iteration.
    private def branches?(body : Node) : Bool
      found = false
      TS.walk(body) { |node| found ||= BRANCHES.includes?(TS.node_type(node)) }
      found
    end

    # Whether `scope` may change the table `name` without assigning it. A
    # use is read-only only as a for-each iterable or as the receiver of
    # `forEach` / `stream`; any other use (another call on it, passing or
    # aliasing it, a method reference) may mutate it.
    private def escapes?(scope : Node, name : String, source : String) : Bool
      found = false
      TS.walk(scope) do |node|
        next if found
        use = case TS.node_type(node)
              when "identifier"
                node if TS.node_text(node, source) == name
              when "field_access"
                node if TS.node_text(node, source).matches?(/\Athis\s*\.\s*#{Regex.escape(name)}\z/)
              end
        next unless use
        parent = TS.parent(use)
        # `this.name` is judged as a whole.
        next if parent && TS.node_type(parent) == "field_access" && TS.node_type(use) == "identifier"
        found = !read_only_use?(use, parent, source)
      end
      found
    end

    private def read_only_use?(use : Node, parent : Node?, source : String) : Bool
      return true unless parent
      case TS.node_type(parent)
      when "variable_declarator", "formal_parameter", "catch_formal_parameter", "spread_parameter"
        field_is?(parent, "name", use)
      when "inferred_parameters", "lambda_expression"
        TS.node_type(use) == "identifier"
      when "enhanced_for_statement"
        field_is?(parent, "value", use) || field_is?(parent, "name", use)
      when "method_invocation"
        field_is?(parent, "name", use) || (field_is?(parent, "object", use) &&
          READ_ONLY_CALLS.includes?(TS.field(parent, "name").try { |id| TS.node_text(id, source) }))
      when "method_declaration", "constructor_declaration", "class_declaration", "record_declaration",
           "interface_declaration", "enum_declaration", "enum_constant"
        field_is?(parent, "name", use)
      else
        false
      end
    end

    private def field_is?(parent : Node, field : String, use : Node) : Bool
      return false unless child = TS.field(parent, field)
      LibTreeSitter.ts_node_start_byte(child) == LibTreeSitter.ts_node_start_byte(use) &&
        LibTreeSitter.ts_node_end_byte(child) == LibTreeSitter.ts_node_end_byte(use)
    end

    private def record_argument(root : Node, source : String, element : Node, component : String) : String?
      element = TS.unwrap_expression(element)
      return unless TS.node_type(element) == "object_creation_expression" && children(element).none? { |child| TS.node_type(child) == "class_body" }
      return unless (type = TS.field(element, "type")) && (args = TS.field(element, "arguments"))
      record_name = TS.node_text(type, source).sub(/<[\s\S]*\z/, "").split('.').last.strip
      records = [] of Node
      TS.walk(root) do |node|
        next unless TS.node_type(node) == "record_declaration"
        records << node if TS.field(node, "name").try { |id| TS.node_text(id, source) } == record_name
      end
      return unless records.size == 1 && (params = TS.field(records[0], "parameters"))
      return if TS.field(records[0], "body").try { |body| TS.node_text(body, source).matches?(/(?<![\w$])#{Regex.escape(component)}(?![\w$])/) }
      return unless index = parameter_names(params, source).index(component)
      values = children(args)
      TS.node_text(values[index], source) if values.size == TS.named_arg_count(params)
    end

    private def node_at(root : Node, position : Int32) : Node
      node = root
      loop do
        inner = nil
        TS.each_named_child(node) do |child|
          if LibTreeSitter.ts_node_start_byte(child) <= position && position < LibTreeSitter.ts_node_end_byte(child)
            inner = child
            break
          end
        end
        return node unless inner
        node = inner
      end
    end
  end
end
