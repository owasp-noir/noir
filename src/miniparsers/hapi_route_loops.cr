require "../ext/tree_sitter/tree_sitter"
require "./js_static_string"

module Noir
  # The rows a loop around `server.route(...)` runs for, over a table written
  # out in the same file:
  #
  #   for (const r of TABLE) …          TABLE.forEach((r) => …)
  #   for (const path in TABLE) …       Object.entries(TABLE).forEach(([path, handler]) => …)
  #
  # A loop is read only when each row certainly reaches the call: the table is
  # an inline literal or a `const` that is only looped over, looked up in or
  # exported, no loop over it writes to its rows, and every statement between
  # the loop and the call runs unconditionally. Any other loop has no rows.
  class HapiRouteLoops
    alias TS = TreeSitter
    alias Node = LibTreeSitter::TSNode
    alias Entry = Tuple(String, Node) # of `Object.entries`
    alias Cell = Node | String | Entry

    MAX_ROWS  =  512
    MAX_DEPTH =   20
    MAX_TEXT  = 2048
    FUNCTIONS = Set{"arrow_function", "function_expression", "function", "function_declaration", "method_definition",
                    "generator_function", "generator_function_declaration"}
    BLOCKS  = Set{"statement_block", "switch_body", "for_statement", "for_in_statement", "catch_clause", "class_body"}
    EXIT_RE = /\b(?:return|throw|break|continue|yield)\b/
    # Statements next to the call, or to an inner loop, that cannot skip it.
    PLAIN = Set{"expression_statement", "lexical_declaration", "for_in_statement", "function_declaration", "comment", "empty_statement"}

    # `init`: the value of a plain `const name = …`. `row`: bound by a loop.
    class Binding
      getter scope : Node, init : Node?, name : Node, from : UInt32, to : UInt32
      getter? row : Bool

      def initialize(@scope, @name, @init, @row)
        @from = LibTreeSitter.ts_node_start_byte(@scope)
        @to = LibTreeSitter.ts_node_end_byte(@scope)
      end
    end

    # A loop around the call; `node` scopes the names `pattern` binds.
    private record Loop, node : Node, pattern : Node, table : Node, keys : Bool

    alias Row = Hash(Binding, Cell)

    def initialize(@root : Node, @source : String)
      @bindings = Hash(String, Array(Binding)).new
      @uses = Hash(String, Array(Node)).new
      @static = {} of Binding => Bool
      @clean = {} of Void* => Bool
      @skips = {} of Void* => Array(Void*)
      index(@root, @root)
    end

    # What each run of `call` binds, or nil when it is in no loop, or in one
    # that is not read.
    def rows(call : Node) : Array(Row)?
      loops = loops_around(call)
      return if loops.nil? || loops.empty?
      rows = [Row.new]
      loops.reverse_each do |loop|
        rows = rows.flat_map do |row|
          cells = cells(loop.table, row, loop.keys) || return
          return if cells.size > MAX_ROWS
          cells.map { |cell| row.dup.tap { |bound| bind(loop.pattern, cell, bound) } }
        end
        return if rows.empty? || rows.size > MAX_ROWS
      end
      rows
    end

    # `for (const r of routes) server.route(r)` with `routes` from elsewhere:
    # the name of the table whose rows are handed over whole.
    def whole_table(call : Node, argument : Node) : String?
      loops = loops_around(call)
      return if loops.nil? || loops.size != 1 || loops[0].keys
      loop = loops[0]
      return unless {loop.pattern, loop.table, argument}.all? { |node| TS.node_type(node) == "identifier" }
      return unless text(loop.pattern) == text(argument)
      found = binding(loop.table)
      text(loop.table) if found && found.init.nil? && found.scope.id == @root.id && static?(found)
    end

    # The string or node `node` stands for in `row`, nil when not certain.
    def value(node : Node, row : Row, depth : Int32 = 0) : Cell?
      return if depth > MAX_DEPTH
      node = TS.unwrap_expression(node)
      case TS.node_type(node)
      when "string"
        JSStaticString.value(node, @source)
      when "template_string", "binary_expression"
        joined(node, row, depth + 1)
      when "identifier", "shorthand_property_identifier"
        found = binding(node) || return
        return row[found]? if found.row?
        init = found.init || return
        result = value(init, row, depth + 1)
        result if result.is_a?(String) || static?(found)
      when "member_expression", "subscript_expression"
        object = TS.field(node, "object").try { |o| value(o, row, depth + 1) }
        key = TS.field(node, "property").try { |p| text(p) } || TS.field(node, "index").try { |i| value(i, row, depth + 1) }
        return unless object.is_a?(Node) && key.is_a?(String)
        members(object).try(&.[key]?).try { |member| value(member, row, depth + 1) }
      else
        node
      end
    end

    # The members of an object literal, nil when one of them is not certain.
    def members(object : Node) : Hash(String, Node)?
      return unless TS.node_type(object) == "object"
      found = {} of String => Node
      TS.each_named_arg(object) do |entry|
        key = TS.field(entry, "key") || TS.field(entry, "name") || entry
        name = case TS.node_type(key)
               when "property_identifier", "shorthand_property_identifier", "number" then text(key)
               when "string"                                                         then JSStaticString.value(key, @source)
               end
        found[name || return] = TS.field(entry, "value") || entry
      end
      found
    end

    # A condition around an inner loop leaves that loop's routes as likely as
    # any other conditional route; the loops outside it bind nothing.
    private def loops_around(call : Node) : Array(Loop)?
      loops = [] of Loop
      plain = true
      node = call
      while parent = TS.parent(node)
        found = nil.as(Loop?)
        case type = TS.node_type(parent)
        when "for_in_statement"
          found = for_loop(parent)
          return unless found
        when .in?(FUNCTIONS)
          found = each_loop(parent)
          break unless found
        when "statement_block"
          plain = skips(parent).all? { |statement| statement == node.id }
        when "program" then break
        else
          plain &&= type.in?("expression_statement", "await_expression", "parenthesized_expression")
        end
        if found
          return unless writes_no_row?(found)
          loops << found
          parent = TS.parent(TS.parent(parent) || return) || return if type != "for_in_statement"
        end
        return loops.empty? ? nil : loops unless plain
        node = parent
      end
      loops
    end

    # The statements of `block` that may keep the ones after them from
    # running. They are also what the call must not be nested in.
    private def skips(block : Node) : Array(Void*)
      @skips[block.id] ||= begin
        found = [] of Void*
        TS.each_named_child(block) do |statement|
          type = TS.node_type(statement)
          found << statement.id if !PLAIN.includes?(type) || (type == "for_in_statement" && text(statement).matches?(EXIT_RE))
        end
        found
      end
    end

    private def for_loop(node : Node) : Loop?
      return unless TS.field(node, "kind").try { |kind| text(kind) }.in?("const", "let")
      Loop.new(node, TS.field(node, "left") || return, TS.field(node, "right") || return, TS.field(node, "operator").try { |op| text(op) } == "in")
    end

    # `fn` is the callback of `T.forEach(fn)`.
    private def each_loop(fn : Node) : Loop?
      args = TS.parent(fn) || return
      return unless TS.node_type(args) == "arguments" && TS.first_named_arg(args).try(&.id) == fn.id
      callee = TS.parent(args).try { |call| TS.field(call, "function") } || return
      return if TS.field(callee, "property").try { |name| text(name) } != "forEach" || TS.node_type(fn).starts_with?("generator")
      param = TS.field(fn, "parameter") || TS.field(fn, "parameters").try { |list| TS.first_named_arg(list) } || return
      param = TS.field(param, "pattern") || return if TS.node_type(param) == "required_parameter"
      Loop.new(fn, param, TS.field(callee, "object") || return, false)
    end

    private def cells(table : Node, row : Row, keys : Bool) : Array(Cell)?
      table = TS.unwrap_expression(table)
      if TS.node_type(table) == "call_expression"
        kind = TS.field(table, "function").try { |callee| text(callee) }
        object = TS.field(table, "arguments").try { |args| TS.first_named_arg(args) } || return
        return if keys || !kind.in?("Object.keys", "Object.values", "Object.entries")
      end
      found = value(object || table, row)
      return unless found.is_a?(Node)
      if keys || object
        members = members(found) || return
        return members.map { |key, value| (keys || kind == "Object.keys" ? key : kind == "Object.values" ? value : {key, value}).as(Cell) }
      end
      elements(found).try(&.map { |item| (value(item, row) || item).as(Cell) })
    end

    private def elements(array : Node) : Array(Node)?
      return unless TS.node_type(array) == "array"
      return if text(array).matches?(/\A\[\s*,|,\s*,/)
      found = [] of Node
      TS.each_named_arg(array) { |item| TS.node_type(item) == "spread_element" ? return : found << item }
      found
    end

    private def bind(pattern : Node, cell : Cell?, row : Row) : Nil
      return unless cell
      case TS.node_type(pattern)
      when "identifier", "shorthand_property_identifier_pattern"
        binding(pattern).try { |found| row[found] = cell }
      when "array_pattern"
        parts = cell.is_a?(Entry) ? [cell[0], cell[1]] of Cell : (elements(cell).try(&.map(&.as(Cell))) if cell.is_a?(Node))
        return if parts.nil? || text(pattern).matches?(/\A\[\s*,|,\s*,|\.\.\./)
        at = -1
        TS.each_named_arg(pattern) do |part|
          item = parts[at += 1]?
          bind(part, item.is_a?(Node) ? value(item, row) : item, row)
        end
      when "object_pattern"
        fields = members(cell) if cell.is_a?(Node)
        TS.each_named_arg(pattern) do |part|
          key = TS.field(part, "key")
          target = key ? TS.field(part, "value") : part
          fields.try(&.[text(key || part)]?).try { |item| bind(target, value(item, row), row) } if target
        end
      end
    end

    private def joined(node : Node, row : Row, depth : Int32) : String?
      if TS.node_type(node) == "binary_expression"
        return unless TS.field(node, "operator").try { |op| text(op) } == "+"
        left, right = {"left", "right"}.map { |side| TS.field(node, side).try { |part| value(part, row, depth) } }
        return left.is_a?(String) && right.is_a?(String) && left.size + right.size <= MAX_TEXT ? left + right : nil
      end
      result = String.build do |io|
        TS.each_named_child(node) do |part|
          case TS.node_type(part)
          when "string_fragment" then io << text(part)
          when "escape_sequence" then io << TS.unescape(text(part))
          else
            hole = TS.first_named_arg(part).try { |inner| value(inner, row, depth) }
            return unless hole.is_a?(String)
            io << hole
          end
        end
        return if io.bytesize > MAX_TEXT
      end
      result
    end

    # Whether a `const` table still holds what it was written with.
    private def static?(table : Binding) : Bool
      @static.fetch(table) do
        # Also ends the walk of a table that is looped over within itself.
        @static[table] = true
        @static[table] = uses(table).all? { |use| kept?(use, "") }
      end
    end

    private def uses(binding : Binding) : Array(Node)
      found = [] of Node
      all = @uses[text(binding.name)]? || return found
      first = all.bsearch_index { |use, _| LibTreeSitter.ts_node_start_byte(use) >= binding.from } || return found
      (first...all.size).each do |i|
        use = all[i]
        break if LibTreeSitter.ts_node_start_byte(use) >= binding.to
        found << use if use.id != binding.name.id && self.binding(use) == binding
      end
      found
    end

    # Whether what is read at `place` is neither written to there nor handed
    # to code that may do it. `key`: the name it was read by.
    private def kept?(place : Node, key : String) : Bool
      parent = TS.parent(place) || return false
      case TS.node_type(parent)
      when "member_expression", "subscript_expression"
        return true if TS.field(parent, "object").try(&.id) != place.id
        property = TS.field(parent, "property").try { |name| text(name) }
        return true if property == "length"
        call = TS.parent(parent)
        return kept?(parent, property || key) unless call && TS.field(call, "function").try(&.id) == parent.id
        callback = TS.field(call, "arguments").try { |args| TS.first_named_arg(args) } if property == "forEach"
        callback && FUNCTIONS.includes?(TS.node_type(callback)) && each_loop(callback).try { |loop| writes_no_row?(loop) } || false
      when "for_in_statement"
        for_loop(parent).try { |loop| loop.table.id == place.id && (loop.keys || writes_no_row?(loop)) } || false
      when "parenthesized_expression", "as_expression", "satisfies_expression", "non_null_expression"
        kept?(parent, key)
      when "arguments"
        call = TS.parent(parent) || return false
        callee = TS.field(call, "function").try { |fn| text(fn) } || return false
        # `Object.entries(T)` is a fresh list, of T's own values.
        return kept?(call, key) if callee.in?("Object.entries", "Object.values")
        callee == "Object.keys" || callee.ends_with?(".route") || callee.starts_with?("console.") || TEXTS.includes?(key) || in_route?(parent)
      when "assignment_expression"
        TS.field(parent, "right").try(&.id) == place.id && (TEXTS.includes?(key) || exports?(parent, place))
      when "variable_declarator", "pair", "spread_element", "array", "return_statement"
        TEXTS.includes?(key) || in_route?(parent)
      when "object"
        in_route?(parent) || TS.parent(parent).try { |up| TS.node_type(up) == "assignment_expression" && exports?(up, parent) } || false
      when "unary_expression"
        !text(parent).starts_with?("delete")
      else
        TS.node_type(parent).in?("binary_expression", "template_substitution", "export_statement", "export_specifier", "expression_statement", "arrow_function")
      end
    end

    # Fields that hold text, which nothing can change from outside.
    TEXTS = Set{"path", "method"}

    private def in_route?(node : Node) : Bool
      while parent = TS.parent(node)
        type = TS.node_type(parent)
        return true if type == "call_expression" && TS.field(parent, "function").try { |callee| text(callee).ends_with?(".route") }
        return false if type.ends_with?("statement") || type == "program"
        node = parent
      end
      false
    end

    private def exports?(assignment : Node, value : Node) : Bool
      TS.field(assignment, "right").try(&.id) == value.id &&
        TS.field(assignment, "left").try { |left| text(left).matches?(/\A(?:module\s*\.\s*)?exports\b/) } || false
    end

    # No statement of the loop changes its row, or hands it to code that may.
    # A handler only runs once the routes are registered.
    private def writes_no_row?(loop : Loop) : Bool
      @clean.fetch(loop.node.id) { |id| @clean[id] = keeps_rows?(loop) }
    end

    private def keeps_rows?(loop : Loop) : Bool
      names = [] of Node
      each_name(loop.pattern) { |name| names << name }
      names.all? do |name|
        found = binding(name) || next false
        uses(found).all? { |use| kept?(use, text(name)) || within_handler?(use, loop.node) }
      end
    end

    private def within_handler?(node : Node, loop : Node) : Bool
      while (parent = TS.parent(node)) && parent.id != loop.id
        return each_loop(parent).nil? if FUNCTIONS.includes?(TS.node_type(parent))
        node = parent
      end
      false
    end

    private def binding(name : Node) : Binding?
      at = LibTreeSitter.ts_node_start_byte(name)
      found = nil.as(Binding?)
      @bindings[text(name)]?.try &.each do |candidate|
        next unless candidate.from <= at < candidate.to
        found = candidate if found.nil? || (found.from <= candidate.from && candidate.to <= found.to)
      end
      found
    end

    private def covers?(scope : Node, node : Node) : Bool
      LibTreeSitter.ts_node_start_byte(scope) <= LibTreeSitter.ts_node_start_byte(node) &&
        LibTreeSitter.ts_node_end_byte(node) <= LibTreeSitter.ts_node_end_byte(scope)
    end

    private def index(node : Node, block : Node, depth : Int32 = 0) : Nil
      return if depth > TS::MAX_AST_DEPTH
      TS.each_named_child(node) do |child|
        type = TS.node_type(child)
        inner = block
        if FUNCTIONS.includes?(type)
          TS.field(child, "name").try { |name| declare(name, block) }
          loop = each_loop(child)
          (TS.field(child, "parameters") || TS.field(child, "parameter")).try do |params|
            each_name(params) { |name| declare(name, child, row: !loop.nil? && covers?(loop.pattern, name)) }
          end
          inner = child
        elsif BLOCKS.includes?(type)
          inner = child
        end
        case type
        when "variable_declarator"
          name = TS.field(child, "name") || next
          constant = TS.parent(child).try { |list| text(LibTreeSitter.ts_node_child(list, 0)) == "const" }
          init = TS.field(child, "value") if constant && TS.node_type(name) == "identifier"
          # A `var` belongs to the whole function; left unread either way.
          each_name(name) { |id| declare(id, block, init) }
        when "for_in_statement"
          TS.field(child, "left").try { |left| each_name(left) { |id| declare(id, child, row: !for_loop(child).nil?) } }
        when "catch_clause"
          TS.field(child, "parameter").try { |error| each_name(error) { |id| declare(id, child) } }
        when "import_statement"
          each_name(child) { |id| declare(id, block) }
        when "class_declaration"
          TS.field(child, "name").try { |name| declare(name, block) }
        when "identifier", "shorthand_property_identifier"
          (@uses[text(child)] ||= [] of Node) << child
        end
        index(child, inner, depth + 1)
      end
    end

    private def declare(name : Node, scope : Node, init : Node? = nil, *, row : Bool = false) : Nil
      (@bindings[text(name)] ||= [] of Binding) << Binding.new(scope, name, init, row)
    end

    # The names a pattern binds; defaults are left out.
    private def each_name(pattern : Node, &block : Node ->) : Nil
      case TS.node_type(pattern)
      when "identifier", "shorthand_property_identifier_pattern" then block.call(pattern)
      when "pair_pattern"                                        then TS.field(pattern, "value").try { |value| each_name(value, &block) }
      when "assignment_pattern", "object_assignment_pattern"     then TS.field(pattern, "left").try { |left| each_name(left, &block) }
      when "required_parameter", "optional_parameter"            then TS.field(pattern, "pattern").try { |inner| each_name(inner, &block) }
      else                                                            TS.each_named_arg(pattern) { |part| each_name(part, &block) }
      end
    end

    private def text(node : Node) : String
      TS.node_text(node, @source)
    end
  end
end
