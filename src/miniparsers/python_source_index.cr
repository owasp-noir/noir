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

    enum Branch
      Always
      Conditional
      Inactive

      def under(condition : Bool?) : Branch
        return Inactive if inactive? || condition == false
        condition.nil? ? Conditional : self
      end
    end

    record Argument, text : String, keyword : String?, value : String, kind : String,
      literal : String?, strings : Array(String)?, reference : String?, elements : Array(String)?, start_byte : Int32 = 0
    record Call, callee : String, receiver : String, name : String, args : Array(Argument),
      row : Int32, end_row : Int32, start_byte : Int32, end_byte : Int32, parent : Int32?,
      binding : String?, scope : Int32?, definition_row : Int32?, column : Int32, container : String?, branch : Branch = Branch::Always do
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
    record Assignment, name : String, row : Int32, scope : Int32?, kind : String, value : String, targets : Array(String), receiver : String, literal : String?, strings : Array(String)?, conditional : Bool = false, choices : Tuple(String, String)? = nil, branch : Branch = Branch::Always, start_byte : Int32 = 0
    record Import, name : String, target : String, row : Int32, scope : Int32?, branch : Branch = Branch::Always

    # Reads and calls occur before an assignment binds its targets. Keeping
    # this small index avoids sorting or re-walking the tree for each request
    # accessor, and distinguishes statements on the same source line.
    enum EventKind
      Read
      Assignment
      Call
      Attribute
    end

    record Event, kind : EventKind, index : Int32
    getter events = [] of Event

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
    # A single, unconditional return can identify the nested function
    # produced by a factory even when many factories use the same name.
    getter returned_values = {} of Int32 => String
    @returned_calls = {} of Int32 => Int32?

    # A forwarding function must have one unconditional return whose
    # expression is itself a call. Nested functions have their own scope.
    def returned_call(scope : Int32) : Call?
      @returned_calls[scope]?.try { |index| @calls[index]? }
    end

    getter classes = [] of Declaration
    getter functions = [] of Declaration
    getter assignments = [] of Assignment
    getter imports = [] of Import

    # A signed row identifies a runtime test and which arm led to
    # this statement. An elif also needs every preceding test to fail.
    private record Decision, start : Int32, body : Int32, last : Int32, finish : Int32
    @decisions = [] of Decision

    def branch_path(row : Int32) : Array(Int32)
      @decisions.compact_map do |test|
        next unless test.body <= row <= test.finish
        row <= test.last ? test.start : -test.start
      end
    end

    # Do not use an earlier collection after a mutation, alias or escape.
    def collection_binding(name, scope, row) : Assignment?
      binding = visible_binding(name, scope, row)
      return unless binding.is_a?(Assignment) && binding.scope == scope
      return if binding.conditional
      return if attributes.any? { |a| a.scope == scope && a.receiver == name && binding.row <= a.row <= row }
      return if assignments.any? { |a| a.scope == scope && binding.row <= a.row <= row && (a.name.starts_with?("#{name}[") || a.value == name) }
      return if calls.any? { |c| c.scope == scope && binding.row <= c.row < row && c.args.any?(&.value.==(name)) }
      binding
    end

    # Resolve qualified names and import aliases at their use site.
    def import_target(reference : String, scope : Int32?, row : Int32) : String?
      head, _, tail = reference.partition('.')
      binding = visible_binding(head, scope, row)
      return unless binding.is_a?(Import) && binding.branch.always?
      tail.empty? ? binding.target : "#{binding.target}.#{tail}"
    end

    # Resolve every possible callee in a single conditional expression,
    # including a name assigned by an earlier inline if/else. Never mix a
    # partially resolved branch with the known branch.
    def imported_callees(expression : String, scope : Int32?, row : Int32) : Array(String)?
      return if expression.bytesize > 4096
      names = [] of String
      TS.parse_python(expression) do |root|
        statement = TS.first_named_arg(root) || next
        node = TS.first_named_arg(statement) || next
        nodes = [node]
        if TS.node_type(node) == "conditional_expression"
          parts = [] of Node
          TS.each_named_arg(node) { |part| parts << part }
          next unless parts.size == 3
          nodes = [parts.first, parts.last]
        end
        nodes.each do |item|
          return unless TS.node_type(item) == "call"
          name = AST.field_text(item, "function", expression)
          if target = import_target(name, scope, row)
            names << target
          elsif (binding = visible_binding(name, scope, row)).is_a?(Assignment) && !binding.conditional && (choices = binding.choices)
            choices.each { |choice| names << (import_target(choice, binding.scope, binding.row) || return) }
          else
            return
          end
        end
      end
      names.uniq! unless names.empty?
    end

    # Resolve a read at its evaluation site. A later local write makes
    # the name local throughout a function, even before its first write.
    # An uncertain value blocks fallback to a different namespace.
    def visible_binding(name : String, scope : Int32?, row : Int32)
      path = branch_path(row)
      loop do
        owner = scope.try { |id| @function_rows[id]? || @class_rows[id]? }
        local = false
        latest = nil
        {@assignments, @imports, @functions, @classes}.each do |records|
          records.each do |record|
            next unless record.scope == scope && record.name == name
            local = true
            next if record.row >= row || (latest && latest.row > record.row)
            next if record.is_a?(Assignment | Import) && record.branch.inactive?
            next if branch_path(record.row).any? { |test| path.includes?(-test) }
            latest = record
          end
        end
        if latest
          return :unknown unless branch_path(latest.row).all? { |test| path.includes?(test) }
          return latest
        end
        return unless owner
        return :unknown if local || owner.params.any? { |param| param.name.lstrip('*') == name }
        scope = owner.scope
        # A class namespace is not a closure for its methods. An unqualified
        # name there (e.g. create) can still name a module-level import.
        while scope && (outer = @class_rows[scope]?)
          scope = outer.scope
        end
      end
    end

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

    private def visit(node : Node, source : String, scope : Int32?, parent : Int32?, decorator : Bool, container : String? = nil, conditional : Bool = false,
                      outer : Node? = nil, outer_kind : String? = nil, branch : Branch = Branch::Always) : Nil
      # A bare return is a leaf, but still rules out a unique return
      # value. Skip type lookups for identifiers and string fragments.
      if LibTreeSitter.ts_node_named_child_count(node) == 0
        if scope && outer_kind == "block" && TS.node_type(node) == "return_statement"
          @returned_values.delete(scope)
          @returned_calls[scope] = nil
        end
        return
      end
      kind = TS.node_type(node)
      assignment_index = nil.as(Int32?)
      enclosing_scope = scope
      enclosing_conditional = conditional
      conditional = true if kind.in?("if_statement", "for_statement", "while_statement", "try_statement", "match_statement")
      case kind
      when "class_definition", "function_definition"
        conditional = false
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
        collect_imports(node, source, scope, branch)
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
          invoked = outer && outer_kind == "call" && TS.field(outer, "function").try(&.id) == node.id
          @attributes << Attribute.new(receiver_text(object, source), AST.field_text(node, "attribute", source), scope, TS.node_start_row(node), !!invoked)
          if read_context?(node, outer, outer_kind)
            @events << Event.new(EventKind::Attribute, @attributes.size - 1)
          end
        end
      when "comparison_operator"
        if AST.field_text(node, "operators", source).in?("in", "not in")
          parts = [] of Node
          TS.each_named_arg(node) { |part| parts << part }
          if parts.size == 2 && (key = TreeSitterPythonRouteExtractor.string_literal(parts.first, source))
            add_read(receiver_text(parts.last, source), key, scope, node)
          end
        end
      when "subscript"
        if (object = TS.field(node, "value")) && (key = TS.field(node, "subscript"))
          if (literal = TreeSitterPythonRouteExtractor.string_literal(key, source)) && read_context?(node, outer, outer_kind)
            add_read(receiver_text(object, source), literal, scope, node)
          elsif TS.node_type(key) == "integer" && read_context?(node, outer, outer_kind)
            @indices << Read.new(receiver_text(object, source), TS.node_text(key, source), scope, TS.node_start_row(node))
          end
        end
      when "pair"
        if key_node = TS.field(node, "key")
          if literal = TreeSitterPythonRouteExtractor.string_literal(key_node, source)
            @pairs << Pair.new(literal, AST.field_text(node, "value", source), scope, TS.node_start_row(node))
          end
        end
      when "return_statement"
        if scope
          value = TS.first_named_arg(node).try { |expr| TS.unwrap_expression(expr) }
          if !conditional && !@returned_calls.has_key?(scope) && value && TS.node_type(value).in?("identifier", "set", "attribute", "list", "tuple", "subscript")
            @returned_values[scope] = TS.node_text(value, source)
          else
            @returned_values.delete(scope)
          end
          # Calls are indexed in preorder, so the direct call is next.
          @returned_calls[scope] = if !conditional && !@returned_calls.has_key?(scope) && value && TS.node_type(value) == "call"
                                     @calls.size
                                   end
        end
      when "assignment", "named_expression"
        named = kind == "named_expression"
        lhs = AST.field_text(node, named ? "name" : "left", source)
        if type = TS.field(node, "type")
          @fields << Field.new(lhs, TS.node_text(type, source), AST.field_text(node, "right", source), scope, TS.node_start_row(node))
        end
        if right = TS.field(node, named ? "value" : "right")
          value = TS.unwrap_expression(right)
          # `first = second = request.args` binds both names to the same
          # value. The inner assignment is visited before the outer binding.
          32.times do
            break unless TS.node_type(value) == "assignment"
            value = TS.unwrap_expression(TS.field(value, "right") || break)
          end
          value_kind = TS.node_type(value)
          container = lhs if value_kind.in?("list", "tuple", "set")
          targets = [] of String
          if !named && (left = TS.field(node, "left")) && TS.node_type(left).in?("pattern_list", "tuple_pattern", "list_pattern")
            TS.each_named_arg(left) { |item| targets << TS.node_text(item, source) }
          end
          strings = nil.as(Array(String)?)
          if value_kind.in?("list", "tuple", "set")
            literals = [] of String
            TS.each_named_arg(value) do |item|
              TreeSitterPythonRouteExtractor.string_literal(item, source).try { |text| literals << text }
            end
            strings = literals
          end
          text = TS.node_text(value, source)
          literal = TreeSitterPythonRouteExtractor.string_literal(value, source) if value_kind.in?("string", "concatenated_string")
          if value_kind == "conditional_expression"
            parts = [] of Node
            TS.each_named_arg(value) { |part| parts << TS.unwrap_expression(part) }
            if parts.size == 3 && literal_condition(parts[1]).nil?
              choices = {TS.node_text(parts[0], source), TS.node_text(parts[2], source)}
            end
          end
          @assignments << Assignment.new(lhs, TS.node_start_row(node), scope, value_kind, text,
            targets, receiver_text(value, source, value_kind, text), literal, strings, conditional, choices, branch, LibTreeSitter.ts_node_start_byte(value).to_i)
          assignment_index = @assignments.size - 1
        end
      when "call"
        if function = TS.field(node, "function")
          callee = TS.node_text(function, source)
          receiver = TS.field(function, "object").try { |object| receiver_text(object, source) }.to_s
          name = TS.field(function, "attribute").try { |part| TS.node_text(part, source) } || callee
          args = [] of Argument
          if arguments = TS.field(node, "arguments")
            TS.each_named_arg(arguments) do |arg|
              args << argument(arg, source)
            end
          end
          call = Call.new(callee, receiver, name, args, TS.node_start_row(node), TS.node_end_row(node),
            LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i,
            parent, binding(node, source, outer, outer_kind), scope, definition_row(node, decorator), LibTreeSitter.ts_node_start_point(node).column.to_i, container, branch)
          if name.in?("get", "getlist", "getall", "getone", "pop", "setdefault", "__getitem__", "__contains__") && (literal = call.argument(0, "key").try(&.literal))
            add_read(receiver, literal, scope, node)
          end
          parent = @calls.size
          @calls << call
          @events << Event.new(EventKind::Call, parent)
        end
      end
      if kind.in?("function_definition", "class_definition")
        body = TS.field(node, "body")
        TS.each_named_child(node) do |child|
          # Defaults, annotations and class bases are evaluated where the
          # declaration is defined. Only its body introduces the new scope.
          in_body = body.try(&.id) == child.id
          visit(child, source, in_body ? scope : enclosing_scope, parent, decorator, container,
            in_body ? conditional : enclosing_conditional, node, kind, branch)
        end
      elsif kind.in?("if_statement", "elif_clause")
        # Each elif is a sibling, evaluated only if all earlier tests
        # failed. Unknown flags keep both arms as possible registrations.
        test = TS.field(node, "condition").try { |condition_node| literal_condition(condition_node) }
        if test.nil? && (body = TS.field(node, "consequence"))
          finish = kind == "elif_clause" && outer ? TS.node_end_row(outer) : TS.node_end_row(node)
          @decisions << Decision.new(TS.node_start_row(node) + 1, TS.node_start_row(body), TS.node_end_row(body), finish)
        end
        remaining = branch.under(test.try { |v| !v })
        TS.each_named_child(node) do |child|
          child_kind = TS.node_type(child)
          child_branch = case child_kind
                         when "block"                      then branch.under(test)
                         when "elif_clause", "else_clause" then remaining
                         else                                   branch
                         end
          visit(child, source, scope, parent, decorator, container, conditional, node, kind, child_branch)
          if child_kind == "elif_clause"
            value = TS.field(child, "condition").try { |condition_node| literal_condition(condition_node) }
            remaining = remaining.under(value.try { |v| !v })
          end
        end
      elsif kind == "boolean_operator"
        # The right operand can be skipped, including any := inside it.
        right_operand = TS.field(node, "right")
        TS.each_named_child(node) do |child|
          visit(child, source, scope, parent, decorator, container, conditional || child.id == right_operand.try(&.id), node, kind, branch)
        end
      else
        TS.each_named_child(node) { |child| visit(child, source, scope, parent, decorator, container, conditional, node, kind, branch) }
      end
      @events << Event.new(EventKind::Assignment, assignment_index) if assignment_index
    end

    private def literal_condition(node : Node) : Bool?
      case TS.node_type(TS.unwrap_expression(node))
      when "true"          then true
      when "false", "none" then false
      end
    end

    private def argument(arg : Node, source : String) : Argument
      kw = TS.node_type(arg) == "keyword_argument"
      key = AST.field_text(arg, "name", source) if kw
      expr = TS.unwrap_expression(kw ? TS.field(arg, "value") || arg : arg)
      elements = nil.as(Array(String)?)
      expr_kind = TS.node_type(expr)
      expr_text = TS.node_text(expr, source)
      strings = case expr_kind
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
      reference = case expr_kind
                  when "identifier", "attribute" then expr_text
                  when "call"                    then AST.field_text(expr, "function", source)
                  end
      literal = TreeSitterPythonRouteExtractor.string_literal(expr, source) if expr_kind.in?("string", "concatenated_string")
      Argument.new(arg.id == expr.id ? expr_text : TS.node_text(arg, source), key, expr_text, expr_kind,
        literal, strings, reference, elements, LibTreeSitter.ts_node_start_byte(expr).to_i)
    end

    private def add_read(receiver : String, key : String, scope : Int32?, node : Node) : Nil
      @events << Event.new(EventKind::Read, @reads.size)
      @reads << Read.new(receiver, key, scope, TS.node_start_row(node))
    end

    # A write/delete target is not an input. Expressions used to compute
    # its object, key or RHS still contain ordinary reads of their own.
    private def read_context?(node : Node, outer : Node?, outer_kind : String?) : Bool
      32.times do
        ancestor = outer || return true
        case outer_kind || TS.node_type(ancestor)
        when "assignment"
          return TS.field(ancestor, "left").try(&.id) != node.id
        when "delete_statement"
          return false
        when "pattern_list", "tuple_pattern", "list_pattern", "parenthesized_expression", "expression_list"
          node = ancestor
          outer = TS.parent(node)
          outer_kind = nil
        else
          return true
        end
      end
      true
    end

    # Optional request maps often have a fallback, e.g. (request.params or {}).
    private def receiver_text(node : Node, source : String, kind : String = TS.node_type(node), text : String? = nil, depth : Int32 = 0) : String
      expr = node
      32.times do
        case kind
        when "parenthesized_expression", "await"
          expr = TS.first_named_arg(expr) || break
        when "named_expression"
          expr = TS.field(expr, "value") || break
        when "boolean_operator"
          break unless AST.field_text(expr, "operator", source) == "or" &&
                       (right = TS.field(expr, "right")) && TS.node_text(TS.unwrap_expression(right), source) == "{}"
          expr = TS.field(expr, "left") || break
        else
          break
        end
        kind = TS.node_type(expr)
        text = nil
      end
      value = text || TS.node_text(expr, source)
      # Only the outer call can produce the mapping. Splitting at the
      # first '(' would promote request.json().get("nested") to the body.
      return value if depth >= 32
      if kind == "call"
        if function = TS.field(expr, "function")
          method = AST.field_text(function, "attribute", source)
          if method.in?("json", "get_json", "post", "to_dict") ||
             (method == "copy" && TS.field(expr, "arguments").try { |args| TS.named_arg_count(args) == 0 })
            return "#{receiver_text(function, source, depth: depth + 1)}()"
          elsif method == "loads" && AST.field_text(function, "object", source) == "json"
            return json_receiver(expr, source, depth + 1) || value
          end
        end
      elsif kind == "attribute" && (value.includes?('(') || value.includes?(' ') || value.includes?('\n') || value.includes?('\t'))
        if (owner = TS.field(expr, "object")) && (member = TS.field(expr, "attribute"))
          # Canonicalize one link at a time, including calls in a chain
          # such as (request).args.copy( ).to_dict(flat=False).
          normalized = receiver_text(owner, source, depth: depth + 1)
          return "#{normalized}.#{TS.node_text(member, source)}"
        end
      end
      value
    end

    # Canonicalize the input to json.loads, including s=, await and
    # get_data options. A literal mentioning request.data is not an input.
    private def json_receiver(node : Node, source : String, depth : Int32) : String?
      arguments = TS.field(node, "arguments") || return
      TS.each_named_arg(arguments) do |arg|
        if TS.node_type(arg) == "keyword_argument"
          next unless AST.field_text(arg, "name", source) == "s"
          arg = TS.field(arg, "value") || return
        end
        expr = TS.unwrap_expression(arg)
        if TS.node_type(expr) == "await"
          expr = TS.unwrap_expression(TS.first_named_arg(expr) || return)
        end
        if TS.node_type(expr) == "call"
          function = TS.field(expr, "function") || return
          return unless AST.field_text(function, "attribute", source) == "get_data"
          return "json.loads(#{receiver_text(function, source, depth: depth)}())"
        end
        return unless TS.node_type(expr) == "attribute" && AST.field_text(expr, "attribute", source) == "data"
        return "json.loads(#{receiver_text(expr, source, depth: depth)})"
      end
      nil
    end

    private def definition_row(node : Node, decorator : Bool) : Int32?
      return unless decorator
      parent = TS.parent(node) || return
      return unless TS.node_type(parent) == "decorator"
      decorated = TS.parent(parent) || return
      TS.field(decorated, "definition").try { |definition| TS.node_start_row(definition) }
    end

    private def binding(node : Node, source : String, parent : Node?, kind : String?) : String?
      while parent && kind == "parenthesized_expression"
        node = parent
        parent = TS.parent(node)
        kind = parent.try { |ancestor| TS.node_type(ancestor) }
      end
      return unless parent && kind == "assignment" && TS.field(parent, "right").try(&.id) == node.id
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

    private def collect_imports(node : Node, source : String, scope : Int32?, branch : Branch)
      mod = TS.field(node, "module_name")
      prefix = mod.try { |part| TS.node_text(part, source) }
      TS.each_named_arg(node) do |item|
        next if mod.try(&.id) == item.id
        next unless TS.node_type(item).in?("aliased_import", "dotted_name")
        target = TS.node_text(TS.field(item, "name") || item, source)
        name = TS.field(item, "alias").try { |part| TS.node_text(part, source) } || target
        @imports << Import.new(name, prefix ? "#{prefix}.#{target}" : target, TS.node_start_row(item), scope, branch)
      end
    end
  end
end
