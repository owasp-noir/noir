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
    MAY_NOT_RUN     = {"for_statement", "while_statement", "try_statement", "try_with_resources_statement", "assert_statement", "class_body"}
    FIELDS          = {"field_declaration", "constant_declaration"}
    MAX_READINGS    = 512

    # The element each loop is at, keyed by the loop's byte range.
    alias Elements = Hash({UInt32, UInt32}, Node)
    record Reading, loops : Elements, value : String, char = false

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
      return unless elements = loop_elements(binder, name, source)
      return elements.map { |element| TS.node_text(element, source) } unless component
      elements.map { |element| TS.node_text(record_argument(root, source, element, component) || return, source) }
    end

    # Two loops over the same table are independent. Repeated reads from
    # one loop share an index, even through nested builder lambdas.
    record Iteration, binder : UInt32, values : Array(String)

    # Caller-provided tables contain decoded strings, not nodes in this tree.
    # Only substitute the formal used as this particular loop's iterable.
    def parameter_values(root : Node, source : String, position : Int32, expression : String, tables : Hash(String, Array(String))) : (Iteration | Symbol)?
      name = expression.strip
      return unless name.matches?(/\A[A-Za-z_$][\w$]*\z/)
      site = LibTreeSitter.ts_node_named_descendant_for_byte_range(root, position.to_u32, (position + 1).to_u32)
      binder = binding(site, name, position, source) || return
      values = parameter_table(binder, source, tables) || return
      body = TS.field(binder, "body") || return
      # An unsafe read is still a loop variable. Never fall through to a
      # constant of the same name from an enclosing class.
      return :unresolved if assigned?(body, name, source) || skips?(body, position, source, tables)
      Iteration.new(LibTreeSitter.ts_node_start_byte(binder), values)
    end

    private def parameter_table(binder : Node, source : String, tables : Hash(String, Array(String))) : Array(String)?
      collection = iterable(binder, source) || return
      if TS.node_type?(collection, "method_invocation")
        return unless TS.field(collection, "name").try { |id| TS.node_text(id, source) } == "stream"
        return unless TS.field(collection, "arguments").try { |args| TS.named_arg_count(args) } == 0
        collection = TS.field(collection, "object") || return
      end
      return unless TS.node_type?(collection, "identifier")
      values = tables[TS.node_text(collection, source)]? || return
      values if declaration(collection, source).try { |decl| TS.node_type?(decl, "method_declaration") }
    end

    def stable_parameter?(body : Node, name : String, source : String, table : Bool) : Bool
      # The table allowlist already rejects assignments and array writes.
      table ? !escapes?(body, name, source) : !assigned?(body, name, source)
    end

    # The declarator of the field or local `reference` names, or the loop,
    # method or lambda that binds it, looked up `outward` through every class.
    def declaration(reference : Node, source : String) : Node?
      binding(TS.parent(reference), TS.node_text(reference, source), LibTreeSitter.ts_node_start_byte(reference).to_i, source, outward: true)
    end

    # Whether `expression` reads a loop variable, parameter or local (`in_loop`: of a loop).
    def scope_bound?(expression : Node, source : String, in_loop = false) : Bool
      found = false
      TS.walk(expression) do |node|
        next if found || TS.java_node_type(node) != "identifier"
        next if TS.parent(node).try { |parent| {"name", "field"}.any? { |field| field_is?(parent, field, node) } }
        next unless (binder = declaration(node, source)) && (scope = TS.parent(binder))
        found = !FIELDS.includes?(TS.java_node_type(scope)) && (!in_loop || in_loop?(binder, source))
      end
      found
    end

    private def in_loop?(node : Node?, source : String) : Bool
      return false if node.nil? || TYPE_BODIES.includes?(TS.java_node_type(node))
      TS.java_node_type(node).in?("for_statement", "while_statement", "do_statement") || !iterable(node, source).nil? || in_loop?(TS.parent(node), source)
    end

    # Every value the String `expression` takes over the iterations that
    # reach the call at byte `site`. String literals (raw content), `+`,
    # loop variables and their record components, and names with one
    # initialiser and no assignment are read; `leaf` answers for any other
    # bare or dotted name. nil unless every value is known.
    def readings(root : Node, source : String, expression : Node, site : Int32, leaf : Node -> String?,
                 loops = Elements.new, depth = 0) : Array(Reading)?
      return if depth > 32
      node = TS.unwrap_expression(expression)
      text = TS.node_text(node, source)
      case TS.java_node_type(node)
      when "string_literal", "character_literal"
        [Reading.new(loops, text[1...-1], text.starts_with?('\''))] unless text.starts_with?(%("""))
      when "binary_expression"
        left, right = TS.field(node, "left"), TS.field(node, "right")
        return unless left && right && TS.field(node, "operator").try { |sign| TS.node_text(sign, source) } == "+"
        values = [] of Reading
        (readings(root, source, left, site, leaf, loops, depth + 1) || return).each do |head|
          tails = readings(root, source, right, site, leaf, head.loops, depth + 1) || return
          # Two `char`s add up to a number.
          return if values.size + tails.size > MAX_READINGS || tails.any? { |tail| head.char && tail.char }
          tails.each { |tail| values << Reading.new(tail.loops, head.value + tail.value) }
        end
        values
      when "identifier"
        return leaf.call(node).try { |value| [Reading.new(loops, value)] } unless binder = declaration(node, source)
        return iterations(root, source, binder, text, nil, site, leaf, loops, depth) unless TS.java_node_type(binder) == "variable_declarator"
        return unless (value = TS.field(binder, "value")) && (scope = TS.parent(binder).try { |line| TS.parent(line) })
        readings(root, source, value, site, leaf, loops, depth + 1) unless assigned?(scope, text, source)
      when "field_access", "method_invocation"
        object = TS.field(node, "object")
        if object && TS.java_node_type(object) == "identifier" && (binder = declaration(object, source))
          component = text.match(VALUE_RE).try(&.[2]?) || return
          iterations(root, source, binder, TS.node_text(object, source), component, site, leaf, loops, depth)
        elsif TS.java_node_type(node) == "field_access" && !scope_bound?(node, source)
          leaf.call(node).try { |value| [Reading.new(loops, value)] }
        end
      end
    end

    # `readings` of the loop variable `name` (or its record component), one
    # element at a time, or of the element its loop is already at.
    private def iterations(root : Node, source : String, binder : Node, name : String, component : String?, site : Int32,
                           leaf : Node -> String?, loops : Elements, depth : Int32) : Array(Reading)?
      key = {LibTreeSitter.ts_node_start_byte(binder), LibTreeSitter.ts_node_end_byte(binder)}
      elements = loops[key]?.try { |element| [element] } || loop_elements(binder, name, source, site) || return
      elements.flat_map do |element|
        value = (component ? record_argument(root, source, element, component) : element) || return
        readings(root, source, value, site, leaf, loops.merge({key => element}), depth + 1) || return
      end
    end

    # The elements the loop `binder` gives `name`. With `site`, a call in the
    # loop, only what may skip that call is a branch: not a handler's `return`.
    private def loop_elements(binder : Node, name : String, source : String, site : Int32? = nil) : Array(Node)?
      return unless (iterable = iterable(binder, source)) && (body = TS.field(binder, "body"))
      return if assigned?(body, name, source) || (site ? skips?(body, site, source) : branches?(body))
      table_elements(iterable, source, true).try { |elements| elements unless elements.empty? }
    end

    private def iterable(binder : Node, source : String) : Node?
      TS.java_node_type(binder) == "enhanced_for_statement" ? TS.field(binder, "value") : for_each_receiver(binder, source)
    end

    # A WebFlux path builder configures its child immediately. Other
    # lambdas, in particular handlers, may never run during registration.
    private def path_builder?(node : Node, source : String) : Bool
      return false unless TS.node_type?(node, "lambda_expression")
      args = TS.parent(node) || return false
      return false unless TS.node_type?(args, "argument_list") && TS.named_arg_count(args) == 2
      first = TS.first_named_arg(args) || return false
      return false if LibTreeSitter.ts_node_start_byte(first) >= LibTreeSitter.ts_node_start_byte(node)
      call = TS.parent(args) || return false
      TS.node_type?(call, "method_invocation") && TS.field(call, "name").try { |id| TS.node_text(id, source) } == "path"
    end

    # Whether part of a loop body may keep the call at `site` from running.
    private def skips?(node : Node, site : Int32, source : String, tables : Hash(String, Array(String))? = nil) : Bool
      type = TS.java_node_type(node)
      return true if BRANCHES.includes?(type)
      if LibTreeSitter.ts_node_start_byte(node) <= site < LibTreeSitter.ts_node_end_byte(node)
        return true if MAY_NOT_RUN.includes?(type)
        right = TS.field(node, "right") if TS.field(node, "operator").try { |sign| TS.node_text(sign, source) }.in?("&&", "||")
        return true if right && LibTreeSitter.ts_node_start_byte(right) <= site
        # An inner loop runs the call only if its own table has elements.
        if type.in?("lambda_expression", "enhanced_for_statement") && !(tables && path_builder?(node, source))
          if tables && (values = parameter_table(node, source, tables))
            return true if values.empty?
          else
            return true unless iterable(node, source).try { |table| table_elements(table, source, true) }.try(&.present?)
          end
        end
      elsif type.in?("lambda_expression", "class_body")
        return false
      end
      TS.each_named_child(node) { |child| return true if skips?(child, site, source, tables) }
      false
    end

    # The node declaring `name` as seen from `node`: a lambda, for-each,
    # method or constructor that binds it, or the `variable_declarator` of a
    # local declared before `position` or a field of the innermost class.
    # nil past the innermost class body (an inherited or outer field).
    private def binding(node : Node?, name : String, position : Int32, source : String, outward = false) : Node?
      while node
        case type = TS.java_node_type(node)
        when "lambda_expression", "method_declaration", "constructor_declaration"
          params = TS.field(node, "parameters")
          return node if params && parameter_names(params, source).includes?(name)
        when "enhanced_for_statement"
          return node if TS.field(node, "name").try { |id| TS.node_text(id, source) } == name
        when "catch_clause"
          TS.each_named_child(node) do |param|
            return node if TS.java_node_type(param) == "catch_formal_parameter" && TS.field(param, "name").try { |id| TS.node_text(id, source) } == name
          end
        end
        TS.each_named_child(node) do |child|
          next unless {"local_variable_declaration", "field_declaration", "constant_declaration"}.includes?(TS.java_node_type(child))
          next unless TYPE_BODIES.includes?(type) || LibTreeSitter.ts_node_end_byte(child) <= position
          TS.each_named_child(child) do |declarator|
            next unless TS.java_node_type(declarator) == "variable_declarator"
            return declarator if TS.field(declarator, "name").try { |id| TS.node_text(id, source) } == name
          end
        end
        return if TYPE_BODIES.includes?(type) && !outward
        node = TS.parent(node)
      end
    end

    private def parameter_names(params : Node, source : String) : Array(String)
      return [TS.node_text(params, source)] if TS.java_node_type(params) == "identifier"
      names = [] of String
      TS.each_named_child(params) do |param|
        TS.node_text(param, source)[/([A-Za-z_$][\w$]*)\s*(?:\[\s*\]\s*)*\z/, 1]?.try { |id| names << id }
      end
      names
    end

    # ITER of `ITER.forEach(lambda)`, when `lambda` is its only argument.
    private def for_each_receiver(lambda : Node, source : String) : Node?
      return unless (args = TS.parent(lambda)) && TS.java_node_type(args) == "argument_list" && TS.named_arg_count(args) == 1
      return unless (call = TS.parent(args)) && TS.java_node_type(call) == "method_invocation"
      return unless TS.field(call, "name").try { |id| TS.node_text(id, source) } == "forEach"
      TS.field(call, "object")
    end

    # Element nodes of a literal table, or of the one declaration a name
    # refers to when `follow` and nothing assigns that name again.
    private def table_elements(node : Node, source : String, follow : Bool) : Array(Node)?
      node = TS.unwrap_expression(node)
      case TS.java_node_type(node)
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
        return unless decl && TS.java_node_type(decl) == "variable_declarator" && (value = TS.field(decl, "value"))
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
      target = nil
      found = false
      TS.walk(scope) do |node|
        next if found || !TS.java_node_type(node).in?("assignment_expression", "update_expression")
        left = TS.field(node, "left") || children(node)[0]? || next
        target ||= /\A(?:this\s*\.\s*)?#{Regex.escape(name)}\s*(?:\[[\s\S]*)?\z/
        target.try { |pattern| found = TS.node_text(left, source).matches?(pattern) }
      end
      found
    end

    # Whether `body` holds a branch or jump that may skip the rest of an
    # iteration.
    private def branches?(body : Node) : Bool
      found = false
      TS.walk(body) { |node| found ||= BRANCHES.includes?(TS.java_node_type(node)) }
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
        use = case TS.java_node_type(node)
              when "identifier"
                node if TS.node_text(node, source) == name
              when "field_access"
                node if TS.node_text(node, source).matches?(/\Athis\s*\.\s*#{Regex.escape(name)}\z/)
              end
        next unless use
        parent = TS.parent(use)
        # `this.name` is judged as a whole.
        next if parent && TS.java_node_type(parent) == "field_access" && TS.java_node_type(use) == "identifier"
        found = !read_only_use?(use, parent, source)
      end
      found
    end

    private def read_only_use?(use : Node, parent : Node?, source : String) : Bool
      return true unless parent
      case TS.java_node_type(parent)
      when "variable_declarator", "formal_parameter", "catch_formal_parameter", "spread_parameter"
        field_is?(parent, "name", use)
      when "inferred_parameters", "lambda_expression"
        TS.java_node_type(use) == "identifier"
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

    private def record_argument(root : Node, source : String, element : Node, component : String) : Node?
      element = TS.unwrap_expression(element)
      return unless TS.java_node_type(element) == "object_creation_expression" && children(element).none? { |child| TS.java_node_type(child) == "class_body" }
      return unless (type = TS.field(element, "type")) && (args = TS.field(element, "arguments"))
      record_name = TS.node_text(type, source).sub(/<[\s\S]*\z/, "").split('.').last.strip
      records = [] of Node
      TS.walk(root) do |node|
        next unless TS.java_node_type(node) == "record_declaration"
        records << node if TS.field(node, "name").try { |id| TS.node_text(id, source) } == record_name
      end
      return unless records.size == 1 && (params = TS.field(records[0], "parameters"))
      return if TS.field(records[0], "body").try { |body| TS.node_text(body, source).matches?(/(?<![\w$])#{Regex.escape(component)}(?![\w$])/) }
      return unless index = parameter_names(params, source).index(component)
      values = children(args)
      values[index] if values.size == TS.named_arg_count(params)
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
